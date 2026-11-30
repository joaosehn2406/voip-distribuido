# VoIP distribuído: Central + nós de mídia + Auditoria (Terraform + MiniStack)

Terraform que sobe os microsserviços em ECS, numa subnet privada, rodando localmente no MiniStack (`localhost:4566`). O mesmo código sobe na AWS real com `use_ministack = false`. O frontend são softphones de verdade (MicroSIP, Linphone). O áudio de cada chamada passa por um dos **nós de mídia** (`media-1`, `media-2`), e a Central escolhe o nó pelo heartbeat no DynamoDB.

```
                         ┌─► SQS chamadas-encerradas ──► Auditoria (consumer, transação) ──► DynamoDB chamadas + inbox
  SNS chamadas-encerradas┤                                                                  ▲
                         └─► SQS ramal-chamadas-encerradas ──► Ramal (libera sessão + estatísticas, inbox no Postgres)
                         ▲ outbox (publica 1 vez)                                           │
Ramal 1001 ◄──SIP──► Central SIP ◄──SIP──► Ramal 1002                      API /api/v1/calls (lê)
 (MicroSIP)      (registrar + proxy)       (Linphone)
     ┆               │            │             ┆
     ┆ RTP     PUT /sessions   PUT /sessions    ┆ RTP
     ┆               ▼            ▼             ┆
     └┄┄┄┄┄┄┄► media-1 relay RTP    media-2 relay RTP ◄┄┄┄┄┄┄┘
               UDP 10000-10039      UDP 10100-10139
                     │ heartbeat 5 s       │ heartbeat 5 s
                     ▼                     ▼
               DynamoDB media-nodes ◄┄┄┄┄ Scan da Central: nó com mais portas livres

Interno (fora do desenho): a Central autoriza cada chamada no ramal (Java) e guarda o próprio estado no RDS.
```

## Serviços ECS

| Serviço ECS | Linguagem | O que faz | Portas |
|---|---|---|---|
| `central-sip` | C# | Registrar/proxy SIP dos softphones, uma instância | 5060/udp, 8080/tcp |
| `central` | C# | HTTP + workers (escala, R4/F8) | 8080/tcp |
| `media-1` | C# | Relay RTP persistente (código do `audio-relay/`) | 10000-10039/udp, controle 10000/tcp |
| `media-2` | C# | Idem, outra faixa | 10100-10139/udp, controle 10100/tcp |
| `auditoria-consumer` | Ruby | Consome `chamadas-encerradas` e grava `chamadas` + inbox numa transação; **2 réplicas** por padrão (R4) | nenhuma |
| `auditoria` | Ruby | API `/api/v1/calls`, lendo `chamadas` | 3000/tcp |
| `ramal` | Java | Cadastro de ramais + autorização de cada chamada; consome `ramal-chamadas-encerradas` | 8080/tcp |

## Dados

| Onde | Quem grava | Quem lê |
|---|---|---|
| DynamoDB `chamadas` (chave `call_id`) | `auditoria-consumer` (upsert idempotente) | `auditoria` (API) |
| DynamoDB `auditoria-mensagens` (chave `message_id`) | `auditoria-consumer`, na mesma `TransactWriteItems` do item | `auditoria-consumer` (dedup) |
| DynamoDB `media-nodes` (chave `node_id`, TTL em `expires_at`) | cada nó de mídia, a cada 5 s | Central (Scan) |
| SNS `chamadas-encerradas` | Central (outbox, uma publicação por evento) | entrega nas duas filas abaixo (raw delivery) |
| SQS `chamadas-encerradas` (+ `-dlq`) | SNS | `auditoria-consumer` |
| SQS `ramal-chamadas-encerradas` (+ `-dlq`) | SNS | `ramal` |
| RDS PostgreSQL: databases `central` e `ramal` | Central e ramal | só o dono de cada uma |

No RDS, cada serviço tem usuário e senha próprios e só tem `CONNECT` na sua database. Quem cria databases e usuários é o container **`db-init`** de cada task (`scripts/db-init.sh`, imagem `postgres:16-alpine`): sobe com o usuário master, cria ou atualiza o usuário e a database, e termina; o app só sobe depois (`dependsOn: SUCCESS`). No MiniStack o `dependsOn` é ignorado, mas a Central tenta conectar por 60 s e o ramal por ~2,5 min.

## Fluxo de uma chamada

