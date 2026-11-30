# Patches da Central

Quatro patches, aplicados **nesta ordem** na raiz do repositório da Central. Os três primeiros são desligados por padrão (sem as variáveis, a Central se comporta como antes); o quarto corrige problemas apontados na análise de preparação da defesa.

| Patch | Liga com | O que faz |
|---|---|---|
| `ramal-integration.patch` | `RAMAL_SERVICE_URL` | autoriza cada chamada no Serviço de Ramal (Java) |
| `audio-on-demand.patch` | `AUDIO_RELAY_ENABLED=true` | passo de áudio na saga (era uma task ECS por chamada; o patch 3 troca pelos nós de mídia) |
| `media-nodes.patch` | `AUDIO_RELAY_ENABLED=true` + `AUDIO_NODES_TABLE` | **desenho final**: Scan na tabela `media-nodes` do DynamoDB e sessão no nó com mais portas livres (`media-1`/`media-2`) |
| `defesa-correcoes.patch` | `SNS_TOPIC_ARN` (fanout) + sempre ativo | fanout pelo SNS, liberação remota durável, resultado do BYE sob lock, SIP mais seguro e com retransmissão (seção 4) |

```bash
git apply caminho/para/ramal-integration.patch
git apply caminho/para/audio-on-demand.patch
git apply caminho/para/media-nodes.patch
git apply caminho/para/defesa-correcoes.patch
dotnet build && dotnet test        # 34 testes
```

Conferido do zero: `CentralVoip-main.zip` + os quatro patches gera exatamente o código da pasta `CentralVoip/`.

## 1. Integração com o Serviço de Ramal

| Arquivo | Mudança |
|---|---|
| `src/Central.Api/Media/RamalHttpClient.cs` | novo: implementa `IMediaClient` chamando `POST /sessions` e `DELETE /sessions/{callId}` |
| `src/Central.Api/Config/CentralOptions.cs` | lê `RAMAL_SERVICE_URL` |
| `src/Central.Api/Program.cs` | registra o `RamalHttpClient` quando a variável existe |

O `CallWorker` e o `CallService` não mudam: recusa ou queda do ramal vira `MediaUnavailableException`, e a Central compensa como já fazia (F1/F7), agora entre dois serviços.

A pasta `src/` tem os três arquivos **deste** patch, para quem preferir copiar em vez de usar `git apply`. Eles não incluem o patch de áudio.

### Testar no compose da Central

Suba o serviço de ramal (`docker compose up` no repositório dele, porta 8085) e defina na Central:

```yaml
RAMAL_SERVICE_URL: http://host.docker.internal:8085
```

Depois: bloqueie um ramal (`PUT /extensions/2001` com `"status":"blocked"`), ligue para ele e veja a chamada virar `failed` com os ramais liberados.

## 2. Áudio sob demanda

Sem o patch, o RTP vai direto entre os MicroSIP. Com ele, cada chamada ganha uma task ECS de áudio (ver `audio-relay/README.md`). A task sobe no INVITE e cai no fim da chamada, e o SDP é reescrito para o áudio passar por ela.

A subida da task vira **mais um passo da saga** do `CallWorker`:

```
reserva ramais (banco) → autoriza no ramal (HTTP) → sobe task de áudio (ECS) → toca
        ▲                         ▲                          │
        └──── FailAsync desfaz tudo: libera ramais, DELETE /sessions, StopTask
```

| Arquivo | Mudança |
|---|---|
| `Media/AudioRelay.cs` | novo: `IAudioRelay`, `EcsAudioRelay` (RunTask, DescribeTasks, StopTask) e `DisabledAudioRelay` |
| `Sip/SdpRewriter.cs` | novo: aponta `c=`/`m=audio` para o relay, desliga vídeo, remove ICE e `a=rtcp` |
| `Workers/CallWorker.cs` | passo de áudio depois do ramal, com timeout (`AUDIO_START_TIMEOUT_MS`) e compensação (`audio_failure`/`audio_timeout`) |
| `Domain/CallService.cs` | grava o ARN da task assim que o ECS a aceita; `FailAsync` e `CompleteAsync` fazem `StopTask` (qualquer réplica); slot de portas por sequência no banco |
| `Sip/SipProxy.cs` | busca o endereço da task e reescreve o SDP: tudo que vai ao chamador aponta para a perna A, ao destino para a perna B (INVITE, 200 OK, re-INVITE, UPDATE) |
| `Sip/SipHosting.cs` | chamadas SIP pedem áudio |
| `Program.cs` | registra o cliente ECS; `POST /calls` aceita `"audio": true` (padrão false, para a carga não subir dezenas de tasks); `GET /calls/{id}` mostra a task |
| `Domain/Models.cs`, `Data/Schema.cs` | colunas `audio*` em `calls` (`ADD COLUMN IF NOT EXISTS`) e sequência `audio_slot_seq` |
| `Central.Api.csproj` | `AWSSDK.ECS` |
| testes | `SdpRewriterTests` (3) e um teste de SIP com a task de áudio |

