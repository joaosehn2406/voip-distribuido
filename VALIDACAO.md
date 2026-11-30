# Validação local no MiniStack

> **Última rodada: 2026-11-25** — correções da análise de preparação da defesa (fanout SNS com o Ramal consumindo, R1 atômico, liberação durável, `docker compose up` único, SIP). Ver a seção "Correções da análise de preparação da defesa".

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

## Correções da análise de preparação da defesa (2026-11-25)

Entrada: `../Analise_Completa_VoIP_e_Preparacao_Defesa.md` (seções 10, 11 e 14). Pedido: *"analisa o documento … e vai arrumando o código e o que for necessário"*. Tudo foi refeito e testado com o ambiente recriado do zero pelo comando único (`docker compose up -d --build`).

### O que mudou no desenho

```
                                     ┌─► SQS chamadas-encerradas       ─► Auditoria (Ruby): chamadas + inbox, numa TransactWriteItems
Central ─outbox─► SNS chamadas-encerradas
  (publica 1 vez)                    └─► SQS ramal-chamadas-encerradas ─► Ramal (Java): libera a sessão + estatísticas, inbox no Postgres
```

- **Três serviços coordenados por eventos** (Central produz; Auditoria e Ramal consomem) e **um evento consumido por dois serviços** (fanout SNS → uma fila por interessado, cada uma com DLQ e raw delivery). Réplicas do mesmo consumidor continuam dividindo uma fila (R4), e não contam como "interessados".
- **R1 nos dois consumidores:** o efeito e o registro do `messageId` estão na mesma transação local (DynamoDB `TransactWriteItems` na Auditoria; transação do Postgres no Ramal).
- **Sistema inteiro com um `docker compose up`** na pasta `voip-distribuido/`: builda as 4 imagens, sobe o MiniStack e roda o Terraform num container que compartilha a rede do MiniStack (o mesmo `terraform.tfstate` do Terraform da máquina, que virou opcional).

### Problema por problema (seção 10 da análise)

