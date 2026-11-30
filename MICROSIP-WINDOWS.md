# MicroSIP em um único Windows (V4.4)

Procedimento validado em 25/11/2026 com Docker Desktop, dois MicroSIP portáteis, chamada atendida e áudio nos dois sentidos.

## Antes de abrir os softphones

1. No Docker Desktop, ative Settings → Resources → Network → Enable host networking. Salve as evidências antes do reinício.
2. Confirme o IPv4 do Wi-Fi com ipconfig. No teste foi 192.168.1.24; substitua se mudar.
3. Na raiz voip-distribuido, no PowerShell:

    $env:LAN_IP = '192.168.1.24'
    docker compose up -d
    docker compose logs -f terraform

Espere a linha == pronto. Ctrl+C apenas sai da visualização dos logs.
4. Inicie as pontes UDP, ainda na raiz do projeto:

    .\demo\pontes-microsip.ps1 -LanIP 192.168.1.24

A ponte SIP publica a porta 5070 e encaminha à Central. A ponte RTP publica 11000–11039 e 11100–11139, encaminha aos nós de mídia e reescreve o SDP para essas portas. Neste Docker Desktop, o UDP direto em host permitia receber REGISTER/RTP, mas o retorno aos softphones falhava; as portas publicadas funcionaram.

## Contas

Use duas cópias do ZIP portátil do MicroSIP, cada uma extraída numa pasta diferente. Cada cópia mantém sua própria configuração.

| Campo | pc1 | pc2 |
|---|---|---|
| Nome da conta | pc1 | pc2 |
| Servidor SIP | 192.168.1.24:5070 | 192.168.1.24:5070 |
| Domínio | 192.168.1.24:5070 | 192.168.1.24:5070 |
| Usuário e Login | 1001 | 1002 |
| Senha e Proxy | vazios | vazios |
| Transporte | UDP | UDP |
| Criptografia de mídia | Desativado | Desativado |
| ICE, STUN, reescrita de IP | desligados | desligados |

A porta SIP local pode ficar automática (sourcePort=0): foi assim no teste. Se preferir fixá-la, use 5062 no pc1 e 5064 no pc2. A porta local não é a porta 5070 do servidor.

Se as pontes forem recriadas ou a Central SIP reiniciar, feche completamente os dois MicroSIP, inclusive pelo ícone ao lado do relógio, e abra novamente. Confirme que ambos mostram Online antes de ligar.

## Chamada e evidência

1. No pc1, disque 1002 e clique Chamar. Atenda no pc2.
2. Teste voz nos dois sentidos. Para evitar microfonia no mesmo PC, use fones de ouvido.
3. Desligue em um dos lados. A chamada deve terminar como completed/answered; os ramais voltam a available e o nó de mídia recupera as portas.
4. Consulte a Auditoria com as credenciais locais test:

    $env:AWS_ACCESS_KEY_ID = 'test'
    $env:AWS_SECRET_ACCESS_KEY = 'test'
    $env:AWS_DEFAULT_REGION = 'us-east-1'
    aws --endpoint-url http://localhost:4566 dynamodb scan --table-name chamadas --query 'Items[].[call_id.S,caller.S,callee.S,status.S,duration_seconds.N]' --output table

No ensaio validado, a Auditoria registrou a ligação como answered com duração de 223 segundos.

Não recrie as pontes durante uma chamada. O comando de início mantém as pontes se já estiverem rodando. Para substituí-las antes de abrir os MicroSIP, use -Recriar; depois feche e reabra os softphones. Ao terminar a apresentação, use .\demo\pontes-microsip.ps1 -Parar.

Este procedimento foi validado com os dois MicroSIP no mesmo Windows. Acesso a partir de outro computador pode exigir regras de firewall específicas da rede privada.
