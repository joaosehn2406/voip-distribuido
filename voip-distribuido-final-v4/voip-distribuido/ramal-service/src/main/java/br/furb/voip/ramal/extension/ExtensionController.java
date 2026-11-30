package br.furb.voip.ramal.extension;

import java.util.List;
import java.util.Set;
import java.util.regex.Pattern;

import org.springframework.http.HttpStatus;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import br.furb.voip.ramal.web.ApiException;

/** Cadastro de ramais: listar, consultar, criar/alterar (inclusive bloquear). */
@RestController
@RequestMapping("/extensions")
public class ExtensionController {

    private static final Pattern NUMBER = Pattern.compile("[0-9A-Za-z_-]{1,20}");
    private static final Set<String> STATUSES = Set.of("active", "blocked");

    public record UpsertRequest(String owner, String department, String status, Integer maxConcurrentCalls) {
    }

    private final ExtensionRepository extensions;

    public ExtensionController(ExtensionRepository extensions) {
        this.extensions = extensions;
    }

    @GetMapping
    public List<Extension> list() {
        return extensions.findAll();
    }

    @GetMapping("/{number}")
    public Extension get(@PathVariable String number) {
        return extensions.find(number).orElseThrow(() -> notFound(number));
    }

    @PutMapping("/{number}")
    public Extension upsert(@PathVariable String number, @RequestBody UpsertRequest req) {
        if (!NUMBER.matcher(number).matches()) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request",
                    "Número de ramal inválido: use até 20 letras, dígitos, '-' ou '_'.");
        }
        // Campo omitido (null) = mantém o valor atual; num ramal novo, vale o padrão (ver repositório).
        // Assim {"status":"blocked"} só bloqueia, sem apagar departamento nem limite.
        String status = req.status();
        if (status != null && !STATUSES.contains(status)) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request", "status deve ser active ou blocked.");
        }
        Integer max = req.maxConcurrentCalls();
        if (max != null && max < 1) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request", "maxConcurrentCalls deve ser >= 1.");
        }
        String owner = req.owner() == null || req.owner().isBlank() ? null : req.owner();
        // Mesmos limites das colunas (V1__schema.sql): entrada longa é erro do cliente (400), não 500 do banco
        if (owner != null && owner.length() > 120) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request", "owner aceita até 120 caracteres.");
        }
        if (req.department() != null && req.department().length() > 60) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "invalid_request", "department aceita até 60 caracteres.");
        }

        extensions.upsert(number, owner, req.department(), status, max);
        return extensions.find(number).orElseThrow(() -> notFound(number));
    }

    private static ApiException notFound(String number) {
        return new ApiException(HttpStatus.NOT_FOUND, "extension_not_found", "Ramal " + number + " não cadastrado.");
    }
}