| ID | Situação | O que foi feito | Como mostrar |
|---|---|---|---|
| P01 | **corrigido** | tópico SNS `chamadas-encerradas` com duas filas assinantes (Auditoria e Ramal); a outbox da Central publica no tópico (`SNS_TOPIC_ARN`) | `./demo/f3.sh` (5 publicações no tópico: cada consumidor 1 processed + 4 duplicate), `./demo/estado.sh` |
| P02 | **corrigido** | o Ramal (Java) consome `call.completed`: libera a sessão da chamada se ainda estiver aberta e soma estatísticas por ramal (`GET /stats/extensions`) | logs `Evento processado` do ramal; `./demo/f6.sh` confere os dois consumidores |
| P03 | **corrigido** | Auditoria: `Put` no inbox `auditoria-mensagens` + `Update` na chamada numa única `TransactWriteItems` | spec "is atomic (R1)": falha na escrita não deixa nem o item nem o `messageId` |
| P04 | **corrigido** | inbox global por `messageId` (tabela própria). Mesmo `messageId` em outra chamada = `Conflict` → DLQ. Duplicata não reescreve nada (nem `updated_at`) | specs "message ID reused for another call" e "does not touch the stored item" |
| P05 | **corrigido** | `pending_releases` gravado na **mesma transação** do encerramento/falha; 1ª tentativa logo após o commit, sweep de qualquer réplica em 15 s se o processo cair. Além disso o Ramal libera a sessão ao consumir o evento (caminho garantido pela outbox) | `./demo/t01.sh` (ramal congelado + `docker kill` na central logo depois do encerramento) |
| P06 | parcial | BYE/200/CANCEL com o banco fora não são mais só logados: o comando é repetido com backoff por até 10 min. Se a `central-sip` morrer **e** o banco estiver fora ao mesmo tempo, o comando se perde (fica `in_call`) | código em `SipProxy.PersistInBackground` |
| P07 | **corrigido** | BYE, re-INVITE, UPDATE e ACK só dos dois lados do diálogo (terceiro recebe 403); CANCEL só do chamador | teste `Bye_from_a_third_party_is_refused_and_does_not_end_the_call` |
| P08 | parcial | INVITE só é aceito do endereço IP em que o chamador se registrou. REGISTER continua sem senha (a correção completa é Digest/TLS, que exigiria configurar senha nos softphones) | teste `Invite_from_an_address_other_than_the_callers_registration_is_forbidden` |
| P09 | **corrigido** | transação SIP guarda a última resposta; retransmissão recebe a mesma resposta sem repetir o efeito (RFC 3261, 17.2) | teste `Retransmitted_request_gets_the_same_response_again…` |
| P10 | **corrigido** | `HangupAsync` decide answered/missed com a linha travada (`FOR UPDATE`) | código (`CompleteAsync` com `outcome: null`) |
| P11 | **corrigido** | PUT sem resposta válida = alocação ambígua: a Central manda DELETE em segundo plano para aquele nó | teste `Ambiguous_allocation_is_cancelled_on_the_node_that_did_not_answer` |
| P12 | **corrigido** | o nó guarda uma marca por 10 min de cada chamada liberada (mesmo sem sessão): PUT depois do DELETE → `410 session_released` | teste `Delete_before_put_leaves_a_mark…` |
| P13 | documentado | Scan + paginação em memória continuam (volume de uma central de ramais). Escala: GSI por data e cursor | — |
| P14 | **corrigido** | `auditoria-consumer` com **2 réplicas por padrão**; F2 e F8 mudam para 2/3 e voltam a 2 | `./demo/estado.sh`, `./demo/f8.sh` |
| P15 | **corrigido** | `docker-compose.yml` na raiz: MiniStack + build das 4 imagens + Terraform; reaplicar é idempotente | `docker compose up -d --build` do zero: 126 recursos, "== pronto" |
| P16 | delimitado | causa encontrada no código do MiniStack 1.5.43: ele só grava o estado num desligamento limpo (`PERSIST_STATE`) e, ao subir, remove os containers que tinha criado (tasks e Postgres do RDS). Parar o processo do emulador não é recuperável **no emulador**; o F6 continua tirando o broker da rede (os processos e os dados ficam). Recriar do zero virou um comando | `./demo/f6.sh`; SUBIR.md, Problemas comuns |
| P17 | **corrigido** | Ramal: mesmo `callId` com outros participantes → `409 session_conflict` | `POST /sessions` repetido com outro par |
| P18 | decisão | regra única documentada: a Central admite **1 chamada por ramal** (a linha SIP fica ocupada → 486); `maxConcurrentCalls` do Ramal é o teto administrativo, e os dois precisam permitir | `ramal-service/README.md` |
| P19 | **corrigido** | `callId` até 1024 bytes no contrato (`maxLength`), na Auditoria e no Ramal — o mesmo limite da consulta por id | spec "rejects a callId longer than…", `CallCompletedEventTest` |
| P20 | **corrigido** | `ended_at` vem do relógio do banco (`clock_timestamp()` depois do lock), o mesmo de `started_at`/`answered_at` | código (`CompleteAsync`) |
| P21 | **corrigido** | testes JUnit no Ramal (rodam no `docker build`), `Gemfile.lock`, pipeline `.github/workflows/ci.yml` (testes dos 4 serviços + `terraform validate`; checado com actionlint) | `.github/workflows/ci.yml` |
| P22 | parcial | IAM dos nós de mídia: cada nó só escreve o próprio item (`dynamodb:LeadingKeys`). Saúde por processo continua como antes (API e consumer separados) | `infra-terraform/media.tf` |

Outros da seção 11: **T16** (Ramal: `owner`/`department` acima da coluna → 400, não 500), **T22** (heartbeat "do futuro" é descartado), **ID da chamada** com o UUID inteiro (antes 32 bits por dia).

### Testes desta rodada

