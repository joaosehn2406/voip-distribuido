package br.furb.voip.ramal;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.properties.ConfigurationPropertiesScan;

/**
 * Serviço de Ramal: dono do cadastro de ramais e da autorização de cada chamada.
 *
 * A Central abre uma "sessão" aqui antes de tocar o destino (passo da saga) e a libera
 * ao encerrar ou ao compensar uma falha. Ramal inexistente, bloqueado ou no limite de
 * chamadas simultâneas faz a Central desfazer a chamada.
 */
@SpringBootApplication
@ConfigurationPropertiesScan
public class RamalApplication {

    public static void main(String[] args) {
        SpringApplication.run(RamalApplication.class, args);
    }
}
