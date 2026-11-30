# Nó de mídia (relay RTP) — media-1, media-2 (C#)

Relay de áudio **persistente** com uma faixa de portas UDP própria. Cada nó roda como um serviço ECS (`media-1`: 10000-10039, `media-2`: 10100-10139), publica um heartbeat no DynamoDB a cada 5 s e atende várias chamadas ao mesmo tempo: 4 portas por chamada, 10 chamadas por nó.

```
               PUT /sessions/{callId}   (Central, no nó com mais portas livres)
                          │
Ramal 1001 ──RTP──► :A ┐  ▼               ┌ :B ◄──RTP── Ramal 1002
           ◄───────────┤  media-1         ├──────────►
                       └ (sessão da chamada)┘
                          │ heartbeat 5 s: free_ports, host, control_url
                          ▼
                  DynamoDB media-nodes ◄── Scan da Central
```

## Ciclo de uma sessão

| Momento | Quem | O quê |
|---|---|---|
| INVITE | Central (`CallWorker`, depois da autorização no ramal) | Scan em `media-nodes`, escolhe o nó vivo com mais portas livres, `PUT /sessions/{callId}`; nó cheio ou fora → próximo |
| Toque | Central (`SipProxy`) | reescreve o SDP: chamador → perna A, destino → perna B |
| Conversa | nó | repassa RTP e RTCP entre as pernas |
| BYE, CANCEL, recusa, sem resposta, falha da saga | Central | `DELETE /sessions/{callId}` (de qualquer réplica: a URL do nó fica no banco) |
| Central caiu / `DELETE` perdido | nó | libera a sessão sozinho após `IDLE_TIMEOUT_SECONDS` sem pacotes |
| PUT que chega depois do prazo (nó congelado) | nó | recusa com `410` (cabeçalho `X-Request-Deadline`): nenhuma sessão órfã |

## Como repassa

- Slot `i` da faixa: perna A = `PORT_MIN + 4i` (RTP) e `+1` (RTCP); perna B = `+2` e `+3`.
- Cada perna **trava no endereço do primeiro pacote** que recebe (RTP simétrico, como o MicroSIP e o Linphone fazem). Funciona atrás de NAT, sem ler o SDP.
- Pacotes de outro endereço são descartados. Se o endereço travado ficar calado por `RELATCH_MS` (5 s), outro pode assumir (ex.: troca de porta num re-INVITE).
- A Central desliga vídeo (porta 0) e remove candidatos ICE e `a=rtcp` do SDP.

## API de controle (TCP na porta `CONTROL_PORT`, padrão = `PORT_MIN`)

| Rota | Resposta |
|---|---|
| `PUT /sessions/{callId}` | `201` (nova) / `200` (já existia) com `{node, host, portA, portB}`; `503` sem portas; `410` passou do `X-Request-Deadline` |
| `DELETE /sessions/{callId}` | `204` (idempotente) |
| `GET /health` | `200` |
| `GET /stats` | portas livres, sessões, pernas travadas e pacotes |

TCP e UDP não disputam porta: o controle em 10000/tcp convive com o RTP em 10000/udp, e dois nós no mesmo host (modo host) não colidem.

## Heartbeat (tabela `media-nodes`)

Um item por nó: `node_id`, `host`, `control_url`, `port_min`, `port_max`, `total_ports`, `free_ports`, `active_sessions`, `last_heartbeat` (segundos Unix), `started_at`, `expires_at` (TTL). Publicado a cada `HEARTBEAT_SECONDS` e também logo depois de cada alocação/liberação. Ao encerrar (SIGTERM), o nó apaga o próprio item. Se o DynamoDB cair, o áudio das sessões abertas continua; só a Central deixa de ver o nó até o heartbeat voltar.

## Configuração (variáveis de ambiente)

| Variável | Padrão | Quem define |
|---|---|---|
| `NODE_ID` | `media-1` | Terraform |
| `PORT_MIN` / `PORT_MAX` | `10000` / `PORT_MIN + 39` | Terraform (`media.nodes`) |
| `CONTROL_PORT` | `PORT_MIN` | Terraform |
| `ADVERTISE_HOST` | IP da interface do container | Terraform no modo host (`lan_ip`) |
| `MEDIA_NODES_TABLE` | `media-nodes` | Terraform |
| `HEARTBEAT_SECONDS` | `5` (0 = sem heartbeat) | Terraform |
| `HEARTBEAT_TTL_SECONDS` | `30` | opcional |
| `IDLE_TIMEOUT_SECONDS` | `90` | Terraform |
| `RELATCH_MS` | `5000` | opcional |
| `AWS_REGION`, `AWS_ENDPOINT_URL` | | Terraform / injetado pelo ECS do MiniStack |

## Rodar e testar

```bash
docker build -t audio-relay:latest .            # nesta pasta
dotnet test                                      # 14 testes (precisa do SDK 10, ou rode no container do SDK)
```

Teste de ponta a ponta sem softphone: quatro "ramais" falam SIP com a `central-sip`, fazem duas chamadas ao mesmo tempo e trocam RTP pelos nós. Confere a escolha do nó com mais portas livres, o SDP, o áudio nos dois sentidos e a liberação no BYE. Precisa do ambiente do `infra-terraform` no ar (ver `../SUBIR.md`):

```bash
# na raiz do pacote (voip-distribuido/), modo padrão (awsvpc)
SIP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
      $(docker ps --format '{{.Names}}' | grep -E 'ministack-ecs-.*-central-sip$'))
docker run --rm --network sip-local -v "$PWD/audio-relay/scripts:/s:ro" python:3.12-alpine \
    python /s/teste_sip_audio.py $SIP

# com lan_ip (modo host), direto da máquina
MINISTACK=http://localhost:4566 python3 audio-relay/scripts/teste_sip_audio.py <lan_ip>
```

Stack: .NET 10, só o runtime (sem ASP.NET): a API de controle é um `TcpListener`. AWS SDK só para o DynamoDB.

## Cancelamento antes da abertura (marca de liberação)

`DELETE /sessions/{callId}` deixa uma marca no nó por 10 minutos, mesmo quando a sessão não existe. Um `PUT` da mesma chamada que chegue depois (atrasado na rede, ou o pedido que a Central abandonou por falta de resposta e cancelou) recebe `410 session_released` e não abre nada. É a mesma ideia do `released` sem participantes no serviço de Ramal. A Central manda esse DELETE sempre que um PUT fica sem resposta válida (alocação ambígua). Teste: `Delete_before_put_leaves_a_mark_and_the_late_put_does_not_open_a_session` (14 testes no total).
