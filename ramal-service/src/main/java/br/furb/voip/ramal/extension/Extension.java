package br.furb.voip.ramal.extension;

import java.time.OffsetDateTime;

/**
 * Um ramal do cadastro.
 *
 * @param status             "active" ou "blocked"
 * @param openSessions       chamadas em andamento agora (sessões abertas)
 */
public record Extension(
        String number,
        String owner,
        String department,
        String status,
        int maxConcurrentCalls,
        int openSessions,
        OffsetDateTime updatedAt) {
}
