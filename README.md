# VoIP distribuído

Telefonia de ramais: softphones (MicroSIP, Linphone) se registram e ligam uns para os outros pela
Central, e o áudio passa por nós de mídia que a Central escolhe a cada chamada. Trabalho final de
Sistemas Distribuídos (FURB): quatro serviços em três linguagens, falando por HTTP e por eventos no
SNS/SQS, com Postgres (RDS) e DynamoDB, tudo em ECS emulado pelo MiniStack e criado por Terraform.

O desenho da arquitetura está em [`image.png`](image.png).

| Serviço | Linguagem | O que faz |
| --- | --- | --- |
| [Central](CentralVoip/src/Central.Api) | C# (.NET 10) | Registrar e proxy SIP, API de chamadas, saga da chamada, outbox do evento `call.completed` |
| [Nós de mídia](audio-relay/src/AudioRelay) | C# (.NET 10) | Relay RTP com várias sessões por nó, API de controle e heartbeat no DynamoDB |
| [Ramal](ramal-service/src/main/java/br/furb/voip/ramal) | Java 21 (Spring Boot 3.5) | Cadastro dos ramais, autorização e sessão de cada chamada, estatísticas por ramal |
| [Auditoria](auditoria-voip/app) | Ruby (Rails 8) | Registro de todas as chamadas encerradas e API de consulta |

## Arquitetura

```mermaid
flowchart TB
    SP["Softphones · MicroSIP / Linphone"]

    subgraph C["Central · C#"]
        direction TB
        SIP["central-sip<br/>(SIP UDP 5060)"] --- PG1[("Postgres · central")]
        API["central (API + workers)"] --- PG1
    end
    subgraph M["Nós de mídia · C#"]
        direction LR
        M1["media-1<br/>UDP 10000-10039"]
        M2["media-2<br/>UDP 10100-10139"]
    end
    NODES[("DynamoDB · media-nodes")]
    subgraph R["Ramal · Java"]
        RA["ramal (1 a 3 réplicas)"] --- PG2[("Postgres · ramal")]
    end
    subgraph A["Auditoria · Rails"]
        AA["auditoria (API)"] --- D3[("DynamoDB · chamadas")]
        AC["auditoria-consumer"] --- D3
    end

    SNS{{"SNS · chamadas-encerradas"}}

    SP -- SIP --> SIP
    SP <-. RTP .-> M1 & M2
    SIP & API -- HTTP --> RA
    SIP & API -- HTTP --> M1 & M2
    M1 & M2 -- heartbeat --> NODES
    SIP & API -- Scan --> NODES
    SIP & API -- outbox --> SNS
    SNS -- fila chamadas-encerradas --> AC
    SNS -- fila ramal-chamadas-encerradas --> RA
```

As setas cheias são chamadas síncronas; as pontilhadas são o áudio. Cada serviço tem o seu banco: a
Central e o Ramal usam databases separadas no mesmo RDS Multi-AZ, e a Auditoria usa DynamoDB. O que
a Auditoria e o Ramal sabem do fim de uma chamada chega pelo evento `call.completed`, publicado
**uma vez** no tópico SNS e entregue a uma fila por assinante, cada uma com a sua DLQ. O esquema do
evento está em [`CentralVoip/contracts`](CentralVoip/contracts).

**Por que estas escolhas** (resumo):

- **SNS + SQS:** um evento, vários interessados, cada um com a sua fila, retentativa e DLQ, sem
  broker para manter.
- **Postgres na Central e no Ramal:** a chamada passa por estados (`requested` → `connecting` →
  `ringing` → `in_call` → `completed`/`failed`) e cada transição é um `UPDATE` condicional; o
  `FOR UPDATE SKIP LOCKED` deixa várias réplicas dividirem o trabalho sem pegar a mesma chamada.
- **DynamoDB na Auditoria:** `TransactWriteItems` grava a chamada e a inbox do `messageId` juntas.
- **Nós de mídia persistentes:** o áudio não depende de a Central estar viva; a Central só escolhe o
  nó com mais portas livres pelo heartbeat.
- **MiniStack:** as mesmas APIs da AWS (ECS, RDS, SNS, SQS, DynamoDB, ALB) rodando local, sem conta
  e sem custo.