| O quê | Resultado |
|---|---|
| Central (`dotnet test`, container do SDK) | **28/28** (5 novos), build sem warnings |
| Nó de mídia | **14/14** (1 novo) |
| Auditoria (`rspec` contra um MiniStack descartável numa rede separada) | **28/28** (5 novos, 1 trocado: "falha entre os passos" virou "falha na transação não deixa nada") |
| Ramal (`mvn test`, também no `docker build`) | **4/4** (novos: contrato do evento do lado do Ramal) |
| Pipeline `.github/workflows/ci.yml` | `actionlint` sem avisos. Não executado no GitHub (o repositório ainda não foi publicado) |
| Patches | `CentralVoip-main.zip` + 4 patches == `CentralVoip/`; `auditoria-voip-main.zip` + 2 patches == `auditoria-voip/` |
| Do zero com **um comando** | ambiente antigo estava morto (MiniStack com `Exited (137)`): containers removidos, tfstate guardado em `../backup-tfstate/2026-11-25-antes-correcoes/`. `docker compose up -d --build` → 126 recursos, 7 serviços, "== pronto". Rodar de novo: 0 adicionados (os 9 "changed" são o diff de security group do MiniStack, abaixo) |
| SIP + RTP (`teste_sip_audio.py`) | tudo certo com as novas regras de origem SIP: 2 chamadas simultâneas, uma em cada nó, 50/50 e 20/20 pacotes |
| Fanout | as duas chamadas do teste SIP: o mesmo `messageId` processado pela Auditoria (item + inbox) e pelo Ramal (sessão + estatísticas) |
| `./demo/todos.sh` | **11/11 roteiros, 43 verificações** (F1 ramal e mídia, F2, F3 pelo tópico, F4, F5 chamadas e nó, F6, F7 ramal e mídia, F8 com as 3 réplicas trabalhando: 8/10/12) |
| `./demo/t01.sh` (novo) | ok: pendência gravada no commit, central morta, ramal de volta → sessão liberada em 1 s pelo sweep da `central-sip` (tentativa 2), evento consumido pelo ramal, chamada seguinte completa |

### Comportamentos novos descobertos

- **`localhost` no Alpine resolve primeiro para IPv6**, onde o MiniStack não escuta: o script do container do Terraform usa `127.0.0.1` para esperar o ramal (o provider AWS, em Go, tenta os dois e funcionava).
- **`estado.sh` quebrava no Python 3.12** (`\"` dentro de f-string, inclusive na linha antiga das sessões do ramal): trocado por formatação `%`.
- **O MiniStack não confere a policy da fila no fanout** (com `AUTH` desligado toda entrega do SNS passa). A queue policy com `aws:SourceArn` foi declarada mesmo assim: na AWS real, sem ela o SNS não entrega.

## Multi-AZ, Ramal sob demanda, security groups mínimos e conversa sem limite (2026-11-25)

Pedidos: *"o serviço de Ramal sobe com base na necessidade: entraram 2 pessoas querendo se falar sobe uma, entrou uma terceira sobe outra"*, *"pode colocar tudo que for possível no MiniStack como multi-AZ"*, *"as conversas funcionam infinitamente até serem encerradas por um dos lados"* e *"security groups com permissão mínima"*.

| O quê | Como ficou | Conferido |
|---|---|---|
| **Ramal sob demanda** | o MiniStack 1.5.43 não tem Application Auto Scaling (não existe o serviço no código dele), então a Central escala: o worker `RamalScaler` conta as chamadas em andamento a cada 2 s e chama `ecs:UpdateService` no serviço do Ramal. Uma réplica por conversa, de 1 a 3 (`ramal_scaling` no tfvars), sobe na hora e desce 60 s depois de a demanda cair. Uma réplica da Central decide por vez (`pg_try_advisory_lock`). Mínimo 1: o Ramal autoriza antes de tocar e uma JVM fria não cabe no prazo de 3 s. IAM da Central: só `DescribeServices`/`UpdateService` nesse serviço | `./demo/escala-ramal.sh`: 3 conversas → 1, 2, 3 réplicas; 66 s depois de desligar, volta a 1; chamada seguinte completa. Teste `RamalScalerTests` (6 casos) |
| Escala sem perder chamada | o MiniStack põe a task no target group do ALB quando o container sobe (`lastStatus = RUNNING`, sem health check), antes de a JVM escutar. A Central repete o `POST /sessions` em 502/504 ou conexão recusada (até 5 vezes, idempotente pelo `callId`); recusa de negócio e o 503 do F1 não são repetidos | F1 continua `media_failure`; F5 com o Ramal escalando para 3 passou |
| **Multi-AZ** | NAT Gateway por zona e tabela de rotas privada por zona (`nat_gateway_per_az`); RDS `multi_az = true` (`db_multi_az`); `media-1` na subnet privada da zona A e `media-2` na da zona B; `central` e `auditoria` com 2 réplicas (o consumer já tinha 2) | `aws ec2 describe-nat-gateways` (um por subnet pública), `rds describe-db-instances` → `MultiAZ: True`, subnets dos serviços ECS |
| **Security groups mínimos** | entrada já era só de quem chama. A saída "tudo para 0.0.0.0/0" virou: 443 para as APIs da AWS (pelo NAT); 5432 só para o security group do banco; a porta do serviço chamado só para o security group dele (central → ramal 8080, central → controle dos nós); UDP só para a rede dos ramais (entrada SIP e nós de mídia); 4566 para o MiniStack só com `use_ministack`. O banco não tem regra de saída | `terraform plan`: 23 regras novas, 6 removidas. SG do Ramal: entrada 8080 só da central e da central-sip; saída 5432 (RDS), 443 e 4566 |
| **Conversa sem limite de tempo** | o proxy SIP apagava da memória qualquer diálogo com mais de 12 h, mesmo atendido (depois disso o BYE não seria mais encaminhado). Agora a limpeza só pega diálogo nunca atendido com mais de 1 h. O nó de mídia só recolhe sessão sem nenhum pacote (RTP ou RTCP) por 90 s, o que não acontece numa conversa, nem em espera | testes da Central 34/34 |