1. O softphone manda `INVITE` para a `central-sip`.
2. A Central reserva os ramais no banco dela e chama `POST /sessions` no **ramal**, que confere se os dois existem, estão ativos e não passaram do limite. Recusa, queda ou demora → compensação (`failed`, ramais liberados, erro SIP para o chamador).
3. **Áudio:** a Central faz Scan em `media-nodes`, descarta nós com heartbeat mais velho que `stale_seconds` ou sem 4 portas livres, e pede a sessão (`PUT /sessions/{callId}`) ao nó com **mais portas livres**. Nó cheio (503) ou fora do ar → tenta o próximo. Nenhum nó → `failed` (`audio_failure`/`audio_timeout`), tudo compensado.
4. O SDP é reescrito: o chamador manda o áudio para a perna A do nó, o destino para a perna B. O destino toca.
5. No `BYE`, a Central grava, na mesma transação, o encerramento, as liberações pendentes (ramal e nó) e o `call.completed` na outbox. Depois do commit libera a sessão no nó e no ramal (falhou ou caiu = o sweep refaz). A outbox publica o evento uma vez no SNS, que entrega uma cópia à Auditoria (grava `chamadas`) e outra ao Ramal (libera a sessão, se ainda aberta, e soma estatísticas).

Cada chamada ocupa 4 portas do nó (RTP + RTCP de cada perna): 40 portas = 10 chamadas por nó. O nó publica o heartbeat a cada 5 s **e** logo depois de cada alocação ou liberação, então a segunda chamada simultânea já vai para o outro nó.

## Multi-AZ, rede privada e escala

- **Duas zonas** (`az_count = 2`): uma subnet pública e uma privada em cada; **um NAT Gateway por zona** (`nat_gateway_per_az`), com a subnet privada saindo pelo da própria zona; **RDS Multi-AZ** (`db_multi_az`); `media-1` na zona A e `media-2` na B; `central` e `auditoria` com 2 réplicas (o consumer também).
- **Containers em subnets privadas, só com saída**: nenhuma task tem IP público. Security groups com permissão mínima: entrada só de quem chama (`ingress_from_services`/`ingress_cidrs`), saída só para 443 (APIs da AWS), 5432 (SG do banco), a porta do serviço chamado (SG dele), UDP para a rede dos ramais (entrada SIP e nós de mídia) e 4566 no MiniStack. O banco não tem saída.
- **Ramal sob demanda** (`ramal_scaling`): a Central (worker `RamalScaler`) ajusta o `desiredCount` do serviço do Ramal: uma réplica por conversa em andamento, de `min` a `max`, descendo `scale_in_seconds` depois de a demanda cair. Um `terraform apply` volta o serviço para o `desired_count` do tfvars (o mínimo) e a Central reajusta em segundos.

## Como os serviços se acham

| Ligação | AWS real | MiniStack |
|---|---|---|
| Central → Ramal (HTTP) | DNS do Cloud Map: `http://ramal.voip.internal:8080` | ALB interno emulado: `http://ministack:4566/_alb/voip-local-ramal` |
| Central → nó de mídia | `control_url` publicado pelo nó no heartbeat | idem |
| Serviços → SQS / DynamoDB | endpoint padrão + task role | `http://ministack:4566` + credenciais `test` |
| Serviços → Postgres | endpoint do RDS | IP do container Postgres na rede `sip-local` |

## O que cada container recebe

| Serviço | Variáveis |
|---|---|
| Central | `DATABASE_CONNECTION_STRING` (secret), `SNS_TOPIC_ARN`, `SQS_QUEUE_NAME`, `RAMAL_SERVICE_URL`, `AUDIO_RELAY_ENABLED`, `AUDIO_NODES_TABLE`, `AUDIO_NODE_STALE_SECONDS`, `AUDIO_START_TIMEOUT_MS`, `MEDIA_TIMEOUT_MS`, `RING_TIMEOUT_SECONDS`, `SIP_*` |
| Nós de mídia | `NODE_ID`, `PORT_MIN`, `PORT_MAX`, `CONTROL_PORT`, `MEDIA_NODES_TABLE`, `HEARTBEAT_SECONDS`, `IDLE_TIMEOUT_SECONDS`, `ADVERTISE_HOST` (modo host) |
| Auditoria (API) | `DYNAMODB_CALLS_TABLE`, `DYNAMODB_ENDPOINT` (só MiniStack), `SECRET_KEY_BASE` (gerado), `RAILS_ENV=production` |
| Consumer | o mesmo da API + `DYNAMODB_INBOX_TABLE`, `SQS_QUEUE_URL`, `SQS_ENDPOINT` (só MiniStack), `SQS_VISIBILITY_TIMEOUT` |
| Ramal | `DB_HOST/PORT/NAME/USER/PASSWORD` (secret), `EVENTS_QUEUE_URL`, `SQS_ENDPOINT` (só MiniStack), `CHAOS_LATENCY_MS`, `CHAOS_FAILURE_RATE` |

