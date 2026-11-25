# VoIP distribuído: validação local no MiniStack

Trabalho final de Sistemas Distribuídos (FURB). Telefonia de ramais seguindo o desenho do `image.png`: softphones (MicroSIP, Linphone) falam SIP com a **Central**; o áudio passa por **nós de mídia** persistentes (`media-1` UDP 10000-10039, `media-2` UDP 10100-10139) que publicam heartbeat a cada 5 s no DynamoDB `media-nodes`; a Central faz Scan e aloca cada chamada no nó com mais portas livres. No fim da chamada a Central publica no SQS `chamadas-encerradas`, e a **Auditoria** (Rails) faz upsert no DynamoDB `chamadas`. Internamente (fora do desenho) a Central autoriza cada chamada no **serviço de Ramal** (Java) e guarda o próprio estado no RDS. Tudo sobe em ECS no MiniStack (`localhost:4566`) via Terraform.

## Onde está cada coisa

| Pasta / arquivo | O quê |
|---|---|
| `SUBIR.md` | passo a passo Linux e Windows + os cenários de falha F1–F8 |
| `infra-terraform/` | Terraform (VPC, ECS, SQS, DynamoDB, RDS com 2 databases, IAM, Cloud Map, ALB emulado, nós de mídia em `media.tf`, botões de falha em `demo.tf`) + `docker-compose.yml` do MiniStack |
| `audio-relay/` | nó de mídia (C#): relay RTP com várias sessões, API de controle e heartbeat |
| `CentralVoip/` | Central (C#/.NET 10), com os 3 patches de `central-patch/` aplicados |
| `central-patch/` | patches da Central sobre o `CentralVoip-main.zip`: ramal, áudio, nós de mídia |
| `auditoria-voip/` | Auditoria (Rails), com `auditoria-patch/dynamodb.patch` aplicado |
| `ramal-service/` | serviço de Ramal (Java 21 / Spring Boot 3.5) |
| `demo/` | scripts dos cenários de falha (`f1.sh` … `f8.sh`, `estado.sh`, `restaurar.sh`, `todos.sh`) |
| `VALIDACAO.md` | o que foi testado, correções e limitações |

## Regras

- **Nunca** rode nada contra a AWS real: `use_ministack = true` sempre, e nenhuma credencial AWS de verdade.
- Mudanças na Central e na Auditoria: proponha e espere o usuário aprovar. Depois de aprovadas, regenere o patch correspondente (`central-patch/media-nodes.patch` / `auditoria-patch/dynamodb.patch`) e confira que zip original + patches == pasta.
- Em `infra-terraform/`, `audio-relay/`, `ramal-service/` e `demo/` pode corrigir à vontade; explique cada correção no `VALIDACAO.md`.
- Não comite nem envie nada para o GitHub sem o usuário pedir.
- **Não pare o container `ministack`** (`docker stop`): ele derruba as tasks e o Postgres do RDS e o estado não volta inteiro. Para simular broker fora, use `docker network disconnect` (ver `demo/f6.sh`). Se parar, recrie do zero (ver `SUBIR.md`, Problemas comuns).
- Ambiente provável do usuário: Windows + Docker Desktop + PowerShell, ou WSL. Adapte os comandos (`SUBIR.md` tem os dois).

## Validar rapidamente

```bash
cd infra-terraform && docker compose up -d && terraform apply      # 116 recursos, ~1,5 min
cd .. && ./demo/estado.sh                                             # 7 serviços, 2 nós com heartbeat
SIP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $(docker ps --format '{{.Names}}' | grep -E 'central-sip$'))
docker run --rm --network sip-local -v "$PWD/audio-relay/scripts:/s:ro" python:3.12-alpine python /s/teste_sip_audio.py $SIP
./demo/todos.sh                                                       # F1–F8, placar no fim
```

Testes unitários (sem .NET local, no container do SDK): Central 23, nó de mídia 13, Auditoria 24 specs (contra o MiniStack).
