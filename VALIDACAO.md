# Validação local no MiniStack

Data: 2026-11-23. Ambiente: **Linux** (Ubuntu) com Docker Engine 29.9, Terraform 1.15.9, aws-cli 2.38, MiniStack 1.5.43. Não há `dotnet`, Java nem Maven instalados: o build e os testes da Central rodaram num container `mcr.microsoft.com/dotnet/sdk:10.0`, e o ramal foi compilado dentro do próprio Dockerfile.

Origem dos repositórios: `CentralVoip-main.zip` (commit `fb27f52`) e `auditoria-voip-main.zip` (commit `a0da646`), extraídos em `CentralVoip/` e `auditoria-voip/`.

## Resumo

| Passo | Resultado |
|---|---|
| 1. Pré-requisitos | OK (sem `dotnet` local, contornado com container do SDK) |
| 2. Central com o patch | OK: `git apply` limpo, `dotnet build` sem warnings, **12/12 testes** |
| 3. Imagens | OK: `central:latest`, `auditoria:latest`, `ramal:latest` |
| 4. Ramal isolado | OK: todos os casos do roteiro. Achei e corrigi um bug no `PUT` (ver correção 4) |
| 5. MiniStack + Terraform | OK **depois de 3 correções** (`fmt`, `outputs.tf`, atributo deprecated) |
| 6. Conferências | OK **depois de 1 correção** (ALB apontava para o container errado) |
| 7. Chamada ponta a ponta | OK: Central → Ramal → SQS → Auditoria |
| 8. Cenários de falha | OK: ramal bloqueado, F1, F7 |
| 9. MicroSIP | **Pendente** (manual, com o usuário) |

## Correções feitas

Todas em `infra-terraform/` e `ramal-service/`. Na Central só o `central-patch` foi aplicado. A Auditoria não foi alterada.

### 1. `infra-terraform/iam.tf` e `modules/ecs-service/main.tf`: formatação
`terraform fmt -check` falhava (alinhamento de `sid`/`actions` e `in(` no `for`). Rodei `terraform fmt -recursive`. Nenhuma mudança de comportamento.

### 2. `infra-terraform/outputs.tf`: `events_queue_url_for_containers` quebrava o plan
`terraform plan` falhava com `Unsupported attribute`: o output lia `local.sqs_values.url`, mas `sqs_values` é um **mapa por serviço** (`sqs_values["auditoria-consumer"].url`). Agora o output devolve um mapa com a URL de cada serviço que pede `url` em `sqs_env` (hoje só o `auditoria-consumer` → `http://ministack:4566/000000000000/call-completed`).

### 3. `infra-terraform/main.tf`: `aws_secretsmanager_secret_version.*.arn` deprecated
O provider AWS 6.x avisa que `arn` do `secret_version` está deprecated. Troquei por `secret_arn` (mesmo valor, o ARN do segredo) nas 4 referências: `db_secret_arns`, `app_secret_arn`, `MASTER_USER` e `MASTER_PASSWORD`. O `validate` agora passa sem avisos.

### 4. `ramal-service`: `PUT /extensions/{n}` apagava campos omitidos
Arquivos: `ExtensionController.java`, `ExtensionRepository.java`, `README.md`.

O `PUT` substituía o cadastro inteiro: `{"status":"blocked"}` zerava o `department` para `null` e voltava `maxConcurrentCalls` para 1. Como o roteiro (e o README da infra) bloqueia e desbloqueia ramais mandando só o `status`, o cenário de falha estragava o cadastro. Agora **campo omitido mantém o valor atual**. Num ramal novo continuam valendo os padrões (owner `Ramal N`, `active`, limite 1), via `COALESCE` no `INSERT … ON CONFLICT`. As validações de `status` e `maxConcurrentCalls` só rodam quando o campo vem preenchido. Testado: limite 3 → bloqueia → desbloqueia mantém `department` e limite 3; `status: "xx"` e `maxConcurrentCalls: 0` → 400.

### 5. `infra-terraform/modules/ecs-service/main.tf`: ALB emulado apontava para o container errado
**Sintoma:** `curl localhost:4566/_alb/voip-local-ramal/health` → 502 `Target 172.24.0.4:8080 connect error`. O `172.24.0.4` era o IP do container da **Auditoria**, e o MiniStack mostrava esse mesmo IP para as tasks do ramal e da auditoria.