## Fluxo principal: uma ligação

1. O softphone manda `INVITE` para a `central-sip`, que cria a chamada no banco (`requested`) e
   responde `100 Trying`.
2. Um worker da Central reserva os dois ramais (`connecting`) e pede ao **Ramal** que autorize a
   chamada e abra a sessão.
3. A Central faz Scan na tabela `media-nodes`, escolhe o nó com mais portas livres e abre a sessão de
   áudio nele. A chamada vai para `ringing`.
4. A `central-sip` reescreve o SDP para os dois lados mandarem o áudio ao nó e encaminha o `INVITE`
   ao destino. O destino atende (`200 OK` → `in_call`).
5. No `BYE`, a Central encerra a chamada, libera os ramais e grava o evento na outbox, tudo na mesma
   transação. A outbox publica `call.completed` no SNS. **Vários interessados:** a Auditoria grava a
   chamada e o Ramal libera a sessão e atualiza as estatísticas.
6. **Compensação:** se o Ramal recusar, demorar mais que `MEDIA_TIMEOUT_MS` ou nenhum nó alocar o
   áudio, a Central marca a chamada como `failed`, devolve os ramais e libera a sessão no Ramal e no
   nó. Liberações que falharem ficam em `pending_releases` e são refeitas pelo sweep.

## Como rodar

Pré-requisitos: **Git** e **Docker** (Docker Desktop ou Docker Engine) com **Compose v2**. Não é
preciso instalar .NET, Java, Maven, Ruby nem Terraform: cada serviço é compilado dentro da própria
imagem e o Terraform roda num contêiner. Os scripts de demonstração precisam também do **AWS CLI v2**
(ele só conversa com o MiniStack em `localhost:4566`, com credenciais falsas; não é preciso conta na
AWS).

```sh
git clone <url-do-repositório> voip-distribuido
cd voip-distribuido
docker compose up -d --build
docker compose logs -f terraform
```

A primeira subida compila as quatro imagens e leva alguns minutos. O contêiner `terraform` cria toda
a infraestrutura no MiniStack (VPC em duas zonas, ECS, RDS, SNS, SQS, DynamoDB, ALB, IAM, Cloud Map:
147 recursos) e termina em `== pronto`. Rodar de novo não muda nada.

