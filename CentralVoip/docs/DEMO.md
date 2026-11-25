# Roteiro de demonstração (F1–F8)

Pré-requisito: Docker Desktop, e `docker compose up --build` rodando na raiz do repositório. Use o PowerShell na raiz. Todos os comandos abaixo foram escritos para o compose deste repo; **ensaie antes**, pois ainda não foram executados.

**Ao vivo com SIP real:** registre dois MicroSIP (ex.: `1001` e `2001`, ver `README.md`) e ligue de um para o outro. Cada cenário de falha vira o que o professor vê no telefone: F1/F7 → o chamador recebe erro (503) e o destino nunca toca; F5 → ramal já em chamada responde "Busy" (486). Os scripts abaixo usam a API HTTP do mesmo domínio para gerar carga (100 chamadas, 30 chamadas) sem 100 softphones.

Ferramentas de apoio:

```powershell
.\scripts\demo.ps1 state      # estado do banco: chamadas, ramais, outbox
docker compose logs -f central
```

Para mudar a dependência instável, exporte a variável e recrie a Central:

```powershell
$env:MEDIA_FAILURE_RATE = "1"; docker compose up -d --force-recreate central
```

Volte ao normal com `Remove-Item Env:MEDIA_FAILURE_RATE, Env:MEDIA_LATENCY_MS, Env:MEDIA_TIMEOUT_MS -ErrorAction SilentlyContinue` e recrie de novo.

---

## F1 — Compensação (dependência com 100% de falha)

```powershell
$env:MEDIA_FAILURE_RATE = "1"; docker compose up -d --force-recreate central
.\scripts\demo.ps1 call
.\scripts\demo.ps1 state
```

**Esperado:** a chamada termina `failed` com motivo `media_failure`; os ramais voltam a `available`; o cliente vê isso em `GET /calls/{id}`; nenhum evento na outbox.
**Onde:** `CallService.FailAsync` e `CallWorker.ConnectAsync`.

## F2 — Serviço morre no meio

```powershell
$env:MEDIA_LATENCY_MS = "2000"; $env:MEDIA_TIMEOUT_MS = "10000"
docker compose up -d --force-recreate --scale central=2 central
.\scripts\demo.ps1 load -Count 10   # em outro terminal, logo em seguida:
docker kill (docker compose ps -q central | Select-Object -First 1)
```

**Esperado:** as chamadas presas em `connecting` pela réplica morta são compensadas pela outra após `CONNECTING_STALE_SECONDS` (15 s): `failed` com `connecting_timeout`, ramais liberados. Nenhuma chamada fica duplicada nem travada.
**Atenção ao que dizer:** a Central não *reentrega* e processa de novo; ela **desfaz** a chamada e o cliente precisa ligar de novo. O efeito é aplicado no máximo uma vez. Já o evento `call.completed`, que vai por outbox, é *at-least-once* com `messageId` estável.

## F3 — Mensagem duplicada (consumidor: Auditoria)

```powershell
.\scripts\demo.ps1 duplicate
```

**Esperado:** a Auditoria registra uma única chamada (`calls` e `processed_messages` com 1 linha). Quem demonstra a idempotência é o serviço da Auditoria. Combine com o colega quem executa.

## F4 — Mensagem venenosa (consumidor: Auditoria)

```powershell
.\scripts\demo.ps1 poison
```

**Esperado:** a Auditoria tenta N vezes e manda a mensagem para a DLQ `call-completed-dlq`; as demais mensagens seguem.

## F5 — Corrida pelo recurso (100 requisições, 10 unidades)

```powershell
.\scripts\demo.ps1 race
```

**Esperado:** as 100 requisições recebem 202; no fim, **exatamente 10** chamadas em `ringing` (uma por destino) e 90 `failed` com `callee_busy`.
**Onde:** `CallService.ClaimAndReserveAsync`, com `SELECT … FOR UPDATE` em ordem fixa.
Observação: o recurso escasso aqui é o ramal de destino. Deixe `MEDIA_FAILURE_RATE=0`.

## F6 — Broker fora do ar por 30 s

```powershell
.\scripts\demo.ps1 happy           # confirma o fluxo normal
docker compose stop ministack
.\scripts\demo.ps1 happy           # com o broker parado: o evento fica na outbox
.\scripts\demo.ps1 state           # pendentes > 0
Start-Sleep 30
docker compose start ministack
docker compose run --rm sqs-setup  # recria as filas (o MiniStack não persiste filas)
Start-Sleep 20
.\scripts\demo.ps1 state           # pendentes = 0
```

**Esperado:** a Central continua aceitando chamadas, os logs mostram "Broker/banco indisponível… nova tentativa" com backoff, e a outbox drena sozinha, sem reiniciar nada.
**Limite:** por causa do MiniStack, é preciso recriar a fila depois de religá-lo. Mensagens já enviadas e não consumidas se perdem, enquanto as pendentes na outbox da Central não.

## F7 — Resposta tardia (latência > expiração)

```powershell
$env:MEDIA_LATENCY_MS = "5000"; $env:MEDIA_TIMEOUT_MS = "2000"
docker compose up -d --force-recreate central
.\scripts\demo.ps1 call
docker compose logs central | Select-String "tardia|excedeu"
```

**Esperado:** a chamada vira `failed` com `media_timeout`. Cerca de 3 s depois, o log mostra "Resposta tardia da mídia… compensando": a sessão que chegou atrasada é liberada. Ramais disponíveis.

## F8 — Escala horizontal (3 réplicas)

```powershell
docker compose up -d --scale central=3 central
.\scripts\demo.ps1 load -Count 30
```

**Esperado:** as 30 chamadas terminam sem duplicidade, e o script mostra quantas sessões cada réplica abriu. Quanto à ordenação, a Central pega por `started_at`, mas com réplicas paralelas a ordem de *conclusão* não é garantida. Não há ordenação global; a ordem só importa por chamada, e cada chamada é processada por um worker de cada vez.

---

## Falha surpresa: o que prever

| Se o professor derrubar… | O que acontece |
|---|---|
| Postgres da Central | `/health` retorna 503, as requisições falham, os workers registram erro e retomam sozinhos quando o banco volta |
| Uma réplica da Central | As outras seguem. As chamadas em `connecting` dela são compensadas em até 15 s |
| MiniStack | Igual a F6 |
| Auditoria | A fila acumula eventos, a Central não é afetada, e a Auditoria consome o acúmulo ao voltar |
