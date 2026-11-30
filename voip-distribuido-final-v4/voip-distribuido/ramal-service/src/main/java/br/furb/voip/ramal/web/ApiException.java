package br.furb.voip.ramal.web;

import org.springframework.http.HttpStatus;

/** Erro de negócio com status HTTP e um código estável que os clientes podem tratar. */
public class ApiException extends RuntimeException {

    private final HttpStatus status;
    private final String error;

    public ApiException(HttpStatus status, String error, String message) {
        super(message);
        this.status = status;
        this.error = error;
    }

    public HttpStatus status() {
        return status;
    }

    public String error() {
        return error;
    }
}
