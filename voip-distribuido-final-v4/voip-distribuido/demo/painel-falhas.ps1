# Painel local para executar um roteiro de defesa por vez.
# Abrir com: powershell.exe -STA -ExecutionPolicy Bypass -File .\demo\painel-falhas.ps1
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$runner = Join-Path $PSScriptRoot 'executar.ps1'
if (-not (Test-Path -LiteralPath $runner)) { throw "Roteiro não encontrado: $runner" }

$scenarios = [ordered]@{
    'F1 — Falha na autorização' = @('f1')
    'F1 — Nós de mídia fora' = @('f1', 'midia')
    'F2 — Consumidor morre' = @('f2')
    'F3 — Evento duplicado' = @('f3')
    'F4 — Mensagem inválida / DLQ' = @('f4')
    'F5 — Concorrência de chamadas' = @('f5')
    'F5 — Concorrência no nó de mídia' = @('f5', 'no')
    'F6 — Broker fora por 30 s' = @('f6', '30')
    'F7 — Resposta tardia do Ramal' = @('f7')
    'F7 — Resposta tardia da mídia' = @('f7', 'midia')
    'F8 — Escala do consumidor' = @('f8', '30')
}

$form = New-Object Windows.Forms.Form
$form.Text = 'VoIP distribuído — painel de falhas'
$form.Size = New-Object Drawing.Size(900, 650)
$form.MinimumSize = New-Object Drawing.Size(750, 540)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [Drawing.Color]::FromArgb(9, 23, 56)
$form.ForeColor = [Drawing.Color]::White
$form.Font = New-Object Drawing.Font('Segoe UI', 11)

$title = New-Object Windows.Forms.Label
$title.Text = 'Teste uma falha por vez'
$title.Font = New-Object Drawing.Font('Segoe UI', 20, [Drawing.FontStyle]::Bold)
$title.Location = New-Object Drawing.Point(24, 20)
$title.Size = New-Object Drawing.Size(800, 45)
$form.Controls.Add($title)

$hint = New-Object Windows.Forms.Label
$hint.Text = 'Feche a chamada nos MicroSIP antes do teste. F4 deixa uma mensagem na DLQ como evidência.'
$hint.Location = New-Object Drawing.Point(27, 72)
$hint.Size = New-Object Drawing.Size(815, 55)
$hint.ForeColor = [Drawing.Color]::FromArgb(194, 213, 228)
$form.Controls.Add($hint)

$selector = New-Object Windows.Forms.ComboBox
$selector.DropDownStyle = 'DropDownList'
$selector.Location = New-Object Drawing.Point(27, 135)
$selector.Size = New-Object Drawing.Size(540, 34)
$selector.Anchor = 'Top,Left,Right'
foreach ($name in $scenarios.Keys) { [void]$selector.Items.Add($name) }
$selector.SelectedIndex = 0
$form.Controls.Add($selector)

function New-Button([string]$label, [int]$x, [int]$width, [Drawing.Color]$color) {
    $button = New-Object Windows.Forms.Button
    $button.Text = $label
    $button.Location = New-Object Drawing.Point($x, 133)
    $button.Size = New-Object Drawing.Size($width, 42)
    $button.BackColor = $color
    $button.ForeColor = [Drawing.Color]::White
    $button.FlatStyle = 'Flat'
    $button.FlatAppearance.BorderSize = 0
    $button.Anchor = 'Top,Right'
    $form.Controls.Add($button)
    return $button
}

$runButton = New-Button 'Executar' 590 110 ([Drawing.Color]::FromArgb(0, 115, 187))
$stateButton = New-Button 'Estado' 710 74 ([Drawing.Color]::FromArgb(36, 80, 104))
$restoreButton = New-Button 'Restaurar' 795 82 ([Drawing.Color]::FromArgb(36, 80, 104))

$status = New-Object Windows.Forms.Label
$status.Text = 'Pronto para executar.'
$status.Location = New-Object Drawing.Point(27, 195)
$status.Size = New-Object Drawing.Size(820, 30)
$status.Anchor = 'Top,Left,Right'
$form.Controls.Add($status)

