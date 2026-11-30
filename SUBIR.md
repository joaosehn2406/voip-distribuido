# Como subir o VoIP distribuído (Linux e Windows)

Tudo roda na sua máquina, dentro do **MiniStack** (emulador da AWS em `localhost:4566`). O Terraform cria a "AWS" lá dentro: ECS, SQS, DynamoDB, RDS. Cada serviço ECS vira um container Docker de verdade. Nenhuma credencial da AWS real é usada.

```
                         ┌─► SQS chamadas-encerradas ──► Auditoria (transação) ──► DynamoDB chamadas + inbox
SNS chamadas-encerradas ─┤
         ▲ outbox        └─► SQS ramal-chamadas-encerradas ──► Ramal (libera sessão + estatísticas)
Ramal 1001 ◄─SIP─► Central SIP ◄─SIP─► Ramal 1002
  (MicroSIP)        │       │          (Linphone)
       ┆ RTP     media-1  media-2         RTP ┆
       └┄┄┄┄┄► 10000-10039 10100-10139 ◄┄┄┄┄┄┄┘
                    └─heartbeat 5 s─► DynamoDB media-nodes ◄─ Scan da Central
```

**Um comando sobe tudo** (pasta `voip-distribuido/`): `docker compose up -d --build`. Ele builda as 4 imagens, sobe o MiniStack e roda o Terraform num container (serviço `terraform`), que cria a infra e os 7 serviços e espera o ramal responder. Rodar de novo não duplica nada. Os cenários de falha da apresentação (F1–F8) estão no fim, com um script para cada.

| Modo | Comando | Para quê |
|---|---|---|
| **Padrão** | `docker compose up -d --build` | tudo na rede do Docker; teste automático de SIP + áudio (sem softphone) |
| **Softphones** | `LAN_IP=<IP da máquina> docker compose up -d` | MicroSIP/Linphone de verdade ligando entre si pela rede |

> **Testado:** Linux (Ubuntu, Docker Engine 29, Terraform 1.15), nos dois modos. **Windows:** os passos seguem a documentação do Docker Desktop e do WSL, mas não foram executados num Windows.

---

## Linux

### 1. Pré-requisitos (uma vez)