**Causa** (código do MiniStack, `services/ecs.py`, `_record_task_ip`): o MiniStack sobe os containers da task **na ordem da lista** e usa o IP do **primeiro** container como IP da task. Esse é o IP que vai para o target group. O `db-init` vinha primeiro: a task ficava com o IP dele, que era liberado quando o `db-init` terminava e reaproveitado pelo container de outra task.

**Correção:** o container do app passou para antes do `db-init` em `container_definitions`. Na AWS real a ordem não importa, porque quem controla é o `dependsOn: SUCCESS`, que continua igual.

**Atenção ao aplicar em um ambiente que já existe:** o provider AWS compara `container_definitions` sem considerar a ordem e não vê diferença. Num `apply` novo funciona direto. Se o ambiente já existia antes da correção, force a recriação:
```bash
terraform apply -replace='module.service["ramal"].aws_ecs_task_definition.this'   # idem para os outros serviços
```

## O que foi conferido

### Ramal isolado (`ramal-service/docker compose`)
`/health` 200 · `/extensions/1001` 200 · 80 ramais · `POST t1` 201, repetido 200 · `t2` 409 `extension_busy` · `DELETE t1` 204 · `DELETE t3` 204 · `POST t3` 409 `session_released` · `PUT 2003 blocked` + `POST` → 403 `extension_blocked`.

### MiniStack
- `ecs list-services` → 5 serviços (`central`, `central-sip`, `ramal`, `auditoria`, `auditoria-consumer`)
- 5 containers `db-init` com `Exited (0)` e log `db-init: database … pronta para …`
- Flyway do ramal aplicou V1 e V2; a Auditoria subiu em `production` com `db:prepare`
- `/_alb/voip-local-ramal/health` → 200 (depois da correção 5)
- `terraform output service_urls` → `RAMAL_SERVICE_URL = http://ministack:4566/_alb/voip-local-ramal` para `central` e `central-sip`

### Ponta a ponta
`POST /extensions` 1001 e 2001 → `POST /calls` 202 → `ringing`, e no ramal a sessão está `open` → `answer`, `hangup` → `completed/answered` → sessão `released` no ramal → Auditoria `GET /api/v1/calls/{id}` com `duration_seconds: 4`. Consumer logou `result=processed`. `call-completed` e a DLQ terminaram vazias.

### Falhas
| Cenário | Resultado |
|---|---|
| Ramal 2001 bloqueado | `failed` / `media_failure`; a chamada seguinte 1001→2001 (depois de desbloquear) chega a `ringing`, então a Central liberou os ramais |
| F1 `CHAOS_FAILURE_RATE=1` | `failed` / `media_failure`, nenhuma sessão `open` |
| F7 `CHAOS_LATENCY_MS=5000` | `failed` / `media_timeout`. A compensação chegou antes da abertura: a sessão ficou `released` sem caller/callee e a abertura atrasada foi recusada, sem nenhuma sessão `open` |
| Volta para `"0"` | nova chamada `completed/answered` e registrada na Auditoria |

Chamadas `failed` não geram evento (o contrato v1 só tem `answered`, `missed` e `rejected`), então a Auditoria ficou com 3 chamadas: 2 `answered` e 1 `missed`.

## Comportamentos do MiniStack que ficam (sem correção)

- **Diff permanente nas regras de security group que referenciam outro SG.** O MiniStack devolve `referenced_security_group_id` como `000000000000/sg-…`, a Terraform manda `sg-…`, e todo `plan` mostra essas regras como `to change` (7 antes do áudio, 9 com as 2 regras de `/health` do relay). É inofensivo. Não coloquei `ignore_changes` porque isso esconderia mudanças reais na AWS.
- **Rollout com duas tasks.** Depois de um `terraform apply` que troca a task definition, a task antiga e a nova ficam alguns segundos juntas no target group. Um teste feito logo depois do apply pode cair na task antiga: no meu primeiro F7, a chamada pegou o ramal ainda com F1. Espere sobrar só um container `ministack-ecs-…-ramal` antes de testar.
- As tasks `awsvpc` não publicam porta no host. A Central e a Auditoria só são acessíveis de dentro da rede `sip-local`, por exemplo com `docker run --rm --network sip-local curlimages/curl …`.

## Áudio sob demanda (pedido depois da primeira validação)