No MiniStack todos recebem `AWS_ACCESS_KEY_ID/SECRET=test`, e o ECS do MiniStack injeta `AWS_ENDPOINT_URL`. Na AWS vale a task role de cada serviço: a Central publica no tópico e só tem `Scan` em `media-nodes`; cada nó só escreve **o próprio item** em `media-nodes` (condição `dynamodb:LeadingKeys` = nome do nó); o consumer escreve `chamadas` e o inbox; a API só lê `chamadas`; o ramal só lê/apaga a própria fila. Cada fila só aceita mensagens do tópico (queue policy com `aws:SourceArn`).

## Subir no MiniStack

O passo a passo completo (Linux e Windows) está em [`../SUBIR.md`](../SUBIR.md). Resumo:

```bash
cd ..                                                  # pasta voip-distribuido/
docker compose up -d --build                           # MiniStack + 4 imagens + este Terraform (serviço "terraform")
LAN_IP=192.168.0.10 docker compose up -d               # softphones de verdade na rede (IP desta máquina)
docker compose run --rm terraform plan                 # qualquer comando do Terraform, sem instalar nada
```

O serviço `terraform` do compose (`scripts/tf.sh`) roda `init` + `apply` e espera o ramal responder. Ele compartilha a rede do MiniStack, então `localhost:4566` lá dentro é o mesmo de fora: o Terraform da sua máquina (`terraform apply` nesta pasta, o fluxo manual antigo com `docker compose up -d` aqui para subir só o MiniStack) usa o mesmo `terraform.tfstate` e dá o mesmo resultado.

Conferir:

```bash
aws --endpoint-url http://localhost:4566 --region us-east-1 ecs list-services --cluster voip-local-cluster   # 7 serviços
aws --endpoint-url http://localhost:4566 --region us-east-1 dynamodb scan --table-name media-nodes          # 2 nós
terraform output media_nodes
```

## Softphones de verdade (`lan_ip`)

Em `awsvpc` (padrão) cada task tem um IP da rede do Docker (`sip-local`). Isso basta para os testes automáticos, mas um MicroSIP em outro PC não alcança esses IPs, e o MiniStack não publica portas UDP.

Com `-var lan_ip=<IP desta máquina>`, a `central-sip` e os dois nós de mídia passam para `network_mode = "host"`: escutam direto nas portas da máquina (5060/udp, 10000-10039/udp, 10100-10139/udp, 10000 e 10100/tcp) e anunciam esse IP no SIP e no SDP. As duas faixas de portas são diferentes justamente para os dois nós caberem no mesmo IP. O resto continua em `awsvpc`.

- **Linux**: funciona direto (testado com o script de SIP + RTP rodando na própria máquina e apontando para o IP da LAN).
- **Windows**: ver `SUBIR.md` (WSL2 com rede espelhada, ou o host networking do Docker Desktop).
- Firewall da máquina: libere 5060/udp e 10000-10139/udp para a rede dos softphones.

No MiniStack, o módulo `ecs-service` tem dois contornos para o modo host (`ministack_compat`, ligado quando `use_ministack = true`): não manda `portMappings` (o MiniStack os repassa ao Docker como `port_bindings`, que o Docker recusa com `network_mode=host`) e manda `network_configuration` (sem ele o MiniStack devolve `networkConfiguration = {}` e o provider AWS 6.x quebra com *nil pointer*). Na AWS (awsvpc) nada disso muda.

Na AWS real: `enable_sip_nlb = true`, IPs dos ramais em `services.central-sip.ingress_cidrs` e `SIP_PUBLIC_HOST` com o endereço do NLB. Os nós de mídia ficam na subnet privada: os softphones precisam alcançar a VPC (VPN), e os IPs deles vão em `media.client_cidrs`.

## Nós de mídia

Configurados em `media` no tfvars:

