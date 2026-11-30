# VoIP distribuído — trabalho final de Sistemas Distribuídos (FURB)

Telefonia de ramais no desenho do `image.png`. Softphones (MicroSIP, Linphone) falam SIP com a **Central**. O áudio passa pelos **nós de mídia** `media-1` e `media-2`, que publicam um heartbeat no DynamoDB, e a Central escolhe o nó com mais portas livres. Cada chamada encerrada vira **um** evento `call.completed`, publicado uma vez no tópico SNS `chamadas-encerradas` e entregue a **dois** serviços, cada um na sua fila: a **Auditoria** (grava no DynamoDB `chamadas`) e o **Ramal** (libera a sessão da chamada e soma estatísticas por ramal). Tudo sobe em ECS no MiniStack (AWS emulada, local) via Terraform, com **um** comando: `docker compose up -d --build`.

## Por onde começar

| Arquivo | Para quê |
|---|---|
| **`tutorial.md`** | comece aqui no **Windows**: instalação, subida no PowerShell, teste SIP/áudio, MicroSIP e cenários da defesa |
| **`SUBIR.md`** | passo a passo para subir no **Linux** e no **Windows** + roteiro dos cenários de falha **F1–F8** (como provocar, o que mostrar, o que esperar) |
| `demo/` | um script por cenário: `./demo/f1.sh` … `./demo/f8.sh`; no Windows, use `./demo/executar.ps1` pelo PowerShell |
| `VALIDACAO.md` | o que foi testado, correções feitas e limitações conhecidas |
| `infra-terraform/README.md` | detalhes da infra (serviços, dados, variáveis, `lan_ip`, botões de falha) |
| `docker-compose.yml` | o sistema inteiro: MiniStack + build das 4 imagens + Terraform |

## Pastas

| Pasta | O quê | Linguagem |
|---|---|---|
| `CentralVoip/` | Central: registrar/proxy SIP, saga da chamada, outbox | C# / .NET 10 |
| `audio-relay/` | nó de mídia (relay RTP, API de controle, heartbeat) | C# / .NET 10 |
| `auditoria-voip/` | Auditoria: consumer SQS e API de consulta | Ruby on Rails |
| `ramal-service/` | serviço de Ramal: cadastro e autorização das chamadas | Java 21 / Spring Boot |
| `infra-terraform/` | Terraform + `docker-compose.yml` do MiniStack | HCL |
| `central-patch/`, `auditoria-patch/` | as mudanças na Central e na Auditoria em forma de patch, para aplicar nos repositórios originais | |

O resumo é: Docker e `docker compose up -d --build` nesta pasta (builda as 4 imagens, sobe o MiniStack e roda o Terraform num container). AWS CLI para conferir e para os scripts de `demo/`; Terraform na máquina é opcional. Os detalhes estão no `SUBIR.md`. Nenhuma credencial da AWS real é usada.

> Extraiu no Windows e vai rodar os scripts no WSL ou no Git Bash? Se eles perderem a permissão de execução, use `bash demo/f1.sh` (ou rode `chmod +x demo/*.sh` antes).
