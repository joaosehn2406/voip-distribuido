# Reiniciar o notebook e voltar ao teste MicroSIP

Use este roteiro na pasta já testada: C:\Users\estagiario.ti\Downloads\voip-distribuido-final-v4\voip-distribuido. Ele foi preparado após uma chamada real entre 1001 e 1002 com áudio nos dois sentidos. O MiniStack pode restaurar recursos parcialmente depois de reiniciar o Docker; por isso confira cada etapa.

## Antes de reiniciar agora

1. Desligue qualquer chamada nos dois MicroSIP. Confirme que ambos voltaram à tela de discagem.
2. Feche pc1 e pc2 por completo, inclusive os ícones na área de notificação do Windows.
3. Salve as evidências que quiser guardar. Não execute docker compose down -v nem terraform destroy: esses comandos apagam o estado local. Também não precisa executar docker compose down.
4. Reinicie o Windows normalmente.

## Depois que o Windows voltar

1. Abra o Docker Desktop e aguarde aparecer Engine running.
2. Abra um PowerShell normal e entre na pasta exata do projeto:

```powershell
cd 'C:\Users\estagiario.ti\Downloads\voip-distribuido-final-v4\voip-distribuido'
```

3. Rode ipconfig e confirme o IPv4 do Wi-Fi. No teste foi 192.168.1.24. Se mudou, substitua esse IP em todos os comandos abaixo e nos campos Servidor SIP e Domínio de pc1/pc2.
4. Na mesma janela PowerShell, defina o IP e suba o projeto:

Execute **uma linha por vez**, pressionando Enter após cada uma:

```powershell
$env:LAN_IP = '192.168.1.24'
docker compose up -d
docker compose logs --tail 35 terraform
```

Espere a linha `== pronto`. O contêiner `terraform` aparecer como `Exited (0)` depois de concluir é normal. Se ainda estiver em execução, acompanhe com `docker compose logs -f terraform` e use Ctrl+C depois de `== pronto`.
5. Confirme os serviços SIP e de áudio:

```powershell
docker ps --format '{{.Names}} {{.Status}}' | Select-String 'central-sip|media-1|media-2|ramal|ministack'
```

6. Antes de abrir o MicroSIP, recrie as pontes UDP com o IP atual:

```powershell
.\demo\pontes-microsip.ps1 -LanIP $env:LAN_IP -Recriar
```

Confirme que `voip-sip-bridge` e `voip-rtp-bridge` foram iniciados. Aguarde também a Central SIP aparecer na lista do passo 5; os contêineres do MiniStack podem levar alguns minutos para terminar de subir depois do Terraform. Se a rede `sip-local` não existir, volte ao passo 4. Nunca use `-Recriar` durante uma chamada.
7. Abra somente as cópias portáteis que serão usadas. Ambos devem mostrar Online. Nas duas contas, Servidor SIP e Domínio devem apontar para 192.168.1.24:5070; cada cópia deve ter um usuário/login diferente (1001 e 1002), UDP, senha vazia, ICE desligado. Confira o usuário na conta: na pasta `Desktop\Teste 123` observada em 25/11, a pasta `pc1` continha o usuário 1002 e a pasta `pc2` continha o usuário 1001.
8. Ligue 1001 → 1002, atenda no pc2, teste áudio nos dois sentidos e desligue. Para evitar microfonia, use fones de ouvido.

### Se os dois MicroSIP mostrarem `Request Timeout`

Espere um pouco e confira de novo: no reinício de 25/11, os serviços ainda estavam subindo quando o MicroSIP tentou se registrar; os dois passaram a `Online` sem alteração nas contas. Se o timeout persistir após a Central SIP e as duas pontes aparecerem em `docker ps`, feche os dois MicroSIP completamente e abra-os de novo. Confira se Servidor SIP e Domínio continuam em `192.168.1.24:5070` (ou no IPv4 atual do notebook). Não recrie as pontes com os MicroSIP abertos.

### Se a chamada mostrar `Call failed: Forbidden`

Verifique se não ficou aberto o MicroSIP instalado no Windows além das cópias portáteis. Em 25/11, a instalação em `AppData\Local\MicroSIP` estava registrada como `1001` diretamente em `192.168.1.24:5060`. Ela substituiu o registro do `1001` portátil em `5070`, e a Central recusou a ligação. Feche a instalação extra pelo ícone na área de notificação. Depois feche e reabra a cópia portátil que usa `1001`, espere `Online` e ligue de novo. Cada ramal deve estar ativo em apenas uma instância. As pastas `pc1` e `pc2` podem ter nomes trocados; confira o campo **Usuário** em cada conta.

## Se o Terraform disser AlreadyExists

Depois de um reinício anterior, o MiniStack ainda tinha o RDS e o ALB, mas o arquivo local de estado do Terraform havia perdido as entradas. Não apague volumes para corrigir isso. Confira primeiro se os recursos já estão no estado:

```powershell
docker compose run --rm --no-deps terraform state list
```

Se aws_db_instance.main estiver ausente e o erro for DBInstanceAlreadyExists para voip-local-postgres, importe:

```powershell
docker compose run --rm --no-deps terraform import -var "lan_ip=$env:LAN_IP" aws_db_instance.main voip-local-postgres
```

Se aws_lb.internal["ramal"] estiver ausente e o erro disser que voip-local-ramal já existe, obtenha o ARN e importe:

```powershell
$env:AWS_ACCESS_KEY_ID = 'test'
$env:AWS_SECRET_ACCESS_KEY = 'test'
$env:AWS_DEFAULT_REGION = 'us-east-1'
$albArn = aws --endpoint-url http://localhost:4566 elbv2 describe-load-balancers --names voip-local-ramal --query 'LoadBalancers[0].LoadBalancerArn' --output text
docker compose run --rm --no-deps terraform import -var "lan_ip=$env:LAN_IP" 'aws_lb.internal["ramal"]' $albArn
```

Depois rode docker compose up -d novamente e espere == pronto. Importe somente o recurso que está ausente no state list; não repita a importação se ele já aparecer lá.

## Encerrar depois do teste

Desligue a chamada e feche pc1/pc2. As pontes podem ficar ligadas até o próximo reinício. Para removê-las manualmente depois da apresentação:

```powershell
.\demo\pontes-microsip.ps1 -Parar
```

O guia detalhado das contas e das portas está em MICROSIP-WINDOWS.md.