| Campo | Padrão | O quê |
|---|---|---|
| `nodes` | `media-1` 10000-10039, `media-2` 10100-10139 | um serviço ECS por nó; faixas não podem se sobrepor |
| `heartbeat_seconds` | 5 | intervalo do heartbeat em `media-nodes` |
| `stale_seconds` | 15 | heartbeat mais velho que isso = nó morto para a Central |
| `idle_timeout_seconds` | 90 | sessão sem áudio é liberada pelo próprio nó (Central caiu, `DELETE` perdido) |
| `allocate_timeout_ms` | 3000 | prazo da Central para alocar; passou, `audio_timeout` |
| `enabled` | true | false = sem nós; o áudio vai direto entre os softphones |

Para ver: `aws ... dynamodb scan --table-name media-nodes` (portas livres e último heartbeat) e `GET http://<nó>:<porta de controle>/stats` (sessões, pernas travadas, pacotes).

## Cenários de falha

Os cenários da apresentação (F1–F8) têm um script cada em `../demo/` e o roteiro completo em [`../SUBIR.md`](../SUBIR.md). Os "botões" ficam na variável `demo` (`demo.tf`): `terraform apply -var 'demo={ramal_failure_rate=1}'` liga, `terraform apply` desliga. Campos: `ramal_failure_rate` (F1), `ramal_latency_ms` (F7), `consumer_replicas` (F2/F8), `consumer_visibility_seconds` (F2/F4), `consumer_delay_seconds` (F2). Com `demo = {}` (padrão) nenhum serviço muda.

| Cenário | Como provocar | Resultado |
|---|---|---|
| Nó congela com heartbeat ainda fresco | `docker pause` no container do `media-1` | a Central estoura 2 s nele e aloca no `media-2` |
| Nó morto (heartbeat velho) | `docker pause` por mais de 15 s | a Central nem tenta; vai direto no outro |
| Nenhum nó | os dois pausados | `failed` / `audio_failure`, ramais e sessão no ramal liberados |
| Pedido atrasado | nó volta depois do PUT expirar | o nó recusa (`410`, prazo em `X-Request-Deadline`): nenhuma sessão órfã |
| Ramal bloqueado | `PUT /extensions/1002` com `{"status":"blocked"}` | `failed`, ramais liberados |
| F1 dependência fora | `-var 'demo={ramal_failure_rate=1}'` | `failed` (`media_failure`) |
| F7 resposta tardia | `-var 'demo={ramal_latency_ms=5000}'` (passa dos 3 s do `MEDIA_TIMEOUT_MS`) | `failed` (`media_timeout`), abertura atrasada recusada |
| Ramal fora no fim da chamada | broker/ramal fora (F6) | a liberação vira pendência (`pending_releases`) e é refeita quando ele volta |

Volte com `docker unpause` e `terraform apply` sem `demo`.

## Limitações do MiniStack

- **VPC, subnets e security groups são só metadados.** A subnet privada só isola de verdade na AWS.
- **Diff permanente** nas regras de SG que referenciam outro SG (o MiniStack devolve `000000000000/sg-…`): todo `plan` mostra essas regras como `to change`. É inofensivo.
- **Logs `awslogs` e health checks de container são ignorados.** Use `docker logs`.
- **Postgres:** da sua máquina, o RDS fica publicado na porta `15432`: `psql -h localhost -p 15432 -U voip_admin -d central` (senha no segredo `voip-local/db/master`).

## Indo para a AWS real

1. `use_ministack = false` e outro `environment` (ex.: `prod`).
2. Publique as imagens no ECR (`terraform output ecr_repositories`) e remova `image` dos serviços e de `media`.
3. SIP pela internet: NLB (acima). Áudio: VPN até a VPC.
4. As APIs HTTP ficam internas. Para acessar de fora, falta um ALB público.
5. NAT Gateway e o RDS cobram por hora; as tabelas DynamoDB são sob demanda.

## Adicionar ou mudar um serviço

Tudo vem do mapa `services` no `terraform.tfvars`: imagem, portas, quem pode chamar (`ingress_from_services` / `ingress_cidrs`), fila (`sqs_role` / `sqs_env`), DynamoDB (`dynamodb_role` / `dynamodb_env`), URLs de outros serviços (`service_url_env`), banco (`database` / `database_env`) e segredos gerados. Security groups, IAM, Cloud Map, ALB interno e variáveis de ambiente são gerados a partir dele. Os nós de mídia vêm de `media.nodes`.
