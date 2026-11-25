package br.furb.voip.ramal.session;

import java.time.OffsetDateTime;

/**
 * Autorização de uma chamada da Central.
 *
 * @param sessionId id devolvido à Central (ela grava em calls.media_session_id)
 * @param status    "open" (em andamento) ou "released" (encerrada/compensada)
 */
public record CallSession(
        String callId,
        String sessionId,
        String caller,
        String callee,
        String status,
        OffsetDateTime openedAt,
        OffsetDateTime releasedAt) {
}
