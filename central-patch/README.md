# Patches da Central

Três patches, aplicados **nesta ordem** na raiz do repositório da Central. Todos são desligados por padrão: sem as variáveis, a Central se comporta como hoje.

| Patch | Liga com | O que faz |
|---|---|---|
| `ramal-integration.patch` | `RAMAL_SERVICE_URL` | autoriza cada chamada no Serviço de Ramal (Java) |
| `audio-on-demand.patch` | `AUDIO_RELAY_ENABLED=true` | passo de áudio na saga (era uma task ECS por chamada; o patch 3 troca pelos nós de mídia) |
| `media-nodes.patch` | `AUDIO_RELAY_ENABLED=true` + `AUDIO_NODES_TABLE` | **desenho final**: Scan na tabela `media-nodes` do DynamoDB e sessão no nó com mais portas livres (`media-1`/`media-2`) |

```bash
git apply caminho/para/ramal-integration.patch
git apply caminho/para/audio-on-demand.patch
git apply caminho/para/media-nodes.patch
dotnet build && dotnet test        # 23 testes
```

Conferido do zero: `CentralVoip-main.zip` + os três patches gera exatamente o código da pasta `CentralVoip/`.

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