$log = New-Object Windows.Forms.TextBox
$log.Multiline = $true
$log.ReadOnly = $true
$log.ScrollBars = 'Both'
$log.WordWrap = $false
$log.Font = New-Object Drawing.Font('Consolas', 10)
$log.BackColor = [Drawing.Color]::FromArgb(17, 30, 44)
$log.ForeColor = [Drawing.Color]::FromArgb(226, 238, 245)
$log.Location = New-Object Drawing.Point(27, 235)
$log.Size = New-Object Drawing.Size(850, 345)
$log.Anchor = 'Top,Bottom,Left,Right'
$form.Controls.Add($log)

$script:process = $null
$script:stdoutPath = $null
$script:stderrPath = $null
$script:lastOutLength = 0
$script:lastErrLength = 0
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 600

function Append-NewText([string]$path, [string]$which) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    try { $content = [IO.File]::ReadAllText($path) } catch { return }
    $oldLength = if ($which -eq 'out') { $script:lastOutLength } else { $script:lastErrLength }
    if ($content.Length -gt $oldLength) {
        $log.AppendText($content.Substring($oldLength))
        if ($which -eq 'out') { $script:lastOutLength = $content.Length } else { $script:lastErrLength = $content.Length }
    }
}

$timer.Add_Tick({
    Append-NewText $script:stdoutPath 'out'
    Append-NewText $script:stderrPath 'err'
    if ($script:process -and $script:process.HasExited) {
        $timer.Stop()
        Append-NewText $script:stdoutPath 'out'
        Append-NewText $script:stderrPath 'err'
        $code = $script:process.ExitCode
        $status.Text = if ($code -eq 0) { 'Concluído com sucesso. Pode escolher o próximo teste.' } else { "Terminou com erro (código $code). Confira o log e restaure antes de prosseguir." }
        $log.AppendText("`r`n=== FIM: código $code ===`r`n")
        $selector.Enabled = $true
        $runButton.Enabled = $true
        $stateButton.Enabled = $true
        $restoreButton.Enabled = $true
        $script:process.Dispose()
        $script:process = $null
    }
})

function Start-Scenario([string]$label, [string[]]$arguments) {
    if ($script:process -and -not $script:process.HasExited) { return }
    $selector.Enabled = $false
    $runButton.Enabled = $false
    $stateButton.Enabled = $false
    $restoreButton.Enabled = $false
    $status.Text = "Executando: $label. Aguarde terminar antes de iniciar outro."
    $log.Clear()
    $log.AppendText("=== $label ===`r`n")
    $id = [guid]::NewGuid().ToString('N')
    $script:stdoutPath = Join-Path $env:TEMP "voip-$id.out.log"
    $script:stderrPath = Join-Path $env:TEMP "voip-$id.err.log"
    $script:lastOutLength = 0
    $script:lastErrLength = 0
    $argumentLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $runner + '" ' + ($arguments -join ' ')
    try {
        $script:process = Start-Process -FilePath 'powershell.exe' -ArgumentList $argumentLine `
            -WorkingDirectory $projectRoot -RedirectStandardOutput $script:stdoutPath `
            -RedirectStandardError $script:stderrPath -WindowStyle Hidden -PassThru
        $timer.Start()
    } catch {
        $status.Text = "Não foi possível iniciar: $($_.Exception.Message)"
        $selector.Enabled = $true
        $runButton.Enabled = $true
        $stateButton.Enabled = $true
        $restoreButton.Enabled = $true
    }
}

$runButton.Add_Click({ Start-Scenario $selector.SelectedItem ([string[]]$scenarios[$selector.SelectedItem]) })
$stateButton.Add_Click({ Start-Scenario 'Estado do ambiente' @('estado') })
$restoreButton.Add_Click({ Start-Scenario 'Restaurar ambiente' @('restaurar') })
$form.Add_FormClosing({ param($sender, $e)
    if ($script:process -and -not $script:process.HasExited) {
        $e.Cancel = $true
        $status.Text = 'Aguarde o roteiro terminar. Fechar agora pode interromper a recuperação.'
    }
})

[void]$form.ShowDialog()
