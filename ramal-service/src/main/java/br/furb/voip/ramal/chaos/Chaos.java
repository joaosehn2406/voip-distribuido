package br.furb.voip.ramal.chaos;

import java.util.concurrent.ThreadLocalRandom;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Component;

import br.furb.voip.ramal.web.ApiException;

/** Injeta latência e falhas antes de abrir a sessão, sem tocar no banco. */
@Component
public class Chaos {

    private static final Logger log = LoggerFactory.getLogger(Chaos.class);

    private final ChaosProperties props;

    public Chaos(ChaosProperties props) {
        this.props = props;
        if (props.latencyMs() > 0 || props.failureRate() > 0) {
            log.warn("Modo caos ligado: latência {} ms, taxa de falha {}", props.latencyMs(), props.failureRate());
        }
    }

    public void beforeOpen(String callId) {
        if (props.latencyMs() > 0) {
            try {
                Thread.sleep(props.latencyMs());
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        if (props.failureRate() > 0 && ThreadLocalRandom.current().nextDouble() < props.failureRate()) {
            log.warn("Falha simulada ao abrir a sessão da chamada {}", callId);
            throw new ApiException(HttpStatus.SERVICE_UNAVAILABLE, "unavailable",
                    "Falha simulada do serviço de ramal (CHAOS_FAILURE_RATE).");
        }
    }
}
