<#
.SYNOPSIS
  Executa os roteiros da aplicacao completa a partir do PowerShell no Windows.
.EXAMPLE
  .\demo\executar.ps1 estado
  .\demo\executar.ps1 f1 midia -Pausar
  .\demo\executar.ps1 todos
  .\demo\executar.ps1 -Verificar
#>
param(
    [Parameter(Position = 0)]
    [ValidateSet('estado', 'todos', 'restaurar', 'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 't01', 'escala-ramal')]
    [string] $Cenario,
    [Parameter(Position = 1)]
    [string] $Argumento,
    [switch] $Pausar,
    [switch] $Verificar,
    [switch] $LimparDlq
)

$ErrorActionPreference = 'Stop'

function Find-GitBash {
    $candidatos = @(
        "$env:ProgramFiles\Git\bin\bash.exe",
        "${env:ProgramFiles(x86)}\Git\bin\bash.exe"
    )
    foreach ($candidato in $candidatos) {
        if (Test-Path -LiteralPath $candidato -PathType Leaf) { return $candidato }
    }
    $cmd = Get-Command bash.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'Git Bash nao encontrado. Instale Git for Windows e abra um novo PowerShell.'
}

try { $bash = Find-GitBash }
catch { Write-Error $_; exit 2 }

# Bash e as ferramentas Unix sao usadas apenas como interpretador dos roteiros.
# Docker Desktop e AWS CLI continuam sendo executados no Windows.
if ($Verificar) {
    $falhas = 0
    foreach ($comando in @('docker', 'aws')) {
        if (Get-Command $comando -ErrorAction SilentlyContinue) {
            Write-Host "OK: $comando encontrado"
        } else {
            Write-Warning "$comando nao encontrado no PATH"
            $falhas++
        }
    }
    $sintaxeOk = $true
    foreach ($script in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.sh' -File) {
        & $bash -n $script.FullName
        if ($LASTEXITCODE -ne 0) { $sintaxeOk = $false }
    }
    if ($sintaxeOk) { Write-Host 'OK: sintaxe dos roteiros Bash' }
    else { Write-Warning 'Falha de sintaxe em um roteiro Bash'; $falhas++ }
    & $bash -c 'command -v docker >/dev/null && command -v aws >/dev/null'
    if ($LASTEXITCODE -eq 0) { Write-Host 'OK: Docker e AWS CLI visiveis no Git Bash' }
    else { Write-Warning 'Docker ou AWS CLI indisponivel no Git Bash'; $falhas++ }
    if ($falhas -gt 0) { exit 2 }
    if (-not $Cenario) { exit 0 }
}

if (-not $Cenario) {
    Write-Error 'Informe um cenario (estado, todos, f1...f8, t01, escala-ramal, restaurar) ou -Verificar.'
    exit 2
}

if ($LimparDlq) {
    if ($Cenario -ne 'restaurar' -or $Argumento) {
        Write-Error 'Use -LimparDlq somente com o cenario restaurar, sem outro argumento.'
        exit 2
    }
    $Argumento = '--limpar-dlq'
}

if ($Argumento) {
    $valido = switch ($Cenario) {
        'f1' { $Argumento -eq 'midia' }
        'f5' { $Argumento -eq 'no' }
        'f6' { $Argumento -match '^[1-9][0-9]{0,2}$' }
        'f7' { $Argumento -eq 'midia' }
        'f8' { $Argumento -match '^[1-9][0-9]{0,2}$' }
        'restaurar' { $Argumento -eq '--limpar-dlq' }
        default { $false }
    }
    if (-not $valido) {
        Write-Error "Argumento '$Argumento' nao valido para '$Cenario'. Consulte tutorial.md."
        exit 2
    }
}

$pausaAnterior = $env:DEMO_PAUSA
try {
    if ($Pausar) { $env:DEMO_PAUSA = '1' }
    $scriptPath = Join-Path $PSScriptRoot "$Cenario.sh"
    if ($Argumento) { & $bash $scriptPath $Argumento }
    else { & $bash $scriptPath }
    exit $LASTEXITCODE
} finally {
    $env:DEMO_PAUSA = $pausaAnterior
}
