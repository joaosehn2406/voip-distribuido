<#
.SYNOPSIS  Apoio à demonstração da Central (cenários F1-F8). Veja docs/DEMO.md.
.EXAMPLE   .\scripts\demo.ps1 happy
.EXAMPLE   .\scripts\demo.ps1 race        # F5: 100 chamadas simultâneas, 10 destinos
.EXAMPLE   .\scripts\demo.ps1 load -Count 30   # F8: carga para dividir entre réplicas
.EXAMPLE   .\scripts\demo.ps1 state       # estado dos bancos (calls / ramais / outbox)
#>
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('happy', 'call', 'race', 'load', 'state', 'duplicate', 'poison')]
    [string] $Scenario,
    [string] $BaseUrl = 'http://localhost:8080',
    [int] $Count = 30
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

function Invoke-Api($Method, $Path, $Body = $null) {
    $p = @{ Uri = "$BaseUrl$Path"; Method = $Method; ContentType = 'application/json'; UseBasicParsing = $true }
    if ($Body) { $p.Body = ($Body | ConvertTo-Json -Compress) }
    Invoke-RestMethod @p
}

function Invoke-Sql($sql) {
    docker compose exec -T central-db psql -U central -d central -c $sql
}

function Register-Extensions($numbers) {
    foreach ($n in $numbers) { Invoke-Api POST '/extensions' @{ number = "$n" } | Out-Null }
}

function Wait-CallStatus($callId, [string[]] $until, $timeoutSec = 20) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    do {
        $c = Invoke-Api GET "/calls/$callId"
        if ($until -contains $c.status) { return $c }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    throw "Chamada $callId não chegou a [$($until -join ',')] (última: $($c.status))"
}

function Send-ParallelCalls($pairs) {
    $client = [System.Net.Http.HttpClient]::new()
    $tasks = foreach ($p in $pairs) {
        $json = @{ caller = "$($p.Caller)"; callee = "$($p.Callee)" } | ConvertTo-Json -Compress
        $content = [System.Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, 'application/json')
        $client.PostAsync("$BaseUrl/calls", $content)
    }
    [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($tasks))
    $ids = foreach ($t in $tasks) {
        if ($t.Result.StatusCode -ne 'Accepted') { Write-Warning "HTTP $([int]$t.Result.StatusCode)"; continue }
        ($t.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json).callId
    }
    $client.Dispose()
    $ids
}

function Show-Summary($ids, $settleSec = 8) {
    Start-Sleep -Seconds $settleSec
    $rows = foreach ($id in $ids) { Invoke-Api GET "/calls/$id" }
    $rows | Group-Object status, failureReason | Select-Object Count, Name | Format-Table -AutoSize
}

switch ($Scenario) {
    'happy' {
        Register-Extensions 1001, 2001
        $id = (Invoke-Api POST '/calls' @{ caller = '1001'; callee = '2001' }).callId
        Write-Host "202 Accepted -> $id"
        (Wait-CallStatus $id 'ringing') | Format-List
        Invoke-Api POST "/calls/$id/answer" | Out-Null
        Start-Sleep -Seconds 3
        Invoke-Api POST "/calls/$id/hangup" | Out-Null
        (Invoke-Api GET "/calls/$id") | Format-List
        Write-Host 'Confira o evento publicado: .\scripts\demo.ps1 state'
    }
    'call' {
        Register-Extensions 1001, 2001
        $id = (Invoke-Api POST '/calls' @{ caller = '1001'; callee = '2001' }).callId
        Write-Host $id
        (Wait-CallStatus $id 'ringing', 'failed' 30) | Format-List
    }
    'race' {
        $callees = 2001..2010
        $callers = 1001..1100
        Register-Extensions ($callees + $callers)
        $pairs = foreach ($i in 0..99) { @{ Caller = $callers[$i]; Callee = $callees[$i % 10] } }
        $ids = Send-ParallelCalls $pairs
        Write-Host "$($ids.Count) chamadas aceitas (202). Resultado esperado: 10 ringing e 90 failed/callee_busy"
        Show-Summary $ids
        Invoke-Sql "SELECT callee, count(*) FILTER (WHERE status='ringing') AS tocando FROM calls WHERE callee::int BETWEEN 2001 AND 2010 GROUP BY callee ORDER BY callee;"
    }
    'load' {
        $n = $Count
        $a = 1001..(1000 + $n); $b = 2001..(2000 + $n)
        Register-Extensions ($a + $b)
        $pairs = foreach ($i in 0..($n - 1)) { @{ Caller = $a[$i]; Callee = $b[$i] } }
        $ids = Send-ParallelCalls $pairs
        Show-Summary $ids 5
        Write-Host "Divisão entre réplicas:"
        docker compose logs central | Select-String 'Sessão de mídia' | ForEach-Object { ($_ -split '\|')[0].Trim() } | Group-Object | Select-Object Count, Name | Format-Table -AutoSize
    }
    'state' {
        Invoke-Sql "SELECT status, coalesce(outcome,'-') AS outcome, coalesce(failure_reason,'-') AS motivo, count(*) FROM calls GROUP BY 1,2,3 ORDER BY 1,2,3;"
        Invoke-Sql "SELECT status, count(*) AS ramais FROM extensions GROUP BY 1;"
        Invoke-Sql "SELECT count(*) FILTER (WHERE published_at IS NULL) AS pendentes, count(*) FILTER (WHERE published_at IS NOT NULL) AS publicadas FROM outbox;"
    }
    'duplicate' {
        docker compose run --rm --no-deps --entrypoint sh sqs-setup -c 'U=$(aws sqs get-queue-url --queue-name call-completed --query QueueUrl --output text); B=$(cat /contracts/call.completed.v1.example.json); for i in 1 2 3 4 5; do aws sqs send-message --queue-url "$U" --message-body "$B" >/dev/null && echo "publicada $i"; done'
    }
    'poison' {
        docker compose run --rm --no-deps --entrypoint sh sqs-setup -c 'U=$(aws sqs get-queue-url --queue-name call-completed --query QueueUrl --output text); aws sqs send-message --queue-url "$U" --message-body "{\"invalido\":true}"'
    }
}