Variáveis (o Terraform preenche tudo quando `audio_relay.enabled = true`): `AUDIO_RELAY_ENABLED`, `AUDIO_CLUSTER`, `AUDIO_TASK_DEFINITION`, `AUDIO_CONTAINER_NAME`, `AUDIO_NETWORK_MODE` (`awsvpc`/`host`), `AUDIO_SUBNETS`, `AUDIO_SECURITY_GROUPS`, `AUDIO_PUBLIC_HOST` (endereço fixo no modo host), `AUDIO_PORT_BASE` (40000), `AUDIO_START_TIMEOUT_MS` (8000).

Para o SIP ainda dar tempo: `SIP_SETUP_TIMEOUT_MS` precisa ser maior que ramal + áudio (o tfvars usa 15000).

Precisa do ECS (MiniStack ou AWS). No compose da Central sozinho, deixe `AUDIO_RELAY_ENABLED` desligado.

## 3. Nós de mídia (desenho final)

O áudio deixa de ter uma task por chamada e passa por **nós de mídia persistentes** (`media-1`, `media-2`, código em `audio-relay/`). Cada nó publica um heartbeat na tabela `media-nodes` a cada 5 s. A Central faz Scan, descarta os nós com heartbeat velho ou sem 4 portas livres e abre a sessão (`PUT /sessions/{callId}`) no que tiver **mais portas livres**. Nó cheio ou fora do ar → tenta o próximo.

```
reserva ramais (banco) → autoriza no ramal (HTTP) → Scan media-nodes + PUT no nó (HTTP) → toca
        ▲                         ▲                          │
        └──── FailAsync desfaz tudo: libera ramais, DELETE /sessions no ramal e no nó
```

| Arquivo | Mudança |
|---|---|
| `Media/MediaNodes.cs` | novo: `IMediaNodeDirectory` (Scan no DynamoDB) e `MediaNodeSelector` (vivo, cabe uma chamada, mais portas livres, empate pelo nome) |
| `Media/AudioRelay.cs` | `MediaNodeAudioRelay` no lugar do `EcsAudioRelay`: PUT com fallback para o próximo nó e prazo no cabeçalho `X-Request-Deadline` (o nó recusa pedido atrasado), DELETE idempotente |
| `Workers/CallWorker.cs` | passo de áudio = alocar no nó (`AUDIO_START_TIMEOUT_MS`), compensação igual (`audio_failure`/`audio_timeout`) |
| `Domain/CallService.cs` | grava nó, URL de controle, host e portas assim que o nó abre a sessão; `FailAsync`/`CompleteAsync` liberam no nó (qualquer réplica) |
| `Domain/Models.cs`, `Data/Schema.cs` | colunas `audio_node` e `audio_node_url` (`ADD COLUMN IF NOT EXISTS`); a sequência de slots sai (quem dá as portas agora é o nó) |
| `Sip/*`, `Program.cs` | SDP aponta para o nó; cliente DynamoDB + `HttpClient` dos nós; `GET /calls/{id}` mostra o nó |
| `Central.Api.csproj` | `AWSSDK.DynamoDBv2` no lugar do `AWSSDK.ECS` |
| `Domain/CallService.cs`, `Data/Schema.cs` | **liberação confiável:** se o `DELETE` no ramal ou no nó falhar no fim da chamada (serviço fora, broker fora no MiniStack), vira uma linha em `pending_releases` e o sweep tenta de novo com backoff. Antes, a sessão ficava aberta no ramal para sempre |
| `Program.cs`, `Media/RamalHttpClient.cs` | prazos curtos para falhar rápido e cair no backoff: SQS 10 s, DynamoDB 5 s, `DELETE` no ramal 5 s (antes: ~100 s e 30 s) |
| testes | `MediaNodeTests` (7: escolha do nó, item incompleto, fallback, nenhum nó vivo, chamada que acaba no meio, prazo do PUT) |

