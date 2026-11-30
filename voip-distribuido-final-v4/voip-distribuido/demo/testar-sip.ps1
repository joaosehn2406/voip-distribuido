<#
.SYNOPSIS
  Testa SIP e audio RTP dos dois nos de midia sem instalar um softphone.
.EXAMPLE
  .\demo\testar-sip.ps1
#>
param()

$ErrorActionPreference = 'Stop'
$raiz = Split-Path -Parent $PSScriptRoot
$scripts = Join-Path $raiz 'audio-relay\scripts'

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Error 'Docker nao encontrado no PATH. Instale/inicie Docker Desktop.'
    exit 2
}

$central = @(docker ps --format '{{.Names}}' | Where-Object { $_ -match '^ministack-ecs-.*-central-sip$' })
if ($LASTEXITCODE -ne 0 -or $central.Count -ne 1) {
    Write-Error 'Esperava uma central-sip ativa. Rode docker compose up -d --build e confira os logs do terraform.'
    exit 2
}

$ip = docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $central[0]
if ($LASTEXITCODE -ne 0 -or -not $ip -or $ip -eq '<no value>') {
    Write-Error 'Nao foi possivel obter o IP da central-sip na rede sip-local.'
    exit 2
}

Write-Host "Testando SIP e RTP pela central-sip ($ip)..."
& docker run --rm --network sip-local --mount "type=bind,source=$scripts,target=/s,readonly" python:3.12-alpine python /s/teste_sip_audio.py $ip
exit $LASTEXITCODE