| O quê | Como acessar |
| --- | --- |
| MiniStack (APIs da AWS) | `http://localhost:4566` |
| Ramal, pelo ALB emulado | `http://localhost:4566/_alb/voip-local-ramal/health` |
| Central (API) | `http://<ip>:8080/health`, com `<ip>` de `docker inspect` do contêiner `ministack-ecs-*-central` |
| Auditoria (API) | `http://<ip>:3000/api/v1/calls`, contêiner `ministack-ecs-*-auditoria` |
| Nós de mídia | `http://<ip>:10000/stats` (media-1) e `http://<ip>:10100/stats` (media-2) |
| SIP | UDP 5060 da `central-sip` (ver [softphones](#softphones-de-verdade)) |

Os serviços rodam na rede Docker `sip-local`. No Linux os IPs dos contêineres respondem direto do
host; no Docker Desktop, use os scripts de `demo/`, que já descobrem os endereços.

| Comando | Efeito |
| --- | --- |
| `docker compose up -d --build` | Compila as imagens e sobe tudo. |
| `docker compose logs -f terraform` | Acompanha a criação da infraestrutura até `== pronto`. |
| `./demo/estado.sh` | Serviços no ar, chamadas, sessões do Ramal, nós de mídia, filas e Auditoria. |
| `docker compose run --rm terraform destroy -auto-approve && docker compose down -v` | **Apaga tudo** (infraestrutura, bancos, filas). |

Não pare o contêiner `ministack` com `docker stop`: ele derruba as tasks e o RDS, e o estado não volta
inteiro. Se isso acontecer, apague tudo com o comando acima e suba de novo.

## Primeiro uso: uma chamada pela API

O Ramal já sobe com os ramais 1001–1040 e 2001–2040. Sem softphone, dá para fazer uma chamada
completa pela API da Central (Linux):

```sh
CENTRAL=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
  $(docker ps --format '{{.Names}}' | grep -E 'central$' | head -1))
for n in 1001 2001; do curl -s -X POST http://$CENTRAL:8080/extensions -H 'Content-Type: application/json' -d "{\"number\":\"$n\"}"; done
ID=$(curl -s -X POST http://$CENTRAL:8080/calls -H 'Content-Type: application/json' \
  -d '{"caller":"1001","callee":"2001"}' | sed -E 's/.*"callId":"([^"]+)".*/\1/')
sleep 2 && curl -s -X POST http://$CENTRAL:8080/calls/$ID/answer
sleep 2 && curl -s -X POST http://$CENTRAL:8080/calls/$ID/hangup
curl -s http://$CENTRAL:8080/calls/$ID
./demo/estado.sh
```

`POST /calls` responde **202** com o `callId`; `GET /calls/{id}` mostra o andamento. No fim, o
`estado.sh` mostra a chamada `completed/answered` na Central, o evento consumido pelo Ramal e o item
gravado na Auditoria.

## Softphones de verdade

**Linux:** suba com o IP da máquina na rede dos softphones. A `central-sip` e os nós de mídia passam a
usar a rede do host e anunciam esse IP no SIP e no SDP.

```sh
LAN_IP=192.168.0.10 docker compose up -d --build
```

**Windows (Docker Desktop):** suba normalmente e ligue as pontes de SIP e RTP:

```powershell
.\demo\pontes-microsip.ps1 -LanIP 192.168.0.10
```

Em cada MicroSIP/Linphone, crie uma conta com servidor e domínio = o IP acima, usuário = um ramal
(`1001`, `2001`…) e sem senha. Ligue de `1001` para `2001`: a chamada aparece no `estado.sh` com o nó
de mídia que carregou o áudio.

## Scripts de demonstração

Com a pilha no ar, na raiz do repositório. Precisam de **bash**, **Docker** e **AWS CLI**; no Windows,
`.\demo\executar.ps1 <cenário>` roda os mesmos roteiros pelo Git Bash, e `.\demo\painel-falhas.ps1`
abre um painel com um botão por cenário.

| Script | Cenário |
| --- | --- |
| `./demo/f1.sh` (e `f1.sh midia`) | **Compensação:** o Ramal falha 100% (ou os nós de mídia caem) e a Central desfaz os passos anteriores. |
| `./demo/f2.sh` | **Serviço morre no meio:** `docker kill` no consumidor da Auditoria durante o processamento; a mensagem volta e não duplica. |
| `./demo/f3.sh` | **Mensagem duplicada:** o mesmo `messageId` publicado 5 vezes no tópico; um efeito só. |
| `./demo/f4.sh` | **Mensagem venenosa:** payload inválido vai para a DLQ depois de N tentativas; as outras seguem. |
| `./demo/f5.sh` (e `f5.sh no`) | **Corrida:** 100 chamadas simultâneas para 10 ramais (ou 100 sessões num nó de 10 slots); nunca passa do limite. |
| `./demo/f6.sh` | **Broker fora:** o MiniStack sai da rede por 30 s; os eventos esperam na outbox e nada se perde. |
| `./demo/f7.sh` (e `f7.sh midia`) | **Resposta tardia:** o Ramal responde depois do prazo e a Central compensa o resultado atrasado. |
| `./demo/f8.sh` | **Escala horizontal:** 3 réplicas do consumidor da Auditoria dividindo a fila. |
| `./demo/escala-ramal.sh` | **Autoescala:** a Central sobe o Ramal de 1 para 3 réplicas conforme as conversas e desce depois. |
| `./demo/todos.sh` | Todos acima em sequência, com o placar `OK`/`FALHOU` no fim (uns 10 minutos). |
| `./demo/restaurar.sh` | Volta o ambiente ao normal se um cenário for interrompido no meio. |

## Onde está cada requisito

| Requisito | Onde |
| --- | --- |
| R1 At-least-once com idempotência | Outbox da Central gravada na mesma transação do fim da chamada ([`CallService.cs`](CentralVoip/src/Central.Api/Domain/CallService.cs), [`OutboxPublisher.cs`](CentralVoip/src/Central.Api/Workers/OutboxPublisher.cs)); inbox da Auditoria na mesma `TransactWriteItems` do efeito ([`call_repository.rb`](auditoria-voip/app/services/call_repository.rb)); inbox `processed_events` do Ramal ([`CallCompletedHandler.java`](ramal-service/src/main/java/br/furb/voip/ramal/events/CallCompletedHandler.java)) |
| R2 Controle de concorrência | `UPDATE` condicional e `FOR UPDATE SKIP LOCKED` na Central ([`CallService.cs`](CentralVoip/src/Central.Api/Domain/CallService.cs)); ramais travados em ordem fixa no Ramal ([`SessionService.java`](ramal-service/src/main/java/br/furb/voip/ramal/session/SessionService.java)); slots de porta no nó de mídia ([`SessionManager.cs`](audio-relay/src/AudioRelay/SessionManager.cs)) |
| R3 API assíncrona | `POST /calls` responde 202; `GET /calls/{id}` mostra o andamento ([`Program.cs`](CentralVoip/src/Central.Api/Program.cs)) |
| R4 Consumidores concorrentes | 2 réplicas da Central e do `auditoria-consumer` em [`terraform.tfvars`](infra-terraform/terraform.tfvars); workers da Central em [`CallWorker.cs`](CentralVoip/src/Central.Api/Workers/CallWorker.cs) |
| R5 Dependência instável | Ramal com `CHAOS_LATENCY_MS` e `CHAOS_FAILURE_RATE` ([`Chaos.java`](ramal-service/src/main/java/br/furb/voip/ramal/chaos/Chaos.java)); prazo `MEDIA_TIMEOUT_MS` e compensação na Central ([`CallWorker.cs`](CentralVoip/src/Central.Api/Workers/CallWorker.cs)) |
| R6 Reconexão | Backoff com jitter na outbox da Central ([`OutboxPublisher.cs`](CentralVoip/src/Central.Api/Workers/OutboxPublisher.cs)), no consumidor da Auditoria ([`sqs_consumer.rb`](auditoria-voip/app/services/sqs_consumer.rb)) e no do Ramal ([`CallCompletedConsumer.java`](ramal-service/src/main/java/br/furb/voip/ramal/events/CallCompletedConsumer.java)) |
| Retry e DLQ | Uma fila e uma DLQ por assinante do tópico em [`sqs.tf`](infra-terraform/sqs.tf) |
| Bônus: infraestrutura como código | [`infra-terraform`](infra-terraform): VPC em duas zonas, NAT por zona, RDS Multi-AZ, um nó de mídia por zona, security groups com saída mínima |
| Bônus: autoescala | A Central ajusta as réplicas do Ramal pela demanda ([`RamalScaler.cs`](CentralVoip/src/Central.Api/Workers/RamalScaler.cs), `ramal_scaling` em [`variables.tf`](infra-terraform/variables.tf)) |
| Bônus: SIP e áudio de verdade | Proxy SIP com estado ([`SipProxy.cs`](CentralVoip/src/Central.Api/Sip/SipProxy.cs)) e relay RTP ([`UdpBridge.cs`](audio-relay/src/AudioRelay/UdpBridge.cs)) com MicroSIP e Linphone |

## Onde está cada coisa

| Pasta | O quê |
| --- | --- |
| [`docker-compose.yml`](docker-compose.yml) | Sistema inteiro: MiniStack, build das quatro imagens e Terraform |
| [`infra-terraform/`](infra-terraform) | Terraform; botões dos cenários de falha em [`demo.tf`](infra-terraform/demo.tf), nós de mídia em [`media.tf`](infra-terraform/media.tf) |
| [`CentralVoip/`](CentralVoip) | Central (C#) e o contrato do evento `call.completed` |
| [`audio-relay/`](audio-relay) | Nós de mídia (C#) |
| [`ramal-service/`](ramal-service) | Ramal (Java); migrações Flyway em `src/main/resources/db/migration` |
| [`auditoria-voip/`](auditoria-voip) | Auditoria (Rails) |
| [`demo/`](demo) | Cenários de falha, estado do sistema e pontes para softphones no Windows |
