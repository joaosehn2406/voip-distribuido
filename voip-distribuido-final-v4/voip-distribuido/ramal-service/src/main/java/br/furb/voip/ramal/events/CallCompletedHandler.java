package br.furb.voip.ramal.events;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Efeito do call.completed no Ramal, numa ÚNICA transação do Postgres junto com o registro do messageId (R1):
 *   1. inbox: grava o messageId (repetido = duplicata, nada mais acontece);
 *   2. libera a sessão da chamada, se ainda estiver aberta (a liberação HTTP da Central pode ter se perdido);
 *   3. atualiza as estatísticas do chamador e do destino.
 * Se o processo cair no meio, o rollback desfaz tudo e a mensagem volta da fila.
 */
@Service
public class CallCompletedHandler {

    public enum Result { PROCESSED, DUPLICATE }

    private static final Logger log = LoggerFactory.getLogger(CallCompletedHandler.class);

    private final JdbcClient jdbc;

    public CallCompletedHandler(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    @Transactional
    public Result handle(CallCompletedEvent event) {
        int inserted = jdbc.sql("""
                INSERT INTO processed_events (message_id, call_id) VALUES (:messageId, :callId)
                ON CONFLICT (message_id) DO NOTHING
                """)
                .param("messageId", event.messageId())
                .param("callId", event.callId())
                .update();
        if (inserted == 0) {
            String previous = jdbc.sql("SELECT call_id FROM processed_events WHERE message_id = :messageId")
                    .param("messageId", event.messageId())
                    .query(String.class)
                    .single();
            if (!previous.equals(event.callId())) {
                throw new InvalidEventException("messageId " + event.messageId() + " já foi usado na chamada " + previous);
            }
            return Result.DUPLICATE;
        }

        int released = jdbc.sql("""
                UPDATE call_sessions SET status = 'released', released_at = COALESCE(released_at, now())
                 WHERE call_id = :callId AND status = 'open'
                """)
                .param("callId", event.callId())
                .update();
        if (released > 0) {
            log.info("Sessão liberada pelo evento call.completed: chamada {} (a liberação direta da Central não tinha chegado)",
                    event.callId());
        }

        count(event.caller(), true, event);
        count(event.callee(), false, event);
        return Result.PROCESSED;
    }

    // Contadores comutativos: aplicar os eventos em qualquer ordem dá o mesmo resultado
    private void count(String number, boolean made, CallCompletedEvent event) {
        jdbc.sql("""
                INSERT INTO extension_stats AS s (number, calls_made, calls_received, answered, missed, rejected,
                                                  talk_seconds, last_call_at, updated_at)
                VALUES (:number, :made, :received, :answered, :missed, :rejected, :talk, :endedAt, now())
                ON CONFLICT (number) DO UPDATE SET
                    calls_made     = s.calls_made + EXCLUDED.calls_made,
                    calls_received = s.calls_received + EXCLUDED.calls_received,
                    answered       = s.answered + EXCLUDED.answered,
                    missed         = s.missed + EXCLUDED.missed,
                    rejected       = s.rejected + EXCLUDED.rejected,
                    talk_seconds   = s.talk_seconds + EXCLUDED.talk_seconds,
                    last_call_at   = GREATEST(s.last_call_at, EXCLUDED.last_call_at),
                    updated_at     = now()
                """)
                .param("number", number)
                .param("made", made ? 1 : 0)
                .param("received", made ? 0 : 1)
                .param("answered", "answered".equals(event.status()) ? 1 : 0)
                .param("missed", "missed".equals(event.status()) ? 1 : 0)
                .param("rejected", "rejected".equals(event.status()) ? 1 : 0)
                .param("talk", (long) event.durationSeconds())
                .param("endedAt", event.endedAt())
                .update();
    }
}