> **Substituído** pelo desenho final (seção seguinte): a task por chamada deu lugar aos nós de mídia persistentes. O registro abaixo fica como histórico.

Pedido: *"a task de áudio sobe por demanda, só quando os clientes querem conversar"*. Antes não existia task de áudio: o RTP ia direto entre os MicroSIP. Decisões combinadas com o usuário: a task sobe **no INVITE** (a subida fica escondida no toque), o relay é em **C#**, e a mudança na Central vai como **patch aplicado** (`central-patch/audio-on-demand.patch`, depois do patch do ramal).

### O que foi feito

| Onde | O quê |
|---|---|
| `audio-relay/` (novo) | Relay RTP/RTCP de uma chamada (.NET 10, só runtime). Trava no endereço do primeiro pacote de cada perna, descarta terceiros, termina sozinho após `IDLE_TIMEOUT_SECONDS` sem áudio, sai limpo no SIGTERM. `/health` e `/stats` em TCP. 5 testes. Script `scripts/teste_sip_audio.py` (SIP + RTP sem MicroSIP) |
| `CentralVoip/` (patch aplicado) | Passo novo na saga do `CallWorker`: RunTask → grava ARN → espera IP → `ringing`. Compensação com `StopTask` em `FailAsync`/`CompleteAsync`, a partir do ARN no banco (qualquer réplica). `SipProxy` reescreve o SDP (chamador → perna A, destino → perna B, inclusive re-INVITE). Só chamadas SIP pedem áudio; a API HTTP aceita `"audio": true`. 16 testes (4 novos) |
| `infra-terraform/` | `audio.tf` (task definition sem service, SG UDP 40000-43999, log group), variável `audio_relay`, ECR, IAM da Central (`RunTask` restrito à task definition e ao cluster, `StopTask`/`DescribeTasks` nas tasks do cluster, `PassRole` da execution role), `SIP_SETUP_TIMEOUT_MS = 15000` na `central-sip` |

O patch foi conferido aplicando do zero: zip original → `ramal-integration.patch` → `audio-on-demand.patch` gera exatamente o código validado.

### O que foi conferido no MiniStack

| Teste | Resultado |
|---|---|
| Sem chamada | 0 tasks de áudio |
| Chamada via API com `"audio": true` | 1 task sobe; `GET /calls/{id}` mostra ARN, IP e portas; no BYE a task fica `STOPPED` com o motivo "chamada … encerrada (answered)" |
| Chamada via API sem `audio` | nenhuma task (carga não sobe tasks) |
| SIP + RTP (`teste_sip_audio.py`), `awsvpc` | INVITE chega ao destino em 0,4 s com SDP apontando para a task; 50/50 pacotes RTP em cada sentido, todos pelo relay; BYE derruba a task |
| SIP + RTP, modo `host` (`public_host` = IP da máquina) | SDP com o IP da máquina e portas do slot; 50/50 pacotes; BYE derruba a task |
| Task de áudio não sobe (imagem inexistente) | `failed` / `audio_failure` em ~5 s; sessão no ramal `released`; nenhuma task sobrando; a chamada seguinte funciona |
| Auditoria | recebe as chamadas SIP normalmente; fila e DLQ vazias |
| Relay isolado | sai com código 0 por inatividade (3 s no teste) e em 0,17 s no SIGTERM |

O ambiente terminou em `awsvpc`, que é o padrão do tfvars.

### Limitações que ficam

- **Modo host:** a Central não espera a task subir (o endereço é fixo). Se a task falhar depois do RunTask, a chamada segue sem áudio. Em `awsvpc` isso é detectado (`audio_failure`).
- **Task órfã:** se o RunTask for cortado pelo timeout no meio e a task nascer mesmo assim, a Central não tem o ARN. A task termina sozinha em `idle_timeout_seconds`.
- **Chamada pela API com `audio: true` atendida e sem RTP:** a task some sozinha após 90 s, mesmo com a chamada ainda `in_call`. Com softphone isso não acontece, porque o RTP/RTCP não para.
- **AWS real:** tasks em subnet privada, então os ramais precisam de VPN até a VPC. IP público por task não foi implementado. Na Fargate a subida da task leva de 20 a 60 s (é aí que subir no INVITE ajuda), e `start_timeout_ms` e `SIP_SETUP_TIMEOUT_MS` precisam subir junto.
- O teste em modo host mostrou que um container vê o relay pelo gateway da bridge do Docker (`172.24.0.1`), não pelo IP da LAN. Para um MicroSIP em outro PC a origem é o IP da máquina.

