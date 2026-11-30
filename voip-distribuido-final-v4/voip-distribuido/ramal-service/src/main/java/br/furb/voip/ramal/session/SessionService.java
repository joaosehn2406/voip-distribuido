package br.furb.voip.ramal.session;

import java.time.OffsetDateTime;
import java.util.List;
import java.util.Optional;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import br.furb.voip.ramal.web.ApiException;

/**
 * Passo do ramal na saga da chamada.
 *
 * open    : valida os dois ramais e reserva a chamada (idempotente por callId)
 * release : encerra ou compensa (idempotente; se chegar antes do open, o open atrasado é recusado)
 */
@Service
public class SessionService {

    private static final Logger log = LoggerFactory.getLogger(SessionService.class);

    private static final String SESSION_COLUMNS =
            "call_id, caller, callee, status, opened_at, released_at";

    private static final RowMapper<CallSession> SESSION = (rs, rowNum) -> new CallSession(
            rs.getString("call_id"),
            "ramal-" + rs.getString("call_id"),
            rs.getString("caller"),
            rs.getString("callee"),
            rs.getString("status"),
            rs.getObject("opened_at", OffsetDateTime.class),
            rs.getObject("released_at", OffsetDateTime.class));

    private record LockedExtension(String number, String status, int maxConcurrentCalls) {
    }

    public record OpenResult(CallSession session, boolean created) {
    }

    private final JdbcClient jdbc;

    public SessionService(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    @Transactional
    public OpenResult open(String callId, String caller, String callee) {
        // 1. Trava os dois ramais em ordem fixa: duas chamadas concorrentes nunca se travam (sem deadlock)
        String first = caller.compareTo(callee) <= 0 ? caller : callee;
        String second = first.equals(caller) ? callee : caller;
        Optional<LockedExtension> firstRow = lockExtension(first);
        Optional<LockedExtension> secondRow = lockExtension(second);

        // 2. Mesma chamada de novo? Devolve a sessão existente, ou recusa se já foi compensada
        //    ou se a mesma chave chegou com outros participantes (não é repetição, é outro pedido)
        Optional<CallSession> existing = findForUpdate(callId);
        if (existing.isPresent()) {
            return reuse(existing.get(), caller, callee);
        }

        // 3. Regras do cadastro
        LockedExtension a = firstRow.orElseThrow(() -> notFound(first));
        LockedExtension b = secondRow.orElseThrow(() -> notFound(second));
        for (LockedExtension ext : List.of(a, b)) {
            if (!"active".equals(ext.status())) {
                throw new ApiException(HttpStatus.FORBIDDEN, "extension_blocked",
                        "Ramal " + ext.number() + " está bloqueado.");
            }
            if (openSessions(ext.number()) >= ext.maxConcurrentCalls()) {
                throw new ApiException(HttpStatus.CONFLICT, "extension_busy",
                        "Ramal " + ext.number() + " atingiu o limite de " + ext.maxConcurrentCalls()
                                + " chamada(s) simultânea(s).");
            }
        }

        // 4. Reserva. ON CONFLICT cobre uma compensação que entrou entre o passo 2 e aqui.
        int inserted = jdbc.sql("""
                INSERT INTO call_sessions (call_id, caller, callee, status, opened_at)
                VALUES (:callId, :caller, :callee, 'open', now())
                ON CONFLICT (call_id) DO NOTHING
                """)
                .param("callId", callId)
                .param("caller", caller)
                .param("callee", callee)
                .update();
        CallSession session = findForUpdate(callId).orElseThrow();
        if (inserted == 0) {
            return reuse(session, caller, callee);
        }
        log.info("Sessão aberta: chamada {} ({} -> {})", callId, caller, callee);
        return new OpenResult(session, true);
    }

    @Transactional
    public void release(String callId) {
        String previous = jdbc.sql("""
                WITH prev AS (SELECT status FROM call_sessions WHERE call_id = :callId)
                INSERT INTO call_sessions (call_id, status, released_at)
                VALUES (:callId, 'released', now())
                ON CONFLICT (call_id) DO UPDATE
                   SET status = 'released',
                       released_at = COALESCE(call_sessions.released_at, now())
                RETURNING COALESCE((SELECT status FROM prev), 'none') AS previous
                """)
                .param("callId", callId)
                .query((rs, rowNum) -> rs.getString("previous"))
                .list()
                .get(0);

        switch (previous) {
            case "open" -> log.info("Sessão liberada: chamada {}", callId);
            case "none" -> log.warn("Compensação da chamada {} chegou antes da abertura: abertura futura será recusada", callId);
            default -> log.debug("Sessão da chamada {} já estava liberada", callId);
        }
    }

    public Optional<CallSession> find(String callId) {
        return jdbc.sql("SELECT " + SESSION_COLUMNS + " FROM call_sessions WHERE call_id = :callId")
                .param("callId", callId)
                .query(SESSION)
                .optional();
    }

    public List<CallSession> list(String status) {
        if ("all".equals(status)) {
            return jdbc.sql("SELECT " + SESSION_COLUMNS + " FROM call_sessions ORDER BY opened_at DESC NULLS LAST LIMIT 200")
                    .query(SESSION)
                    .list();
        }
        return jdbc.sql("SELECT " + SESSION_COLUMNS
                        + " FROM call_sessions WHERE status = :status ORDER BY opened_at DESC NULLS LAST LIMIT 200")
                .param("status", status)
                .query(SESSION)
                .list();
    }

    private OpenResult reuse(CallSession session, String caller, String callee) {
        if ("open".equals(session.status())) {
            if (!caller.equals(session.caller()) || !callee.equals(session.callee())) {
                log.warn("Abertura recusada: chamada {} já está aberta para {} -> {}, pedido veio com {} -> {}",
                        session.callId(), session.caller(), session.callee(), caller, callee);
                throw new ApiException(HttpStatus.CONFLICT, "session_conflict",
                        "A chamada " + session.callId() + " já está aberta com outros participantes.");
            }
            return new OpenResult(session, false);
        }
        log.warn("Abertura recusada: chamada {} já foi liberada/compensada", session.callId());
        throw new ApiException(HttpStatus.CONFLICT, "session_released",
                "A chamada " + session.callId() + " já foi encerrada ou compensada.");
    }

    private Optional<LockedExtension> lockExtension(String number) {
        return jdbc.sql("SELECT number, status, max_concurrent_calls FROM extensions WHERE number = :number FOR UPDATE")
                .param("number", number)
                .query((rs, rowNum) -> new LockedExtension(
                        rs.getString("number"), rs.getString("status"), rs.getInt("max_concurrent_calls")))
                .optional();
    }

    private Optional<CallSession> findForUpdate(String callId) {
        return jdbc.sql("SELECT " + SESSION_COLUMNS + " FROM call_sessions WHERE call_id = :callId FOR UPDATE")
                .param("callId", callId)
                .query(SESSION)
                .optional();
    }

    private int openSessions(String number) {
        return jdbc.sql("""
                SELECT count(*) FROM call_sessions
                 WHERE status = 'open' AND (caller = :number OR callee = :number)
                """)
                .param("number", number)
                .query((rs, rowNum) -> rs.getInt(1))
                .list()
                .get(0);
    }

    private static ApiException notFound(String number) {
        return new ApiException(HttpStatus.NOT_FOUND, "extension_not_found", "Ramal " + number + " não cadastrado.");
    }
}
