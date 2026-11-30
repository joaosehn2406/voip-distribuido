package br.furb.voip.ramal.events;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.util.UUID;

import org.junit.jupiter.api.Test;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

/** Contrato call.completed v1 do lado do Ramal: o que é aceito e o que vai para a DLQ. */
class CallCompletedEventTest {

    private final ObjectMapper json = new ObjectMapper();

    private static final String VALID = """
            {"messageId":"6f0d2f6e-4f87-4c1e-9d42-0d3c6f3a8a11","correlationId":"0b9a6b1c-5b8e-4a59-9a43-2f4c2e8c9d10",
             "type":"call.completed","version":1,"occurredAt":"2026-11-20T14:35:00Z",
             "payload":{"callId":"call-20261120-001","caller":"1001","callee":"1002",
                        "startedAt":"2026-11-20T14:30:00Z","answeredAt":"2026-11-20T14:30:15Z",
                        "endedAt":"2026-11-20T14:35:00Z","durationSeconds":285,"status":"answered"}}
            """;

    private ObjectNode valid() throws Exception {
        return (ObjectNode) json.readTree(VALID);
    }

    @Test
    void parsesTheFieldsTheRamalUses() {
        CallCompletedEvent event = CallCompletedEvent.parse(VALID, json);
        assertEquals(UUID.fromString("6f0d2f6e-4f87-4c1e-9d42-0d3c6f3a8a11"), event.messageId());
        assertEquals("call-20261120-001", event.callId());
        assertEquals("1001", event.caller());
        assertEquals("1002", event.callee());
        assertEquals("answered", event.status());
        assertEquals(285, event.durationSeconds());
    }

    @Test
    void acceptsTheEnvelopeWrappedInAnSnsNotification() throws Exception {
        ObjectNode wrapped = json.createObjectNode().put("Type", "Notification").put("Message", VALID);
        assertEquals("call-20261120-001", CallCompletedEvent.parse(json.writeValueAsString(wrapped), json).callId());
    }

    @Test
    void rejectsBrokenJsonAndWrongContract() throws Exception {
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse("{", json));
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse("{\"invalido\": true}", json));

        ObjectNode v2 = valid().put("version", 2);
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse(v2.toString(), json));

        ObjectNode versionAsText = valid().put("version", "1");
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse(versionAsText.toString(), json));

        ObjectNode badId = valid().put("messageId", "nao-e-uuid");
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse(badId.toString(), json));

        ObjectNode badStatus = valid();
        ((ObjectNode) badStatus.get("payload")).put("status", "failed");
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse(badStatus.toString(), json));

        ObjectNode negative = valid();
        ((ObjectNode) negative.get("payload")).put("durationSeconds", -1);
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse(negative.toString(), json));
    }

    @Test
    void callIdHasTheSameLimitAsTheAuditoria() throws Exception {
        ObjectNode atLimit = valid();
        ((ObjectNode) atLimit.get("payload")).put("callId", "c".repeat(1024));
        assertEquals(1024, CallCompletedEvent.parse(atLimit.toString(), json).callId().length());

        ObjectNode tooLong = valid();
        ((ObjectNode) tooLong.get("payload")).put("callId", "c".repeat(1025));
        assertThrows(InvalidEventException.class, () -> CallCompletedEvent.parse(tooLong.toString(), json));
    }
}
