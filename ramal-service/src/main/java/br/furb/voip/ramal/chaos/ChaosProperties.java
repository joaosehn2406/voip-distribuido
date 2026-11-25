package br.furb.voip.ramal.chaos;

import org.springframework.boot.context.properties.ConfigurationProperties;

/**
 * Atraso e taxa de falha simulados na abertura de sessão.
 *
 * @param latencyMs   espera antes de responder (CHAOS_LATENCY_MS)
 * @param failureRate probabilidade de responder 503, entre 0 e 1 (CHAOS_FAILURE_RATE)
 */
@ConfigurationProperties(prefix = "ramal.chaos")
public record ChaosProperties(long latencyMs, double failureRate) {
}
