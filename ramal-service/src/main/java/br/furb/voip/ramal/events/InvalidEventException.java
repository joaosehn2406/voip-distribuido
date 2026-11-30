package br.furb.voip.ramal.events;

/** Mensagem que nunca vai dar certo (JSON quebrado, contrato errado, messageId reutilizado): fica na fila até a DLQ. */
public class InvalidEventException extends RuntimeException {

    public InvalidEventException(String message) {
        super(message);
    }
}