- **Docker Engine** com o plugin compose: `curl -fsSL https://get.docker.com | sh` e `sudo usermod -aG docker $USER` (saia e entre de novo na sessão).
- **AWS CLI v2** (para conferir as coisas e para os scripts de `demo/`): <https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html>
- **Terraform** >= 1.6 é **opcional**: o compose já roda o Terraform num container (`docker compose run --rm terraform <comando>`). Se instalar (<https://developer.hashicorp.com/terraform/install>), o da máquina e o do container usam o mesmo estado.
- ~8 GB de RAM livres e as portas `4566` e `15432` livres.

Não precisa de .NET, Java nem Ruby: tudo compila dentro do `docker build`.

### 2. Subir tudo (um comando)

Na pasta `voip-distribuido/` (a primeira vez baixa os SDKs e builda as imagens: alguns minutos):

```bash
docker compose up -d --build
docker compose logs -f terraform      # termina com "== pronto: 7 serviços ECS no ar"
```

O que ele faz: builda `central`, `auditoria`, `ramal` (rodando os testes JUnit) e `audio-relay`; sobe o MiniStack; roda `terraform init` + `apply` em `infra-terraform/` (126 recursos, ~1,5 min) e espera o ramal responder pelo ALB emulado. `--build` só refaz o que mudou.

<details><summary>Fluxo manual equivalente (passo a passo, como antes)</summary>

```bash
docker build -t central:latest     -f CentralVoip/src/Central.Api/Dockerfile CentralVoip
docker build -t auditoria:latest   auditoria-voip
docker build -t ramal:latest       ramal-service
docker build -t audio-relay:latest audio-relay
cd infra-terraform
docker compose up -d            # só o MiniStack (mesmo projeto "voip" do compose de cima)
terraform init && terraform apply
```
</details>

Confira:

```bash
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1
AWS="aws --endpoint-url http://localhost:4566"

$AWS ecs list-services --cluster voip-local-cluster --output text | wc -l     # 7 serviços
docker ps --format '{{.Names}}\t{{.Status}}' | grep ministack-ecs            # central, central-sip, media-1, media-2, ramal, auditoria, auditoria-consumer
$AWS dynamodb scan --table-name media-nodes \
     --query 'Items[].[node_id.S,host.S,free_ports.N]' --output table         # media-1 e media-2 com 40 portas livres
```

### 3. Teste automático (SIP + áudio, sem softphone)

Quatro "ramais" de mentira registram na Central, fazem duas chamadas ao mesmo tempo e trocam áudio pelos nós de mídia:

```bash
# na pasta voip-distribuido/
SIP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
      $(docker ps --format '{{.Names}}' | grep -E 'ministack-ecs-.*-central-sip$'))
docker run --rm --network sip-local -v "$PWD/audio-relay/scripts:/s:ro" python:3.12-alpine \
    python /s/teste_sip_audio.py $SIP
```

Tem que terminar com `RESULTADO: tudo certo`. Repare que a chamada 1 vai para o `media-1` e a 2 para o `media-2` (o de mais portas livres naquele momento).

As chamadas chegam na Auditoria pelo SQS:

```bash
$AWS dynamodb scan --table-name chamadas \
     --query 'Items[].[call_id.S,caller.S,callee.S,status.S,duration_seconds.N]' --output table
AUD=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
      $(docker ps --format '{{.Names}}' | grep -E 'ministack-ecs-.*-auditoria$'))
docker run --rm --network sip-local curlimages/curl -s "http://$AUD:3000/api/v1/calls?per_page=5"
```

### 4. Softphones de verdade (MicroSIP, Linphone)

1. Descubra o IP da máquina na rede: `ip route get 1.1.1.1` (o número depois de `src`, ex.: `192.168.0.10`).
2. Suba nesse modo (da pasta `voip-distribuido/`):
   ```bash
   LAN_IP=192.168.0.10 docker compose up -d
   ```
   (equivale a `terraform apply -var lan_ip=192.168.0.10` em `infra-terraform/`)
   A `central-sip` e os nós de mídia passam a escutar direto nas portas da máquina: 5060/udp (SIP), 10000-10039/udp e 10100-10139/udp (áudio).
3. Firewall (se estiver ligado): `sudo ufw allow 5060/udp && sudo ufw allow 10000:10139/udp`.
4. Configure os softphones (os ramais 1001 a 1040 e 2001 a 2040 existem no serviço de ramal):

   | Campo | Ramal 1001 (MicroSIP, Windows) | Ramal 1002 (Linphone) |
   |---|---|---|
   | Usuário / login | `1001` | `1002` |
   | Domínio / servidor SIP | `192.168.0.10` (porta 5060) | `192.168.0.10` (porta 5060) |
   | Senha | vazia | vazia |
   | Transporte | UDP | UDP |
   | ICE / STUN | desligados | desligados |

   - **MicroSIP:** *Menu → Add account*, preencha *SIP Server* e *Domain* com o IP, *Username* com o ramal.
   - **Linphone:** *Assistente → Usar uma conta SIP*, nome de usuário `1002`, domínio `192.168.0.10`, transporte UDP. Em *Configurações → Rede*, desligue ICE e STUN.
5. Ligue do 1001 para o 1002. Durante a chamada:
   ```bash
   $AWS dynamodb scan --table-name media-nodes --query 'Items[].[node_id.S,free_ports.N]' --output table   # um nó com 36
   curl -s http://192.168.0.10:10000/stats      # media-1: sessão, pernas travadas, pacotes
   ```
   Depois do "desligar", a chamada aparece em `chamadas` (passo 3).
6. Para voltar ao modo padrão: `docker compose up -d` (sem `LAN_IP`).

O INVITE só é aceito do mesmo endereço IP em que o ramal se registrou, e BYE/CANCEL só dos dois lados da chamada: um softphone de terceiro não derruba nem origina chamada em nome de outro ramal (veja `VALIDACAO.md`).

Teste sem softphone também funciona nesse modo, direto da máquina:
`MINISTACK=http://localhost:4566 python3 audio-relay/scripts/teste_sip_audio.py 192.168.0.10`

### 5. Derrubar

```bash
docker compose run --rm terraform destroy -auto-approve   # remove tudo de dentro do MiniStack
docker compose down -v                                    # para o MiniStack e apaga o estado dele
docker rm -f voip-demo-tools 2>/dev/null                  # container de apoio dos scripts de demo/
```

Para subir de novo depois: passo 2. Se a máquina reiniciou com o ambiente no ar, veja "Problemas comuns" (o MiniStack morto não volta inteiro).

---

## Windows

> **V4.4:** para um roteiro linear de instalação, subida e testes no PowerShell, comece por [`tutorial.md`](tutorial.md). Os cenários `demo/*.sh` têm a entrada `demo/executar.ps1` (requer Git for Windows). O teste SIP/RTP tem a entrada `demo/testar-sip.ps1`. O F6 desta versão recupera o IP do MiniStack se outra tarefa o ocupar durante a queda.

Existem dois caminhos:

| Caminho | Bom para | Softphones no Windows |
|---|---|---|
| **A. Docker Desktop + PowerShell** | subir tudo e rodar o teste automático | só com o *host networking* do Docker Desktop (experimental, pode falhar no UDP) |
| **B. WSL2 (Ubuntu) com Docker Engine e rede espelhada** | ligar com MicroSIP/Linphone de verdade | sim: é o mesmo que o Linux |

Se o objetivo é a demonstração com MicroSIP, vá direto para o **B**.

### A. Docker Desktop + PowerShell

#### A1. Pré-requisitos

- **Docker Desktop** 4.34+ com o backend WSL 2 e containers Linux (o padrão). Em *Settings → Resources*, deixe pelo menos 8 GB de memória.
- **AWS CLI** (o Terraform é opcional: roda dentro do compose), num PowerShell:
  ```powershell
  winget install Amazon.AWSCLI
  ```
  Feche e abra o PowerShell depois.
- Extraia o zip numa pasta sem acentos (ex.: `C:\voip\voip-distribuido`). Se os arquivos vierem do Git, use `git config --global core.autocrlf false` antes do clone: os scripts `.sh` e o `bin/docker-entrypoint` quebram com fim de linha do Windows (CRLF).

#### A2. Subir tudo

```powershell
cd C:\voip\voip-distribuido
docker compose up -d --build
docker compose logs -f terraform      # termina com "== pronto"
```

O `docker-compose.yml` monta o `/var/run/docker.sock`: no Docker Desktop isso funciona igual, e é por ele que o MiniStack cria os containers do ECS.

#### A3. Conferir

```powershell
$env:AWS_ACCESS_KEY_ID = "test"; $env:AWS_SECRET_ACCESS_KEY = "test"; $env:AWS_DEFAULT_REGION = "us-east-1"
aws --endpoint-url http://localhost:4566 ecs list-services --cluster voip-local-cluster
docker ps --format "{{.Names}}`t{{.Status}}" | Select-String ministack-ecs
aws --endpoint-url http://localhost:4566 dynamodb scan --table-name media-nodes --query "Items[].[node_id.S,host.S,free_ports.N]" --output table
```

#### A4. Teste automático

No Windows os IPs dos containers (172.x) não são alcançáveis do PowerShell, então o teste roda num container dentro da rede `sip-local`:

```powershell
cd C:\voip\voip-distribuido
$sipName = docker ps --format "{{.Names}}" | Where-Object { $_ -match 'ministack-ecs-.*-central-sip$' }
$SIP = docker inspect -f "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}" $sipName
docker run --rm --network sip-local -v "${PWD}\audio-relay\scripts:/s:ro" python:3.12-alpine python /s/teste_sip_audio.py $SIP
```

Auditoria:

```powershell
aws --endpoint-url http://localhost:4566 dynamodb scan --table-name chamadas --query "Items[].[call_id.S,caller.S,callee.S,status.S]" --output table
$audName = docker ps --format "{{.Names}}" | Where-Object { $_ -match 'ministack-ecs-.*-auditoria$' }
$AUD = docker inspect -f "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}" $audName
docker run --rm --network sip-local curlimages/curl -s "http://${AUD}:3000/api/v1/calls?per_page=5"
```

#### A5. Softphones com Docker Desktop (procedimento antigo)

**V4.4:** para o teste validado com dois MicroSIP e áudio no mesmo Windows, siga [MICROSIP-WINDOWS.md](MICROSIP-WINDOWS.md). Neste computador, o modo host direto recebeu UDP mas não devolveu as respostas; as pontes com portas publicadas resolveram SIP e RTP. Os passos abaixo permanecem como referência histórica.

1. *Settings → Resources → Network → Enable host networking* (exige login no Docker Desktop). Aplique e reinicie.
2. IP do Windows: `ipconfig` (adaptador da rede local, ex.: `192.168.0.10`).
3. `$env:LAN_IP = "192.168.0.10"; docker compose up -d`
4. Libere o firewall do Windows (PowerShell como administrador):
   ```powershell
   New-NetFirewallRule -DisplayName "VoIP SIP e RTP" -Direction Inbound -Protocol UDP -LocalPort 5060,10000-10139 -Action Allow
   ```
5. Configure o MicroSIP como na tabela do Linux (passo 4).

Se o registro funcionar mas o áudio não (ou nada responder em UDP), é a limitação conhecida do host networking do Docker Desktop com UDP: use o caminho **B**.

### B. WSL2 + Docker Engine com rede espelhada (recomendado para MicroSIP)

Com a rede espelhada (*mirrored*), o Ubuntu do WSL usa o mesmo IP do Windows. Os containers em modo host escutam direto nas portas do Windows, e o MicroSIP (no Windows ou em outro PC) alcança a Central pelo IP do Windows.

1. **Windows 11 22H2 ou mais novo.** Num PowerShell:
   ```powershell
   wsl --install -d Ubuntu-24.04
   ```
2. Crie `C:\Users\<você>\.wslconfig` com:
   ```ini
   [wsl2]
   networkingMode=mirrored
   memory=8GB
   ```
   Depois: `wsl --shutdown` e abra o Ubuntu de novo.
3. PowerShell **como administrador**, para o WSL receber conexões da rede e o firewall deixar passar SIP e RTP:
   ```powershell
   Set-NetFirewallHyperVVMSetting -Name '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' -DefaultInboundAction Allow
   New-NetFirewallRule -DisplayName "VoIP SIP e RTP" -Direction Inbound -Protocol UDP -LocalPort 5060,10000-10139 -Action Allow
   ```
4. Se o Docker Desktop estiver instalado, feche-o (ou desligue *Settings → Resources → WSL integration* para essa distro), para não haver dois Docker disputando.
5. Dentro do Ubuntu, instale o Docker Engine e a AWS CLI (Terraform é opcional) como no **Linux, passo 1**.
6. Copie o projeto para dentro do Linux (é bem mais rápido que trabalhar em `/mnt/c`):
   ```bash
   cp -r /mnt/c/voip/voip-distribuido ~/ && cd ~/voip-distribuido
   ```
7. Siga o **Linux, passos 2 a 5**. No passo 4, `ip route get 1.1.1.1` dentro do WSL já mostra o IP do Windows: é ele que vai no `lan_ip` e no MicroSIP.

---

## Cenários de falha da apresentação (F1–F8)

Cada cenário tem um script em `demo/` que **provoca a falha, mostra os logs e o estado dos bancos e confere o resultado esperado** (✔/✘). No fim, ele desfaz o que provocou. Os mesmos passos podem ser feitos à mão, ao vivo: os comandos estão em cada cenário.

### Antes de apresentar

- Ambiente no ar (`docker compose up -d --build`). Os scripts usam `docker` e `aws` (e o `terraform` da máquina se houver; senão o do compose) e funcionam no **Linux e no WSL**; no Windows sem WSL, use `demo/executar.ps1` no PowerShell (que chama o Git Bash). O ensaio completo no Windows ainda precisa de validação com Docker Desktop e AWS CLI instalados.
- Rode tudo da pasta `voip-distribuido/`:
  ```bash
  ./demo/estado.sh          # foto do sistema: serviços, banco da Central, ramal, nós, filas, Auditoria
  ./demo/todos.sh           # ensaio: os 13 roteiros em sequência (~16 min) e um placar no fim
  DEMO_PAUSA=1 ./demo/f1.sh # ao vivo: para em cada passo e espera Enter (dá tempo de explicar)
  ./demo/restaurar.sh       # se algo ficou pela metade: religa tudo e desliga os botões de falha
  ```
- Os botões de falha são a variável `demo` do Terraform (`infra-terraform/demo.tf`). `terraform apply` sem ela volta tudo ao normal (sem Terraform na máquina: `docker compose run --rm terraform apply -auto-approve -var 'demo={...}'`). Os scripts mantêm o `lan_ip` sozinhos; **à mão, se você usa softphones, repita o `-var lan_ip=...` em todo `terraform apply`** (senão a Central volta para o modo padrão).
- Para mostrar logs ao vivo, deixe um terminal aberto em: `docker logs -f $(docker ps --format '{{.Names}}' | grep -E 'central-sip$')` (troque `central-sip` por `auditoria-consumer`, `ramal`, `media-1`...).

| # | Script | Tempo |
|---|---|---|
| F1 | `./demo/f1.sh` (ramal falhando) · `./demo/f1.sh midia` (nós de mídia fora) | ~1 min |
| F2 | `./demo/f2.sh` | ~2 min |
| F3 | `./demo/f3.sh` | 10 s |
| F4 | `./demo/f4.sh` | ~1,5 min |
| F5 | `./demo/f5.sh` (100 chamadas, 10 destinos) · `./demo/f5.sh no` (100 pedidos, 10 slots do nó) | 15 s |
| F6 | `./demo/f6.sh [segundos]` | ~1,5 min |
| F7 | `./demo/f7.sh` (ramal atrasado) · `./demo/f7.sh midia` (nó congelado) | ~1 min |
| F8 | `./demo/f8.sh [chamadas]` | ~1,5 min |
| T01 | `./demo/t01.sh` (Central morre logo depois de encerrar, com o ramal fora) | ~1 min |
| Escala | `./demo/escala-ramal.sh` (3 conversas: o Ramal vai de 1 a 3 réplicas e volta a 1) | ~2 min |

### F1 — Compensação

**Provocar:** taxa de falha da dependência (serviço de ramal) em 100%.
```bash
cd infra-terraform && terraform apply -var 'demo={ramal_failure_rate=1}'
```
Ligue do softphone 1001 para o 1002 (ou rode `./demo/f1.sh`). Volte com `terraform apply`.

**Esperado:** o softphone recebe **503** e o destino nunca toca (pela API: `failed` / `media_failure`). Na Central os ramais voltam a `available`, no ramal a sessão fica `released` e nenhum nó de mídia é alocado.

**Mostrar:** log da Central `Chamada … falhou (media_failure); ramais liberados (compensação)` e do ramal `Falha simulada ao abrir a sessão`. No banco, `./demo/estado.sh` (tabelas `calls` e `extensions`).

**Variante (`./demo/f1.sh midia`):** `docker pause` nos dois nós de mídia. O ramal **autoriza e abre** a sessão, o passo de áudio falha (`audio_failure`) e a Central **desfaz** a sessão do ramal: os dois logs aparecem com 30 ms de diferença. É a compensação de um passo que já tinha dado certo.

### F2 — Serviço morre no meio

**Provocar:** `docker kill` no consumidor da Auditoria **enquanto ele processa**. O processamento normal leva milissegundos, então o cenário liga um atraso de demonstração: o consumer grava o efeito (upsert em `chamadas`) e segura a confirmação (o `DeleteMessage` no SQS) por 20 s.
```bash
cd infra-terraform
terraform apply -var 'demo={consumer_replicas=2,consumer_delay_seconds=20,consumer_visibility_seconds=30}'
```
Faça e desligue uma chamada. Quando uma réplica logar `DEMO: efeito aplicado (call_id=…)`, mate essa réplica: `docker kill <container>`.

**Esperado:** a mensagem não foi confirmada, então volta depois da visibilidade (30 s) e é pega pela **outra réplica**. O ECS também repõe a réplica morta em ~5 s. A reentrega é reconhecida (`result=duplicate`): o item em `chamadas` continua **um só, com 1 messageId**, e a fila termina vazia.

**Mostrar:** os logs das duas réplicas (a morta mostra `efeito aplicado … processed`, a outra `… duplicate` e `SQS message processed`) e o item no DynamoDB:
```bash
aws --endpoint-url http://localhost:4566 dynamodb get-item --table-name chamadas --key '{"call_id":{"S":"<id>"}}'
```

### F3 — Mensagem duplicada

**Provocar:** republicar o mesmo evento (mesmo `messageId`) 5 vezes **no tópico**: cada publicação chega às duas filas assinantes, então os **dois** consumidores (Auditoria e Ramal) recebem 5 cópias.
```bash
for i in 1 2 3 4 5; do
  aws --endpoint-url http://localhost:4566 sns publish \
    --topic-arn arn:aws:sns:us-east-1:000000000000:chamadas-encerradas \
    --message file://auditoria-voip/contracts/call.completed.v1.example.json
done
```
O script `./demo/f3.sh` faz o mesmo com um evento novo a cada execução.

**Esperado:** um único efeito em cada consumidor. A Auditoria loga 1 `result=processed` e 4 `result=duplicate`, e há 1 item em `chamadas` com 1 messageId (`message_ids`) e 1 linha no inbox `auditoria-mensagens`, gravados na mesma transação. O Ramal loga o mesmo (`Evento processado: … result=processed` e 4 `duplicate`) e tem 1 linha em `processed_events` (`GET /stats/events`).

### F4 — Mensagem venenosa

**Provocar:** publicar um payload inválido no meio de mensagens boas. Visibilidade curta para as tentativas caberem na apresentação (o normal é 120 s):
```bash
cd infra-terraform && terraform apply -var 'demo={consumer_visibility_seconds=5}'
aws --endpoint-url http://localhost:4566 sqs send-message \
  --queue-url http://localhost:4566/000000000000/chamadas-encerradas --message-body '{"invalido": true}'
```

**Esperado:** o consumer tenta **5 vezes** (`SQS message failed … InvalidMessage`; `maxReceiveCount` = 5) e a mensagem vai para a DLQ `chamadas-encerradas-dlq`. As mensagens boas publicadas junto são gravadas normalmente.

**Mostrar:** os logs e as filas (`./demo/estado.sh`, seção Filas). Para ler a DLQ:
```bash
aws --endpoint-url http://localhost:4566 sqs receive-message --queue-url http://localhost:4566/000000000000/chamadas-encerradas-dlq
```
`./demo/restaurar.sh --limpar-dlq` esvazia a DLQ depois.

### F5 — Corrida pelo recurso

**Provocar:** 100 requisições simultâneas para 10 unidades. Só dá para fazer com script: `./demo/f5.sh` dispara 100 `POST /calls` **juntos** (chamadores 3001-3100, criados no ramal na hora) para 10 ramais de destino (2001-2010).

**Esperado:** **exatamente 10 tocando** (uma por destino) e **90 `failed` com `callee_busy`**, que são recusadas e compensadas. O ramal fica com 10 sessões abertas, e as 10 chamadas com áudio se dividem entre `media-1` e `media-2` (cada uma no nó que tinha mais portas livres na hora). O script desliga as 10 no fim.

**Variante (`./demo/f5.sh no`):** as 10 unidades são os slots de um nó de mídia (40 portas ÷ 4). Com 100 `PUT /sessions` simultâneos no `media-1`, saem 10 × `201` e 90 × `503`, e o heartbeat publica 0 portas livres na hora.

Com softphone: ligue para um ramal que já está em chamada e o softphone recebe **486 Busy**.

### F6 — Broker fora do ar

**Provocar:** tirar o MiniStack (SQS, DynamoDB, ALB do ramal) do ar por 30 s:
```bash
IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "sip-local").IPAddress}}' ministack)
docker network disconnect sip-local ministack
# ... desligue chamadas em andamento, espere 30 s ...
docker network connect --ip "$IP" sip-local ministack
```
> **Não use `docker stop ministack`.** No MiniStack o broker mora junto com toda a "AWS" emulada: parar o container derruba as tasks e o Postgres do RDS e perde os dados (testado). Tirar da rede é, para os serviços, exatamente o broker sumindo.

**Esperado:** as chamadas em andamento terminam normalmente e os eventos ficam na **outbox** da Central. A Central loga `Broker/banco indisponível (No route to host …); nova tentativa em 2.1s` (backoff), o consumer `SQS receive failed`, e os nós `heartbeat falhou`. Quando o broker volta, tudo reconecta sozinho: `Publicação na fila restabelecida`, a outbox drena em segundos, a Auditoria grava todas as chamadas e **nenhuma mensagem se perde**. As liberações de sessão no ramal que falharam durante a queda são refeitas (`Liberação pendente (ramal) … concluída`).

**Mostrar:** `./demo/estado.sh` durante (outbox com pendentes) e depois (pendentes = 0).

### F7 — Resposta tardia

**Provocar:** latência da dependência maior que o prazo da Central (`MEDIA_TIMEOUT_MS` = 3000):
```bash
cd infra-terraform && terraform apply -var 'demo={ramal_latency_ms=5000}'
```
Ligue (softphone ou `./demo/f7.sh`) e volte com `terraform apply`.

**Esperado:** em 3 s a chamada vira `failed` / `media_timeout` (503 no softphone) e os ramais são liberados. A resposta do ramal chega 2 s depois e é **recusada**: o log do ramal mostra `Compensação … chegou antes da abertura` e depois `Abertura recusada: … já foi liberada/compensada`. Nenhuma sessão fica aberta.

**Variante (`./demo/f7.sh midia`):** `docker pause` no `media-1` com o heartbeat ainda fresco. A Central espera 2 s, desiste e aloca no `media-2`. Quando o `media-1` volta, o pedido atrasado chega e o nó o recusa: `pedido de sessão … recusado: chegou 284 ms depois do prazo`. Nenhuma sessão órfã.

### F8 — Escala horizontal

**Provocar:** 3 réplicas do consumidor:
```bash
cd infra-terraform && terraform apply -var 'demo={consumer_replicas=3}'
```
Gere carga com `./demo/f8.sh` (30 chamadas completas em paralelo).

**Esperado:** as 30 viram 30 itens em `chamadas`, cada um com 1 messageId, e a carga se divide entre as réplicas (num ensaio: 8 / 8 / 14). Nenhum efeito duplicado.

**Mostrar:** a contagem por réplica que o script imprime, ou `docker logs <réplica> | grep -c processed` em cada uma.

### T01 — Central morre depois do commit (falha surpresa provável)

**Provocar:** `./demo/t01.sh`: chamada em conversa, `docker pause` no ramal, desligar (a liberação HTTP falha), `docker kill` na `central` e `docker unpause` no ramal.

**Esperado:** o encerramento gravou, no mesmo commit, a linha `pending_releases (call_id, 'ramal')`. Quando o ramal volta, a sessão é liberada sem mexer no banco: pelo sweep da `central-sip` (`Liberação pendente (ramal) … concluída`) e/ou pelo próprio ramal ao consumir o `call.completed`. Nenhuma sessão `open` sobra e a chamada seguinte entre os mesmos ramais completa.

### Falha surpresa: o que prever

| Se o professor derrubar… | O que deve acontecer |
|---|---|
| um nó de mídia (`docker kill`) | as chamadas novas vão para o outro nó (o heartbeat do morto envelhece em 15 s e, até lá, a Central desiste dele em 2 s). As chamadas em curso nele perdem o áudio, mas a sinalização segue. O ECS sobe outro em segundos e ele volta a publicar heartbeat |
| os dois nós de mídia | chamadas novas `failed` / `audio_failure` (503), com tudo compensado (como em F1 midia) |
| o ramal | chamadas novas `failed` / `media_failure`, compensadas. As que terminam nesse meio-tempo deixam a liberação pendente, que é refeita quando o ramal volta. O ECS o recria |
| uma `central` (HTTP) | a outra réplica (são 2) e a `central-sip` seguem; o ECS a recria. Chamadas presas em `connecting` são compensadas pelo sweep em 15 s |
| uma réplica do `ramal` | as outras seguem (o Ramal roda de 1 a 3 réplicas conforme as conversas); o ECS repõe e a Central reajusta pela demanda |
| a `central-sip` | os registros SIP (em memória) se perdem; os softphones registram de novo sozinhos. Chamadas em curso perdem a sinalização |
| um `auditoria-consumer` | a outra réplica (são 2 por padrão) continua consumindo; o que a morta tinha recebido e não confirmou volta depois da visibilidade. O ECS recria a réplica |
| a Central logo depois de encerrar uma chamada (antes de liberar o ramal) | a intenção de liberar já estava gravada no mesmo commit (`pending_releases`): o sweep de qualquer réplica libera em ~15 s; e o Ramal também libera ao consumir o `call.completed` |
| a `auditoria` (API) | só a consulta para; nenhum evento se perde |
| o ramal | além do acima, os eventos ficam na fila dele (`ramal-chamadas-encerradas`) e são consumidos quando volta; a Auditoria não é afetada (fila própria) |
| o broker | igual a F6 |

---

## Problemas comuns

| Sintoma | O que fazer |
|---|---|
| `terraform apply` falha com `Creation of service was not idempotent` | um apply anterior caiu no meio e o serviço ficou no MiniStack sem estar no estado. Apague e repita: `aws --endpoint-url http://localhost:4566 ecs delete-service --cluster voip-local-cluster --service <nome> --force` e `terraform apply` |
| Serviço com `runningCount 0` que não sai do lugar depois de erros | force uma nova subida: `aws --endpoint-url http://localhost:4566 ecs update-service --cluster voip-local-cluster --service <nome> --force-new-deployment` |
| Mudou uma imagem (novo `docker build`) e o container continua velho | mesmo `--force-new-deployment` no serviço daquela imagem |
| O MiniStack foi parado (`docker stop`, reinício da máquina, `docker compose down`) | ele derruba as tasks e o Postgres do RDS, e o que volta não bate com o estado do Terraform (testado: filas, tabelas e os nós de mídia sumiram; o MiniStack só salva o estado num desligamento limpo e, ao subir, remove os containers que criou). Recrie do zero: `docker compose down -v`, apague `terraform.tfstate*` em `infra-terraform/` e `docker compose up -d --build` (~2 min) |
| Um script de `demo/` foi interrompido no meio | `./demo/restaurar.sh` (religa o MiniStack na rede, despausa os nós, desliga os botões de falha, encerra chamadas penduradas) |
| `media-nodes` vazia ou com heartbeat velho | `docker logs <container do media-1>`; o nó loga cada heartbeat que falha e cada sessão aberta/fechada |
| Chamada `failed` com `audio_failure` | nenhum nó vivo com portas livres: confira `media-nodes` e os containers `media-*` |
| Softphone registra mas não toca / sem áudio | confira o `lan_ip` (tem que ser o IP que o softphone alcança), o firewall (5060 e 10000-10139 UDP) e se ICE/STUN estão desligados no softphone |
| Porta 5060 ocupada no modo `lan_ip` | outro softphone/PBX na mesma máquina; feche-o ou rode o softphone em outra máquina |

Mais detalhes de cada peça: `infra-terraform/README.md` (infra), `audio-relay/README.md` (nós de mídia), `central-patch/README.md` (Central), `auditoria-patch/README.md` (Auditoria), `VALIDACAO.md` (o que foi testado).
