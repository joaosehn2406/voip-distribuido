package br.furb.voip.ramal.events;

import org.springframework.boot.context.properties.ConfigurationProperties;

/**
 * Consumidor do call.completed.
 *
 * @param queueUrl          fila deste serviço, assinante do tópico (EVENTS_QUEUE_URL); vazia = desligado
 * @param endpoint          endpoint do SQS (SQS_ENDPOINT; só no MiniStack)
 * @param region            região (AWS_REGION)
 * @param visibilityTimeout segundos que a mensagem fica invisível enquanto é processada
 */
@ConfigurationProperties(prefix = "ramal.events")
public record EventsProperties(String queueUrl, String endpoint, String region, int visibilityTimeout) {

    public boolean enabled() {
        return queueUrl != null && !queueUrl.isBlank();
    }
}
