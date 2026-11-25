# Central VoIP (C# / ASP.NET Core)

Serviço **Central** do trabalho final de Sistemas Distribuídos (FURB), um sistema de ramais estilo TeamSpeak. Este repositório contém só a Central; a Auditoria e os demais serviços ficam em repositórios próprios. Visão geral e contrato dos eventos: [docs/CONTEXTO.md](docs/CONTEXTO.md). Roteiro dos cenários de falha: [docs/DEMO.md](docs/DEMO.md).

```
MicroSIP ◄── SIP/UDP ──► Central (C#) ── outbox ──► SQS (MiniStack) ──► Auditoria (outro repositório)
   ▲                         │
   └──── RTP (áudio) ────────┘ Postgres da Central
```
Registrar + proxy **SIP real** (UDP 5060) para os ramais MicroSIP: REGISTER, INVITE, 180 Ringing, 200 OK, ACK, BYE e CANCEL. A Central coordena a reserva dos ramais com compensação e publica `call.completed` para a Auditoria via SQS (MiniStack). O áudio (RTP) vai **direto entre os ramais**: a Central só repassa o SDP.

Subir (na raiz do repositório): `docker compose up --build [--scale central=3]`.
O serviço `central-sip` é a porta SIP (uma única instância, UDP 5060). O serviço `central` escala (HTTP + workers) e compartilha o mesmo banco.

## Configurar o MicroSIP

Em cada ramal: *Add account* → **Account name** e **Username** = o ramal (ex. `1001`), **Domain** e **SIP Server** = o IP da máquina que roda o compose (porta 5060), **Password** vazia, transporte **UDP**. Defina `SIP_PUBLIC_HOST` com esse IP antes de subir (`$env:SIP_PUBLIC_HOST="192.168.0.10"`). Se tudo roda no mesmo PC, use `127.0.0.1`.
Ramais do diagrama: 1001–1040 (origem) e 2001–2040 (destino). Não há autenticação digest: qualquer cliente pode se registrar.

### Como a chamada SIP vira o fluxo distribuído

1. `INVITE` → a Central responde `100 Trying` e cria a chamada (`requested`).
2. O worker (qualquer réplica) reserva os dois ramais e leva a chamada a `ringing`. Se falhar, a compensação libera os ramais e o chamador recebe `486 Busy Here`, `404` ou `503`.
3. Só então o INVITE é encaminhado ao destino (com `Record-Route`, para o BYE passar pela Central). `180`/`200` voltam ao chamador.
4. `200 OK` → `in_call`. `BYE` (de qualquer lado) → `completed/answered`; `CANCEL` ou 30 s sem resposta → `missed` (+`408`); rejeição (486/603) → `rejected`. Cada encerramento publica `call.completed` via outbox.

Limitações assumidas: registros SIP ficam em memória do `central-sip` (um restart exige novo REGISTER, o que o MicroSIP faz sozinho); sem autenticação digest; sem TCP/TLS; um ramal cujo cliente morre no meio de uma chamada continua "ocupado" (não há timeout de chamada em andamento).
O passo de "sessão de mídia" do worker (`MEDIA_*`) é apenas a **dependência instável simulada**, ponto de encaixe do serviço de autorização/limites; não há mídia passando pela Central.

Configuração, sempre por variável de ambiente: `DATABASE_CONNECTION_STRING`, `AWS_ENDPOINT_URL`, `SQS_QUEUE_URL` ou `SQS_QUEUE_NAME`, `MEDIA_LATENCY_MS`, `MEDIA_FAILURE_RATE`, `MEDIA_TIMEOUT_MS`, `RING_TIMEOUT_SECONDS`, `CONNECTING_STALE_SECONDS`.

## API HTTP (administração, testes e carga)

O mesmo domínio também é exposto por HTTP/JSON, útil para scripts de carga (F5/F8) sem 100 softphones.

| Operação | Endpoint | Resposta |
|---|---|---|
| REGISTER | `POST /extensions` `{"number":"1001"}` | 200 |
| INVITE | `POST /calls` `{"caller":"1001","callee":"2001"}` | **202** `{callId}` + `Location` |
| status | `GET /calls/{id}` | `requested → connecting → ringing → in_call → completed` ou `failed` |
| 200 OK | `POST /calls/{id}/answer` | 204 / 409 |
| rejeição | `POST /calls/{id}/reject` | 204 / 409 |
| BYE | `POST /calls/{id}/hangup` | 204 / 409 |
| saúde | `GET /health` | 200 / 503 |

## Fluxo e requisitos

1. `POST /calls` grava `requested` e responde 202 (**R3**).
2. `CallWorker` pega a chamada com `FOR UPDATE SKIP LOCKED` (réplicas não pegam a mesma, **R4/F8**) e reserva os dois ramais com `SELECT … FOR UPDATE` em ordem fixa (**R2/F5**).
3. Abre a sessão de mídia, a dependência instável configurável (**R5**). Falha ou timeout → compensação: `failed` e ramais liberados (**F1**). Resposta tardia → sessão liberada (**F7**). Réplica morta → o *sweep* compensa chamadas presas em `connecting` (**F2**).
4. Chamadas tocando além de `RING_TIMEOUT_SECONDS` viram `missed`.
5. Ao encerrar, o estado, a liberação dos ramais e o evento na tabela `outbox` vão na **mesma transação**.
6. `OutboxPublisher` envia ao SQS com `messageId` estável (at-least-once; a Auditoria deduplica, **F3**), com backoff e reconexão automática (**R6/F6**).

Duração = segundos entre `answeredAt` e `endedAt`, arredondado para baixo; 0 se não atendida. Chamadas `failed` não geram evento (o contrato v1 só tem `answered`, `missed` e `rejected`).

## Testes

```bash
dotnet test
```

Validam o evento gerado contra `contracts/call.completed.v1.schema.json`.