No MiniStack os security groups, os NATs e o Multi-AZ do RDS existem como configuração (ele não simula roteamento nem failover); na AWS real (`use_ministack = false`) o mesmo Terraform cria tudo de verdade.

### Testes desta rodada

| O quê | Resultado |
|---|---|
| Central | **34/34** (6 novos: réplicas do Ramal pela demanda) |
| Do zero com um comando | `docker compose run --rm terraform destroy` (126 destruídos) + `docker compose up -d --build`: 130 recursos; com os security groups mínimos, **147** |
| SIP + RTP | tudo certo, um nó em cada zona |
| `./demo/todos.sh` (13 roteiros: F1–F8, `t01.sh`, `escala-ramal.sh`) | 12 de 13 na primeira passada. O F2 falhou por erro do script, não do sistema: a mensagem foi reentregue em 30 s e reconhecida como `duplicate` (está no log), mas o `logs_since` devolvia falha com `pipefail` quando a última réplica listada não tinha linhas novas. Corrigido em `demo/lib.sh`; o F2 repetido passou (reentrega em 49 s, um efeito só). F8 dividiu 9/10/11; no F5 as 10 chamadas ficaram 5 em cada nó |

## Pendente com o usuário

1. **Softphones de verdade (MicroSIP/Linphone).** O modo `lan_ip` foi validado com SIP + RTP gerados por script na própria máquina, apontando para o IP da LAN; falta registrar um MicroSIP/Linphone de verdade (`LAN_IP=<ip> docker compose up -d`). As regras novas de origem (INVITE do IP do registro; BYE/CANCEL só dos participantes) passaram no teste automático, mas não foram vistas com um softphone real.
2. **Windows.** Os passos do `SUBIR.md` para Windows seguem a documentação, mas não foram executados num Windows. O comando único (`docker compose up -d --build`) não depende mais de Terraform instalado.
3. **Commit / repositório público.** Nada foi commitado. O pipeline `.github/workflows/ci.yml` só roda depois que o código estiver no GitHub.
4. **Não feito** (fica como limite declarado): autenticação SIP (Digest), migração de áudio de conversa em curso, autoescala dos consumidores pela fila (o Ramal escala pela demanda de chamadas), OpenTelemetry, duas versões do contrato coexistindo, índice por data na Auditoria.

## Estado atual

O ambiente está **no ar**, recriado do zero hoje pelo `docker compose up -d --build`: MiniStack, Postgres do "RDS" e os 7 serviços ECS (2× `central`, `central-sip`, `media-1` na zona A, `media-2` na zona B, `ramal` de 1 a 3 réplicas, 2× `auditoria`, 2× `auditoria-consumer`) em `awsvpc`, com os botões de falha desligados (`demo = {}`). Também fica o container de apoio `voip-demo-tools` (scripts de `demo/`). Para derrubar:
```bash
docker compose run --rm terraform destroy -auto-approve
docker compose down -v
docker rm -f voip-demo-tools
```
