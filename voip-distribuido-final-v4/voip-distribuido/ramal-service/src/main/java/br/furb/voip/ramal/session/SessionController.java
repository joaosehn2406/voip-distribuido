package br.furb.voip.ramal.session;

import java.util.List;
import java.util.Set;

import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import br.furb.voip.ramal.chaos.Chaos;
import br.furb.voip.ramal.web.ApiException;

/**
 * Usado pela Central (no lugar da antiga "sessão de mídia" simulada).
 *
 * POST   /sessions          abre: 201 criada, 200 já existia, 403/404/409 recusada, 503 indisponível
 * DELETE /sessions/{callId} libera/compensa: sempre 204
 */
@RestController
@RequestMapping("/sessions")
public class SessionController {

    private static final Set<String> FILTERS = Set.of("open", "released", "all");

    public record OpenRequest(String callId, String caller, String callee) {
    }

    private final SessionService sessions;
    private final Chaos chaos;

    public SessionController(SessionService sessions, Chaos chaos) {
        this.sessions = sessions;
        this.chaos = chaos;
    }

    @PostMapping
    public ResponseEntity<CallSession> open(@RequestBody OpenRequest req) {
        if (isBlank(req.callId()) || isBlank(req.caller()) || isBlank(req.callee())) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request", "callId, caller e callee são obrigatórios.");
        }
        if (req.caller().equals(req.callee())) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request", "Um ramal não pode ligar para ele mesmo.");
        }

        chaos.beforeOpen(req.callId());
        SessionService.OpenResult result = sessions.open(req.callId(), req.caller(), req.callee());
        return ResponseEntity.status(result.created() ? HttpStatus.CREATED : HttpStatus.OK).body(result.session());
    }

    @DeleteMapping("/{callId}")
    public ResponseEntity<Void> release(@PathVariable String callId) {
        sessions.release(callId);
        return ResponseEntity.noContent().build();
    }

    @GetMapping
    public List<CallSession> list(@RequestParam(defaultValue = "open") String status) {
        if (!FILTERS.contains(status)) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request", "status deve ser open, released ou all.");
        }
        return sessions.list(status);
    }

    @GetMapping("/{callId}")
    public CallSession get(@PathVariable String callId) {
        return sessions.find(callId).orElseThrow(() -> new ApiException(HttpStatus.NOT_FOUND, "session_not_found",
                "Nenhuma sessão para a chamada " + callId + "."));
    }

    private static boolean isBlank(String s) {
        return s == null || s.isBlank();
    }
}
