<#
.SYNOPSIS
Generates a weekly plain-English AI Coach summary across all desks and sends it to Telegram.
#>
$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RootDir "desk_lib.ps1")

$desks = Get-Content -Path (Join-Path $RootDir "desks.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$summaryLines = @()

foreach ($d in $desks) {
    $cfg = Get-DeskConfig -RootDir $RootDir -ConfigPath $d.config
    $st = Get-DeskState -RootDir $RootDir -Config $cfg -StatePath $d.state
    $jPath = Join-Path $RootDir $d.journal
    $closed = @()
    if (Test-Path $jPath) {
        $closed = @(Import-Csv $jPath | Where-Object { $_.action -eq "PAPER_CLOSE" } | Select-Object -Last 15)
    }
    $wr = if ($st.closed_count -gt 0) { [math]::Round(($st.wins / $st.closed_count) * 100, 1) } else { 0 }
    $summaryLines += ("Desk: {0} | Cash: `${1:N2} | Realized PnL: `${2:N2} | Closed: {3} ({4}W/{5}L, {6}%)" -f `
        $d.name, $st.cash_usd, $st.realized_pnl, $st.closed_count, $st.wins, $st.losses, $wr)
    foreach ($c in $closed) {
        $summaryLines += ("  - {0} | PnL: `${1} | {2}" -f $c.question, $c.pnl_usd, $c.reason)
    }
}

$dataBlock = $summaryLines -join "`n"
$apiKey = if ($env:GEMINI_API_KEY) { $env:GEMINI_API_KEY.Trim() } else { "" }

if ([string]::IsNullOrWhiteSpace($apiKey)) {
    Send-TelegramAlert -Message ("Polymarket Weekly Review`n`n" + $dataBlock + "`n`nDashboard: https://adityad00.github.io/polymarket-paper-desk/")
    exit 0
}

$prompt = @"
You are a concise, beginner-friendly trading coach reviewing a 4-desk Polymarket paper-trading simulation.
Keep it under 12 lines in plain English (no jargon):
1) Which desk is leading and why
2) Any pattern in wins vs losses
3) One concrete suggestion for next week

Data:
$dataBlock
"@

$uri = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=$apiKey"
$payload = @{
    contents = @(@{ parts = @(@{ text = $prompt }) })
    generationConfig = @{
        temperature     = 0.2
        maxOutputTokens = 600
        thinkingConfig  = @{ thinkingBudget = 0 }
    }
} | ConvertTo-Json -Depth 6 -Compress

try {
    if ($IsLinux -or $IsMacOS) {
        $resp = (& curl -4 -sS -X POST $uri -H "Content-Type: application/json" --data-raw $payload 2>&1) -join "`n"
        $json = $resp | ConvertFrom-Json -ErrorAction Stop
    } else {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $json = Invoke-RestMethod -Uri $uri -Method Post -ContentType "application/json; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 20
    }
    if ($json.error) {
        throw "API error ($($json.error.code)): $($json.error.message)"
    }
    if (-not $json -or -not $json.candidates -or $json.candidates.Count -eq 0 -or -not $json.candidates[0].content.parts) {
        $fr = if ($json -and $json.candidates -and $json.candidates.Count -gt 0) { $json.candidates[0].finishReason } else { "none" }
        throw "Empty candidates (finishReason=$fr)"
    }
    $coachText = ([string]$json.candidates[0].content.parts[0].text).Trim()
    $msg = "Polymarket Weekly AI Coach`n`n$coachText`n`nDashboard: https://adityad00.github.io/polymarket-paper-desk/"
    Send-TelegramAlert -Message $msg
    Write-Output $msg
} catch {
    $errMsg = ($_.Exception.Message).Replace($apiKey, "***")
    Write-Warning "Weekly AI review failed: $errMsg"
    Send-TelegramAlert -Message ("Polymarket Weekly Review`n`n" + $dataBlock + "`n`nDashboard: https://adityad00.github.io/polymarket-paper-desk/")
}
