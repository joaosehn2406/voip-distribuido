# Tutorial de execução e testes no Windows (V4.4)

Este guia parte da pasta `voip-distribuido` extraída do `voip-distribuido-final-v4.4.zip`. Todos os comandos abaixo são para **PowerShell**. O sistema roda em containers Linux pelo Docker Desktop. O MicroSIP roda no Windows; ele não é necessário para o teste automático de SIP e áudio.

## 1. O que instalar

| Programa | Para quê | Onde obter |
|---|---|---|
| WSL 2 | Fornecer o ambiente Linux usado pelo Docker Desktop | [Instalação oficial do WSL](https://learn.microsoft.com/windows/wsl/install/) |
| Docker Desktop com backend WSL 2 e containers Linux | Compilar e subir a aplicação, MiniStack e Terraform | [Instalação oficial do Docker Desktop para Windows](https://docs.docker.com/desktop/setup/install/windows-install/) |
| Git for Windows (inclui Git Bash) | Interpretar os roteiros `demo/*.sh` chamados por `demo/executar.ps1` | [Instalação oficial do Git para Windows](https://git-scm.com/install/windows) |
| AWS CLI v2 | Consultas ao MiniStack e cenários F1–F8 | [Instalação oficial da AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) |
| MicroSIP | Teste manual de uma chamada no Windows | [Download oficial do MicroSIP](https://www.microsip.org/downloads) |

Tenha pelo menos **8 GB de RAM** disponíveis ao Docker. Ative a virtualização do processador, se o instalador pedir. O Docker Desktop precisa estar aberto, com **Linux containers** selecionado. Após instalar Git e AWS CLI, feche e reabra o PowerShell para atualizar o `PATH`.

### Instalar o WSL 2 antes de abrir o Docker

Se o Docker Desktop mostrar **“WSL not installed”**, feche o Docker, abra o PowerShell com **Executar como administrador** e rode:

```powershell
wsl --install
```

Reinicie o Windows ao terminar, mesmo que o instalador não abra o Docker automaticamente. Ao iniciar o Ubuntu pela primeira vez, conclua a criação do usuário Linux se solicitado. O projeto continua sendo executado pelo PowerShell no Windows; você não precisa copiar o ZIP para o Ubuntu. Confirme a instalação:

```powershell
wsl --version
wsl --status
```

Depois abra o Docker Desktop novamente e aguarde aparecer **Engine running**. Se `wsl --install` falhar ou ficar preso no download, registre a mensagem exibida antes de tentar outro procedimento; a [documentação da Microsoft](https://learn.microsoft.com/windows/wsl/install/) descreve as opções de instalação e atualização.

Não é preciso instalar .NET, Java, Ruby, Python nem Terraform no Windows para usar este roteiro. O Docker compila os serviços e executa Terraform e Python nos containers. O projeto usa AWS emulada pelo MiniStack e credenciais locais `test`; não configure uma conta AWS real.

## 2. Extrair e conferir

Extraia o ZIP em uma pasta simples, por exemplo `C:\voip\voip-distribuido`. No PowerShell:

```powershell
cd C:\voip\voip-distribuido
docker --version
docker compose version
docker info
aws --version
.\demo\executar.ps1 -Verificar
```

`docker info` deve responder sem erro, e `-Verificar` deve informar que encontrou Docker, AWS CLI e que a sintaxe Bash dos roteiros está correta. Se a política de execução impedir o `.ps1`, invoque-o neste processo com:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\demo\executar.ps1 -Verificar
```

Faça o mesmo com os outros `.ps1` se necessário. Mantenha os arquivos `.sh` com finais de linha **LF**; o ZIP já os entrega assim. Extraia o ZIP normalmente, sem ferramentas que convertam o conteúdo para CRLF.

## 3. Subir a aplicação

Na raiz `voip-distribuido`:

```powershell
docker compose up -d --build
docker compose logs -f terraform
```

O primeiro comando constrói quatro imagens, inicia o MiniStack e aplica a infraestrutura Terraform. A primeira execução pode demorar vários minutos. O log do Terraform deve terminar com `== pronto: 7 serviços ECS no ar`. Saia do acompanhamento de logs com **Ctrl+C**; isso não para os containers.

Confira o estado:

```powershell
docker compose ps -a
docker ps --format "{{.Names}}"
.\demo\executar.ps1 estado
```

Os microsserviços do ECS aparecem como containers `ministack-ecs-...`. Em `docker compose ps -a`, os quatro serviços `*-image` e o serviço `terraform` terminam com **Exited (0)**; isso é esperado, pois são tarefas de build e inicialização. O MiniStack deve estar `healthy`. O comando `estado` mostra Central, Ramal, nós de mídia, filas e Auditoria. Se a primeira inicialização falhar, veja `docker compose logs terraform` e `docker ps -a` antes de repetir o comando de subida.

## 4. Teste completo sem softphone

Execute:

```powershell
.\demo\testar-sip.ps1
```

Esse script inicia um container Python temporário dentro da rede `sip-local`, encontra a `central-sip` e testa duas chamadas SIP simultâneas. Ele verifica o encaminhamento pelo nó com mais portas livres, o SDP, **50 pacotes RTP em cada direção** e a liberação das sessões após o BYE. O resultado esperado é `RESULTADO: tudo certo`, com código de saída zero. Este é o teste mais direto para comprovar SIP e áudio mesmo sem MicroSIP.

Para consultar os eventos gravados pela Auditoria:

```powershell
$env:AWS_ACCESS_KEY_ID = 'test'
$env:AWS_SECRET_ACCESS_KEY = 'test'
$env:AWS_DEFAULT_REGION = 'us-east-1'
aws --endpoint-url http://localhost:4566 dynamodb scan --table-name chamadas --query 'Items[].[call_id.S,caller.S,callee.S,status.S]' --output table
```

As chamadas encerradas pelo teste devem aparecer na tabela `chamadas`. As credenciais acima servem somente para o MiniStack local. O roteiro `estado` também resume filas e Auditoria.

## 5. Teste manual com MicroSIP

O teste real com dois MicroSIP portáteis no mesmo Windows foi validado com áudio nos dois sentidos. Siga [MICROSIP-WINDOWS.md](MICROSIP-WINDOWS.md): ele inclui a subida em rede host, as pontes UDP necessárias neste Docker Desktop, as contas 1001/1002 na porta SIP 5070 e a verificação da Auditoria.


## 6. Cenários da defesa no PowerShell

Os roteiros completos ficam em `demo/*.sh`. O lançador `demo/executar.ps1` os chama pelo Git Bash mantendo os comandos no PowerShell. Rode sempre da raiz `voip-distribuido` com Docker Desktop ativo e AWS CLI no `PATH`:

O arquivo `CentralVoip/scripts/demo.ps1` pertence ao Compose isolado da Central (`CentralVoip/docker-compose.yml`). Para o sistema completo deste ZIP, use `demo/executar.ps1`.

```powershell
.\demo\executar.ps1 estado
.\demo\executar.ps1 f1
.\demo\executar.ps1 f1 midia
.\demo\executar.ps1 f2
.\demo\executar.ps1 f3
.\demo\executar.ps1 f4
.\demo\executar.ps1 f5
.\demo\executar.ps1 f5 no
.\demo\executar.ps1 f6 30
.\demo\executar.ps1 f7
.\demo\executar.ps1 f7 midia
.\demo\executar.ps1 f8 30
.\demo\executar.ps1 t01
.\demo\executar.ps1 escala-ramal
```

Para apresentar um roteiro passo a passo, use `-Pausar`, por exemplo `.\demo\executar.ps1 f1 -Pausar`. Para executar todos os 13 roteiros em sequência, use `.\demo\executar.ps1 todos` e reserve pelo menos 30 minutos no Windows. Cada roteiro mostra `✔/✘` e termina com `RESULTADO: comportamento esperado` se suas verificações passarem. Os significados e resultados esperados de F1–F8 estão detalhados em `SUBIR.md` e na apresentação do trabalho.

Se um roteiro for interrompido, restaure o ambiente:

```powershell
.\demo\executar.ps1 restaurar
```

Para esvaziar também a fila de mensagens inválidas após F4: `.\demo\executar.ps1 restaurar -LimparDlq`. O cenário F6 retira o MiniStack **da rede** por um período e o reconecta. A V4.2 recupera o IP original caso uma tarefa ECS o ocupe durante a queda; isso também restaura a porta `localhost:4566` no Docker Desktop. Se a reconexão falhar, o roteiro termina sem esperar todas as verificações restantes. Não pare o container `ministack` para simular essa falha, pois o ambiente emulado pode perder estado.

## 7. Encerrar

Depois de salvar evidências dos testes, pare os containers:

```powershell
docker compose down
```

Se quiser **apagar também os dados locais** do MiniStack e a infraestrutura, use o procedimento de destruição em `SUBIR.md`. `docker compose down -v` apaga o volume e não deve ser usado antes de terminar os testes.

O MiniStack emulado pode não restaurar corretamente todas as tasks e dados depois de uma parada completa. Se for continuar a demonstração no mesmo dia, deixe os containers ativos. Se precisar recomeçar após desligar a máquina, consulte o procedimento de recuperação em `SUBIR.md`.

## O que foi validado nesta V4.4

Em 25/11/2026, a V4.1 foi executada no Windows com PowerShell 5.1 e Docker Desktop (Engine 29.9.3): `docker compose up -d --build` terminou com `== pronto`, `testar-sip.ps1` terminou com `RESULTADO: tudo certo`, `estado` mostrou os eventos na Auditoria e os 13 roteiros (`F1`–`F8`, variantes, `T01` e escala) terminaram individualmente com `RESULTADO: comportamento esperado`. A V4.1 também normalizou a saída CRLF da AWS CLI e guardou os providers do Terraform em um volume Linux para evitar timeout ao iniciá-los a partir da pasta Windows.

Na execução posterior do F6, uma réplica do Ramal recebeu o IP do MiniStack durante os 30 segundos de desconexão. A reconexão manual ao IP original restaurou o acesso HTTP no Windows e na rede interna; os 3 eventos pendentes foram publicados, chegaram à Auditoria, foram consumidos uma vez pelo Ramal, e as 3 liberações pendentes terminaram. A V4.2 corrige os roteiros `f6.sh` e `restaurar.sh` para tratar essa disputa de IP. A correção foi validada por sintaxe Bash e pela recuperação dos dados da execução anterior; um novo F6 completo ainda não foi repetido.

Na V4.3, a configuração de `internal_alb.tf` usa chaves estáticas para o balanceador interno. Depois de um reinício do Docker Desktop, o estado local do Terraform havia perdido as entradas do RDS e do ALB, embora o MiniStack ainda os mantivesse. Eles foram importados ao estado, e `docker compose up -d` com `LAN_IP=192.168.1.24` terminou com `== pronto`: `central-sip`, `media-1` e `media-2` ficaram em rede `host`, ambos os nós anunciaram o IP da LAN, e a Central SIP respondeu `SIP/2.0 200 OK` por UDP no Windows. Naquele momento, o teste manual com dois MicroSIP ainda estava pendente.

Na V4.4, duas cópias portáteis do MicroSIP registraram 1001 e 1002 pela ponte SIP na porta 5070. A chamada tocou, foi atendida e teve áudio nos dois sentidos pelas portas RTP publicadas. Depois do desligamento, a Central registrou completed/answered, liberou os dois ramais e as portas do media-1, e a Auditoria gravou a duração de 223 segundos. O procedimento está em MICROSIP-WINDOWS.md.