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

## API

| Operação | Endpoint | Respostas |
|---|---|---|
| Listar ramais | `GET /extensions` | 200 |
| Consultar | `GET /extensions/{numero}` | 200, 404 |
| Criar/alterar/bloquear | `PUT /extensions/{numero}` `{"owner","department","status":"active\|blocked","maxConcurrentCalls"}` | 200, 400 (campo omitido mantém o valor atual; num ramal novo vale o padrão) |
| **Abrir sessão** (Central) | `POST /sessions` `{"callId","caller","callee"}` | **201** criada, 200 já existia, 403 `extension_blocked`, 404 `extension_not_found`, 409 `extension_busy` / `session_released`, 503 `unavailable` |
| **Liberar** (Central) | `DELETE /sessions/{callId}` | **204** sempre |
| Sessões | `GET /sessions?status=open\|released\|all`, `GET /sessions/{callId}` | 200, 404 |
| Saúde | `GET /health` | 200, 503 |

Erros sempre como `{"error": "codigo", "message": "texto"}`.

Os ramais 1001–1040 e 2001–2040 (os do diagrama da Central) já vêm cadastrados.

## Garantias

- **Idempotente por `callId`:** abrir duas vezes devolve a mesma sessão; liberar duas vezes não é erro.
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

## Rodando

```bash
docker compose up --build          # ramal + Postgres, API em http://localhost:8085
curl localhost:8085/extensions/1001
curl -X POST localhost:8085/sessions -H 'Content-Type: application/json' \
     -d '{"callId":"call-1","caller":"1001","callee":"2001"}'
curl -X DELETE localhost:8085/sessions/call-1
```

Sem Docker: Java 21 + Maven, `mvn spring-boot:run` com um Postgres local.

Stack: Java 21, Spring Boot 3.5 (web + JDBC), Flyway, PostgreSQL.

## Ligando na Central

A Central passa a usar este serviço quando recebe `RAMAL_SERVICE_URL` (ex.: `http://ramal:8080`). Sem essa variável ela continua com a mídia simulada. O adaptador (`RamalHttpClient.cs`) está na pasta `central-patch/` do pacote de integração.
