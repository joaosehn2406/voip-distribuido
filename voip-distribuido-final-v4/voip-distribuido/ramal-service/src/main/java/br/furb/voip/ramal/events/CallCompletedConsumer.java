package br.furb.voip.ramal.events;

import java.net.URI;
import java.time.Duration;
import java.util.List;
import java.util.concurrent.ThreadLocalRandom;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.SmartLifecycle;
import org.springframework.stereotype.Component;

import com.fasterxml.jackson.databind.ObjectMapper;

import software.amazon.awssdk.http.urlconnection.UrlConnectionHttpClient;
import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.sqs.SqsClient;
import software.amazon.awssdk.services.sqs.SqsClientBuilder;
import software.amazon.awssdk.services.sqs.model.Message;
import software.amazon.awssdk.services.sqs.model.ReceiveMessageRequest;

/**
 * Lê a fila do Ramal (assinante do tópico chamadas-encerradas). At-least-once: aplica o efeito (transação com o
 * inbox) e SÓ DEPOIS apaga a mensagem. Falhou = não apaga; a mensagem volta depois da visibilidade e, após
 * maxReceiveCount tentativas, vai para a DLQ. Broker fora: backoff com jitter e reconexão sozinha (R6).
 */
@Component
public class CallCompletedConsumer implements SmartLifecycle {

    private static final Logger log = LoggerFactory.getLogger(CallCompletedConsumer.class);

    private final EventsProperties props;
    private final CallCompletedHandler handler;
    private final ObjectMapper json;

    private volatile boolean running;
    private Thread thread;
    private SqsClient sqs;

    public CallCompletedConsumer(EventsProperties props, CallCompletedHandler handler, ObjectMapper json) {
        this.props = props;
        this.handler = handler;
        this.json = json;
    }

    @Override
    public void start() {
        if (!props.enabled()) {
            log.info("Consumidor de call.completed desligado (EVENTS_QUEUE_URL vazio)");
            return;
        }
        SqsClientBuilder builder = SqsClient.builder()
                .region(Region.of(props.region()))
                .httpClientBuilder(UrlConnectionHttpClient.builder()
                        .connectionTimeout(Duration.ofSeconds(5))
                        .socketTimeout(Duration.ofSeconds(30)));
        if (props.endpoint() != null && !props.endpoint().isBlank()) {
            builder.endpointOverride(URI.create(props.endpoint()));
        }
        sqs = builder.build();
        running = true;
        thread = new Thread(this::run, "call-completed-consumer");
        thread.setDaemon(true);
        thread.start();
    }

    @Override
    public void stop() {
        running = false;
        if (thread != null) {
            try {
                thread.join(2000);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        if (sqs != null) {
            sqs.close();
        }
    }

    @Override
    public boolean isRunning() {
        return running;
    }

    private void run() {
        log.info("Consumidor de call.completed lendo {}", props.queueUrl());
        int failures = 0;
        while (running) {
            try {
                List<Message> messages = sqs.receiveMessage(ReceiveMessageRequest.builder()
                        .queueUrl(props.queueUrl())
                        .maxNumberOfMessages(5)
                        .waitTimeSeconds(20)
                        .visibilityTimeout(props.visibilityTimeout())
                        .build()).messages();
                if (failures > 0) {
                    log.info("Fila de eventos restabelecida depois de {} falha(s)", failures);
                }
                failures = 0;
                for (Message message : messages) {
                    if (!running) {
                        break;
                    }
                    process(message);
                }
            } catch (RuntimeException e) {
                failures++;
                long delayMs = (long) (ThreadLocalRandom.current().nextDouble() * Math.min(30_000, 1000L << Math.min(failures - 1, 5)));
                log.warn("SQS receive falhou ({}); nova tentativa em {} ms", e.getClass().getSimpleName(), delayMs);
                sleep(delayMs);
            }
        }
        log.info("Consumidor de call.completed parado");
    }

    void process(Message message) {
        String messageId = "-";
        String callId = "-";
        try {
            CallCompletedEvent event = CallCompletedEvent.parse(message.body(), json);
            messageId = event.messageId().toString();
            callId = event.callId();
            CallCompletedHandler.Result result = handler.handle(event);
            sqs.deleteMessage(b -> b.queueUrl(props.queueUrl()).receiptHandle(message.receiptHandle()));
            log.info("Evento processado: sqs_id={} message_id={} call_id={} result={}",
                    message.messageId(), messageId, callId, result.name().toLowerCase());
        } catch (InvalidEventException e) {
            log.error("Evento inválido (fica na fila até a DLQ): sqs_id={} message_id={} call_id={} error={}",
                    message.messageId(), messageId, callId, e.getMessage());
        } catch (RuntimeException e) {
            log.error("Falha ao processar evento (volta depois da visibilidade): sqs_id={} message_id={} call_id={} error={}: {}",
                    message.messageId(), messageId, callId, e.getClass().getSimpleName(), e.getMessage());
        }
    }

    private static void sleep(long ms) {
        try {
            Thread.sleep(ms);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