## Desenho final: nós de mídia + DynamoDB (2026-11-24)

Pedido: *"ajusta o terraform e a aplicação para funcionar dessa maneira [image.png], mantendo os nossos códigos"*. Decisões com o usuário: **manter o ramal (Java) e o RDS** (internos, fora do desenho) e **Auditoria só em DynamoDB**. Depois: *"faça os scripts que [os cenários de falha F1–F8] precisam"* e *"no documento coloque como fazer cada teste"*.

### Desenho → implementação

| Desenho | O que foi feito |
|---|---|
| media-1 / media-2 (relay RTP, UDP 10000-10039 / 10100-10139) | `audio-relay/` virou nó **persistente**: várias sessões por nó (slots de 4 portas), API de controle `PUT/DELETE /sessions/{callId}` em TCP na 1ª porta da faixa, sessão sem áudio liberada após 90 s. Um serviço ECS por nó (`infra-terraform/media.tf`) |
| heartbeat 5 s em DynamoDB `media-nodes` | cada nó grava portas livres, endereço e URL de controle a cada 5 s e logo após cada alocação/liberação; apaga o item ao encerrar; TTL em `expires_at` |
| Central: "Scan: nó com mais portas livres" | `MediaNodeAudioRelay` no lugar do `EcsAudioRelay` (RunTask): Scan, descarta heartbeat > 15 s ou sem 4 portas, ordena por portas livres, tenta o próximo se o nó estiver cheio/fora. PUT leva prazo (`X-Request-Deadline`); o nó recusa pedido atrasado (410), sem sessão órfã |
| SQS `chamadas-encerradas` | fila renomeada (+ `-dlq`) |
| Auditoria consumer (upsert) → DynamoDB `chamadas` | Rails sem ActiveRecord: upsert condicional em 2 passos (mantém idempotência e detecção de conflito), API lê do DynamoDB, `/health` faz `DescribeTable`. Database `auditoria` saiu do RDS |
| Ramal 1001 (MicroSIP) / Ramal 1002 (Linphone) | `-var lan_ip=<IP>` põe `central-sip` e os nós em modo host anunciando o IP da máquina |
| "SIPSorcery", "consumer .NET" | mantidos os nossos códigos (proxy SIP próprio em C#, consumer em Rails), como pedido |

Patches conferidos do zero: `CentralVoip-main.zip` + `ramal-integration` + `audio-on-demand` + **`media-nodes.patch`** == `CentralVoip/`; `auditoria-voip-main.zip` + **`auditoria-patch/dynamodb.patch`** == `auditoria-voip/`.

### Testes

| O quê | Resultado |
|---|---|
| Central (`dotnet test`) | 23/23 (7 novos: escolha do nó, fallback, nenhum nó vivo, chamada que acaba no meio, prazo do PUT), 0 warnings |
| Nó de mídia | 13/13 (8 novos), 9 execuções seguidas sem falha. Uma execução anterior travou o testhost uma vez e não se repetiu |
| Auditoria (rspec contra MiniStack) | 24/24, incluindo a corrida de 4 threads (3 processed / 1 duplicate) |
| Terraform do zero | `docker compose down -v` + tfstate apagado + `apply`: 116 recursos em ~1,5 min, sem erros |
| SIP + RTP (`teste_sip_audio.py`), awsvpc | 2 chamadas simultâneas: a 1ª no `media-1`, a 2ª no `media-2` (mais portas livres); 50/50 pacotes pelos nós; BYE libera as sessões; heartbeat volta a 40/40 |
| Idem com `lan_ip=192.168.1.82` (modo host), rodando na própria máquina | mesmo resultado; ida e volta entre os modos sem passo manual |
| Auditoria ponta a ponta | chamadas SIP chegam em `chamadas` (1 messageId cada), filas vazias, API lista do DynamoDB |
| Cenários F1–F8 (`demo/todos.sh`, ambiente recriado do zero) | **11/11 roteiros, 39 verificações** (F1 ramal e mídia, F2, F3, F4, F5 chamadas e nó, F6, F7 ramal e mídia, F8). No 1º ensaio o F2 falhou por erro do script (`grep -q` + `pipefail` dava SIGPIPE), não do sistema; corrigido e o 2º ensaio passou inteiro |

### Correções e mudanças feitas no caminho

1. **`modules/ecs-service`: serviço ECS em modo host não subia no MiniStack.** Dois problemas: (a) com `portMappings`, o MiniStack passa `port_bindings` ao Docker, que recusa com `network_mode=host` (`"host" network_mode is incompatible with port_bindings`); (b) sem `network_configuration`, o MiniStack devolve `networkConfiguration = {}` e o provider AWS 6.x quebra (*nil pointer* em `flattenNetworkConfiguration`). Contorno `ministack_compat` (só com `use_ministack`): no modo host, sem `portMappings` e com `network_configuration`. Isso também era o que impedia a `central-sip` em modo host (pendência da validação anterior).
2. **Central: liberação de sessão que falhava era perdida.** Se o ramal (ou o nó) estivesse fora no fim da chamada, a sessão ficava aberta no ramal para sempre e os ramais ficavam "ocupados" lá. Agora vira `pending_releases` e o sweep tenta de novo com backoff (visto no F6: "concluída na tentativa 6").
3. **Central: prazos longos.** SQS sem timeout (~100 s) e `DELETE` no ramal com 30 s: com o broker fora, cada desligamento levava 30 s e o backoff quase não aparecia. Agora SQS 10 s, DynamoDB 5 s, `DELETE` 5 s.
4. **Nó de mídia: sessão órfã.** Um PUT que estourava o prazo na Central (nó congelado) era atendido quando o nó voltava e ficava 90 s ocupando portas. Agora o PUT leva `X-Request-Deadline` e o nó recusa (410) e loga.
5. **`UdpBridgeTests`: corrida no próprio teste** (as duas pernas têm loops próprios; o `hello-b` podia ser processado antes do `hello-a`). O teste agora espera a perna A travar.
6. **Auditoria: `DEMO_DELAY_SECONDS`** (padrão 0): segura a confirmação depois do efeito, só para dar tempo do `docker kill` no F2. Logs do consumer passaram a trazer o `call_id`.
7. **Terraform: `lan_ip`** (softphones de verdade) e **`demo`** (botões de falha). Com os padrões, nenhum serviço muda.

### Comportamentos do MiniStack descobertos agora

- **Parar o container `ministack` derruba o ambiente emulado.** No `docker start`, filas e tabelas criadas no dia não voltaram, os nós de mídia não voltaram e o Postgres do RDS foi recriado vazio. Por isso o F6 tira o MiniStack **da rede** (`docker network disconnect` / `connect --ip`), que deixa tudo rodando e o mesmo IP volta. Se ele for parado, recrie do zero (`SUBIR.md`).
- **Long polling órfão.** Ao trocar as réplicas do consumer, o long polling (20 s) da réplica antiga continua registrado no MiniStack e pode "pegar" uma mensagem nova, que fica presa pela visibilidade antiga (120 s). Nada se perde (conferido: processada 120 s depois), mas atrasa. Os scripts esperam 21 s depois de trocar o consumer.
- **Rollout preso** depois de várias falhas de subida de uma revisão: `aws ecs update-service --force-new-deployment` resolve.

## Pendente com o usuário

1. **Softphones de verdade (MicroSIP/Linphone).** O modo `lan_ip` foi validado com SIP + RTP gerados por script na própria máquina, apontando para o IP da LAN; falta registrar um MicroSIP/Linphone de verdade. Passo a passo em `SUBIR.md`.
2. **Windows.** Os passos do `SUBIR.md` para Windows (Docker Desktop e WSL com rede espelhada) seguem a documentação, mas não foram executados num Windows.
3. **Commit.** Nada foi commitado.

## Estado atual

O ambiente está **no ar**, recriado do zero hoje: MiniStack, Postgres do "RDS" e as 7 tasks (`central`, `central-sip`, `media-1`, `media-2`, `ramal`, `auditoria`, `auditoria-consumer`) em `awsvpc`, com os botões de falha desligados (`demo = {}`). Também fica rodando o container de apoio `voip-demo-tools` (usado pelos scripts de `demo/`). O estado antigo do Terraform ficou em `../backup-tfstate/` (pode apagar). Para derrubar:
```bash
cd infra-terraform
terraform destroy -auto-approve
docker compose down -v
docker rm -f voip-demo-tools
```