Variáveis (o Terraform preenche quando `media.enabled = true`): `AUDIO_RELAY_ENABLED`, `AUDIO_NODES_TABLE` (`media-nodes`), `AUDIO_NODE_STALE_SECONDS` (15), `AUDIO_START_TIMEOUT_MS` (3000). As variáveis `AUDIO_CLUSTER`, `AUDIO_TASK_DEFINITION` etc. do patch 2 deixam de existir.

## 4. Correções da análise de defesa (25/11)

Cada linha cita o problema da análise (`Analise_Completa_VoIP_e_Preparacao_Defesa.md`, seção 10).

| Arquivo | Mudança | Problema |
|---|---|---|
| `Workers/OutboxPublisher.cs`, `Program.cs`, `Config/CentralOptions.cs`, `Central.Api.csproj` | com `SNS_TOPIC_ARN`, a outbox publica **uma vez** no tópico SNS `chamadas-encerradas`; o SNS entrega uma cópia para cada serviço interessado (Auditoria e Ramal, cada um com a sua fila). Sem a variável, continua publicando direto na fila. `AWSSDK.SimpleNotificationService` | P01, P02 |
| `Domain/CallService.cs` | a intenção de liberar o ramal e o nó de mídia vai para `pending_releases` **na mesma transação** de `CompleteAsync`/`FailAsync`. A primeira tentativa é logo depois do commit (deu certo, apaga a linha); se o processo cair no meio, o sweep de qualquer réplica refaz em 15 s. Antes a linha só era gravada quando a tentativa falhava, e um crash entre o commit e o DELETE deixava a sessão aberta no ramal para sempre | P05 / T01 |
| `Domain/CallService.cs` | `HangupAsync` decide answered/missed **com a linha travada** (`SELECT … FOR UPDATE`): um answer que commitou antes não vira `missed` | P10 / T08 |
| `Domain/CallService.cs` | `ended_at` vem do relógio do banco (`clock_timestamp()` depois do lock), o mesmo de `started_at`/`answered_at`: o evento nunca sai com `endedAt` antes de `answeredAt` | P20 / T37 |
| `Domain/CallService.cs` | `callId` com o UUID inteiro (antes: 8 hex = 32 bits por dia) | ID truncado |
| `Sip/SipProxy.cs` | BYE, re-INVITE, UPDATE, ACK só dos dois lados do diálogo (terceiro recebe 403 e nada acontece); CANCEL só do chamador; INVITE só do endereço IP em que o chamador se registrou | P07, P08 (parcial) / T33 |
| `Sip/SipProxy.cs` | transação SIP com a última resposta guardada: uma retransmissão (resposta perdida no UDP) recebe a mesma resposta de novo, sem repetir o efeito (RFC 3261, 17.2) | P09 / T34 |
| `Sip/SipProxy.cs` | BYE/200/CANCEL que chegam com o banco fora não se perdem: o comando é repetido com backoff por até 10 min (o diálogo SIP já acabou para os ramais) | P06 / T02 |
| `Media/AudioRelay.cs` | PUT sem resposta válida (prazo estourado, conexão caída, resposta ilegível) = alocação **ambígua**: a Central manda DELETE em segundo plano para aquele nó (o nó guarda a marca e recusa o PUT atrasado) | P11 / T19 |
| `Media/MediaNodes.cs` | heartbeat "do futuro" além da tolerância também é descartado | T22 |
| `contracts/` | `callId` com `maxLength` 1024; README explica o fanout | P19 |
| `Workers/RamalScaler.cs`, `Program.cs`, `Config/CentralOptions.cs`, `Central.Api.csproj` | escala do serviço de Ramal pela demanda (`RAMAL_SCALER_*`): uma réplica por conversa em andamento, entre mínimo e máximo, via `ecs:UpdateService`; uma réplica da Central decide por vez (advisory lock). `AWSSDK.ECS` | Ramal sob demanda |
| `Media/RamalHttpClient.cs` | repete o `POST /sessions` (idempotente) em 502/504 ou conexão recusada: réplica do Ramal ainda subindo atrás do balanceador | escala sem perder chamada |
| `Sip/SipProxy.cs` | conversa atendida não tem limite de duração: a limpeza de diálogos esquecidos só pega os nunca atendidos (antes apagava qualquer um com mais de 12 h) | conversa sem limite |
| testes | +11: BYE de terceiro recusado, retransmissão repetindo a resposta, INVITE de outro IP, heartbeat do futuro, cancelamento da alocação ambígua, réplicas do Ramal pela demanda (6 casos). **34 testes** | |
