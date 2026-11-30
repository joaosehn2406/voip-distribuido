package br.furb.voip.ramal.events;

import java.nio.charset.StandardCharsets;
import java.time.OffsetDateTime;
import java.time.format.DateTimeParseException;
import java.util.Set;
import java.util.UUID;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;

/**
 * Evento call.completed v1 (contracts/call.completed.v1.schema.json), só com o que este serviço usa.
 * A validação completa do contrato é da Auditoria; aqui recusamos o que impediria aplicar o efeito.
 */
public record CallCompletedEvent(
        UUID messageId,
        String callId,
        String caller,
        String callee,
        String status,
        int durationSeconds,
        OffsetDateTime endedAt) {

    static final int MAX_CALL_ID_BYTES = 1024;
    private static final Set<String> STATUSES = Set.of("answered", "missed", "rejected");

    public static CallCompletedEvent parse(String body, ObjectMapper json) {
        JsonNode root;
        try {
            root = json.readTree(unwrapSns(body, json));
        } catch (JsonProcessingException e) {
            throw new InvalidEventException("JSON inválido");
        }
        if (root == null || !root.isObject()) {
            throw new InvalidEventException("envelope não é um objeto");
        }
        if (!"call.completed".equals(text(root, "type"))) {
            throw new InvalidEventException("type diferente de call.completed");
        }
        JsonNode version = root.get("version");
        if (version == null || !version.isInt() || version.intValue() != 1) {
            throw new InvalidEventException("version diferente de 1");
        }
        UUID messageId = uuid(text(root, "messageId"));
        JsonNode payload = root.get("payload");
        if (payload == null || !payload.isObject()) {
            throw new InvalidEventException("payload ausente");
        }
        String callId = required(payload, "callId");
        if (callId.getBytes(StandardCharsets.UTF_8).length > MAX_CALL_ID_BYTES) {
            throw new InvalidEventException("callId maior que " + MAX_CALL_ID_BYTES + " bytes");
        }
        String status = required(payload, "status");
        if (!STATUSES.contains(status)) {
            throw new InvalidEventException("status inválido");
        }
        JsonNode duration = payload.get("durationSeconds");
        if (duration == null || !duration.isInt() || duration.intValue() < 0) {
            throw new InvalidEventException("durationSeconds inválido");
        }
        OffsetDateTime endedAt;
        try {
            endedAt = OffsetDateTime.parse(required(payload, "endedAt"));
        } catch (DateTimeParseException e) {
            throw new InvalidEventException("endedAt inválido");
        }
        return new CallCompletedEvent(messageId, callId, required(payload, "caller"), required(payload, "callee"),
                status, duration.intValue(), endedAt);
    }

    /**
     * A assinatura usa raw delivery (o corpo é o envelope). Se vier embrulhado numa notificação SNS
     * (assinatura sem raw delivery), usa o campo Message.
     */
    static String unwrapSns(String body, ObjectMapper json) {
        try {
            JsonNode node = json.readTree(body);
            if (node != null && node.isObject() && "Notification".equals(text(node, "Type"))
                    && node.path("Message").isTextual()) {
                return node.get("Message").asText();
            }
        } catch (JsonProcessingException e) {
            // não é JSON: o parse principal recusa
        }
        return body;
    }

    private static String text(JsonNode node, String field) {
        JsonNode value = node.get(field);
        return value != null && value.isTextual() ? value.asText() : null;
    }

    private static String required(JsonNode node, String field) {
        String value = text(node, field);
        if (value == null || value.isBlank()) {
            throw new InvalidEventException(field + " ausente");
        }
        return value;
    }

    private static UUID uuid(String value) {
        try {
            if (value == null || value.length() != 36) {
                throw new IllegalArgumentException();
            }
            return UUID.fromString(value);
        } catch (IllegalArgumentException e) {
            throw new InvalidEventException("messageId não é UUID");
        }
    }
}
