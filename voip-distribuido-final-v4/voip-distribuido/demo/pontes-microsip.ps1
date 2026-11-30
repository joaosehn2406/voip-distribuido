param(
    [string]$LanIP,
    [switch]$Recriar,
    [switch]$Parar
)

$ErrorActionPreference = 'Stop'
$names = @('voip-sip-bridge', 'voip-rtp-bridge')

if ($Parar) {
    foreach ($name in $names) {
        if (docker ps -a --filter "name=^/$name$" --format '{{.Names}}') {
            docker rm -f $name | Out-Null
        }
    }
    Write-Host 'Pontes MicroSIP paradas.'
    exit 0
}

if (-not $LanIP) { throw 'Informe -LanIP com o IPv4 do Windows (ex.: 192.168.1.24).' }
$gateway = (docker network inspect sip-local --format '{{(index .IPAM.Config 0).Gateway}}').Trim()
if ($LASTEXITCODE -ne 0 -or -not $gateway) { throw 'Rede sip-local indisponível. Suba o projeto antes das pontes.' }

function Start-Bridge([string]$name, [string]$script, [string[]]$ports) {
    $running = docker ps --filter "name=^/$name$" --format '{{.Names}}'
    if ($running -eq $name -and -not $Recriar) {
        Write-Host "$name já está rodando; mantido para não interromper chamadas."
        return
    }
    if (docker ps -a --filter "name=^/$name$" --format '{{.Names}}') {
        docker rm -f $name | Out-Null
    }
    $path = Join-Path $PSScriptRoot $script
    $args = @('run', '-d', '--name', $name, '--network', 'sip-local',
              '-e', "VOIP_GATEWAY=$gateway", '-e', "VOIP_PUBLIC_IP=$LanIP")
    foreach ($port in $ports) { $args += @('-p', $port) }
    $args += @('-v', "${path}:/bridge.py:ro", 'python:3.12-alpine', 'python', '-u', '/bridge.py')
    & docker @args | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Falha ao iniciar $name" }
    Write-Host "$name iniciado."
}

Start-Bridge 'voip-sip-bridge' 'sip-udp-bridge.py' @('5070:5060/udp')
Start-Bridge 'voip-rtp-bridge' 'rtp-udp-bridge.py' @(
    '11000-11039:11000-11039/udp', '11100-11139:11100-11139/udp')
Write-Host "Servidor SIP para pc1/pc2: ${LanIP}:5070"
