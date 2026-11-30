# Serviço de Ramal (Java)

Terceira linguagem e quarto serviço do trabalho de Sistemas Distribuídos (FURB). É o **dono do cadastro de ramais** e **autoriza cada chamada** da Central.

Ele ocupa o lugar da "sessão de mídia" simulada da Central (`IMediaClient`), que o próprio código dela descreve como o ponto de encaixe de um serviço de autorização/limites. Com isso o grupo ganha a **transação com compensação entre serviços**, que estava pendente:

```
MicroSIP ──INVITE──► Central                                     Serviço de Ramal
                       │ reserva os ramais no banco dela
                       │──────── POST /sessions ───────────────► valida e reserva (passo da saga)
                       │◄─────── 201 / 403 / 404 / 409 / 503 ────
                       │ toca o destino ...
                       │ BYE, falha ou timeout
                       └──────── DELETE /sessions/{callId} ─────► libera (compensação, idempotente)
```

Se o ramal recusar (inexistente, bloqueado, no limite, fora do ar), a Central faz o que já fazia com a mídia: marca `failed`, libera os ramais e o MicroSIP recebe erro.

**Também consome eventos.** A Central publica o `call.completed` uma vez no tópico SNS `chamadas-encerradas`; este serviço tem a sua própria fila assinante (`ramal-chamadas-encerradas`, com DLQ) e, para cada evento, numa única transação do Postgres:

1. grava o `messageId` no inbox `processed_events` (repetido = duplicata, nada mais acontece; mesmo `messageId` com outro `callId` = conflito → DLQ);
2. libera a sessão da chamada se ela ainda estiver `open` (a liberação HTTP da Central pode ter se perdido: é o caminho durável, garantido pela outbox);
3. soma as estatísticas do chamador e do destino (`extension_stats`: feitas, recebidas, atendidas, perdidas, recusadas, segundos de conversa). Contadores comutativos: a ordem de entrega não importa.

A mensagem só é apagada da fila depois do commit (at-least-once). Com o broker fora, o consumidor tenta de novo com backoff e reconecta sozinho.

## API

| Operação | Endpoint | Respostas |
|---|---|---|
| Listar ramais | `GET /extensions` | 200 |
| Consultar | `GET /extensions/{numero}` | 200, 404 |
| Criar/alterar/bloquear | `PUT /extensions/{numero}` `{"owner","department","status":"active\|blocked","maxConcurrentCalls"}` | 200, 400 (campo omitido mantém o valor atual; num ramal novo vale o padrão) |
| **Abrir sessão** (Central) | `POST /sessions` `{"callId","caller","callee"}` | **201** criada, 200 já existia, 403 `extension_blocked`, 404 `extension_not_found`, 409 `extension_busy` / `session_released`, 503 `unavailable` |
| **Liberar** (Central) | `DELETE /sessions/{callId}` | **204** sempre |
| Sessões | `GET /sessions?status=open\|released\|all`, `GET /sessions/{callId}` | 200, 404 |
| Estatísticas (eventos) | `GET /stats/extensions`, `GET /extensions/{numero}/stats` | 200, 404 |
| Eventos processados | `GET /stats/events` (últimos 100 `messageId`) | 200 |
| Saúde | `GET /health` | 200, 503 |

Erros sempre como `{"error": "codigo", "message": "texto"}`.

Os ramais 1001–1040 e 2001–2040 (os do diagrama da Central) já vêm cadastrados.

## Garantias

- **Idempotente por `callId`:** abrir duas vezes devolve a mesma sessão; liberar duas vezes não é erro. A mesma chave com **outros participantes** é recusada (`409 session_conflict`): não é repetição, é outro pedido.
- **Cadastro:** `owner` até 120 caracteres e `department` até 60 (os limites das colunas); passar disso é 400, não 500.
- **Capacidade (regra única):** a Central admite **uma chamada por ramal** (a linha SIP do softphone fica ocupada: 486 Busy); `maxConcurrentCalls` aqui é o **teto administrativo** do ramal. Uma chamada só passa se os dois permitirem, então hoje o efetivo é 1. Subir o limite aqui sozinho não libera uma segunda chamada simultânea pela Central (seria preciso a Central contar sessões em vez de available/busy).
- **Compensação que chega antes da abertura** (rede lenta, F7): o `DELETE` deixa uma marca, e o `POST` atrasado é recusado com `409 session_released`. Nenhum ramal fica preso.
- **Corrida pelo mesmo ramal:** os dois ramais são travados (`SELECT … FOR UPDATE`) sempre na mesma ordem, então duas chamadas simultâneas nunca se travam e só uma passa do limite.
- **Banco próprio** (PostgreSQL, migrations com Flyway).

## Dependência instável (R5)

Para repetir os cenários F1 e F7 da Central agora atravessando a rede:

| Variável | Efeito |
|---|---|
| `CHAOS_FAILURE_RATE=1` | toda abertura responde 503 → Central compensa (F1) |
| `CHAOS_LATENCY_MS=5000` | responde depois do `MEDIA_TIMEOUT_MS` da Central (3 s) → Central compensa e a abertura atrasada é recusada (F7) |

## Configuração (variáveis de ambiente)

`DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `PORT` (padrão 8080), `CHAOS_LATENCY_MS`, `CHAOS_FAILURE_RATE`.
Eventos: `EVENTS_QUEUE_URL` (vazia = consumidor desligado, como no `docker compose` isolado), `SQS_ENDPOINT` (só MiniStack), `AWS_REGION`, `EVENTS_VISIBILITY_TIMEOUT` (padrão 60).

## Rodando

```bash
docker compose up --build          # ramal + Postgres, API em http://localhost:8085
curl localhost:8085/extensions/1001
curl -X POST localhost:8085/sessions -H 'Content-Type: application/json' \
     -d '{"callId":"call-1","caller":"1001","callee":"2001"}'
curl -X DELETE localhost:8085/sessions/call-1
```

Sem Docker: Java 21 + Maven, `mvn spring-boot:run` com um Postgres local.

Stack: Java 21, Spring Boot 3.5 (web + JDBC), Flyway, PostgreSQL, AWS SDK v2 (SQS, cliente HTTP do JDK).

Testes: `mvn test` (JUnit 5; contrato do `call.completed` do lado do Ramal: campos usados, envelope SNS, versão, status, limite do `callId`). Rodam no `docker build`: a imagem só sai se passarem.

## Ligando na Central

A Central passa a usar este serviço quando recebe `RAMAL_SERVICE_URL` (ex.: `http://ramal:8080`). Sem essa variável ela continua com a mídia simulada. O adaptador (`RamalHttpClient.cs`) está na pasta `central-patch/` do pacote de integração.
