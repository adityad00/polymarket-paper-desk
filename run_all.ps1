<#
.SYNOPSIS
Runs all configured simulation desks in desks.json and sends one combined Telegram leaderboard.
#>
param(
    [switch]$NotifyAlways
)

$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RootDir "desk_lib.ps1")

$desks = Get-Content -Path (Join-Path $RootDir "desks.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$sharedMarkets = Get-ActiveMarkets -Limit 100
$allEvents = @()
$leaderboard = @()

foreach ($d in $desks) {
    $res = & (Join-Path $RootDir "run_desk.ps1") `
        -DeskName $d.name `
        -ConfigPath $d.config `
        -StatePath $d.state `
        -JournalPath $d.journal `
        -SharedMarkets $sharedMarkets `
        -SkipTelegram

    if ($res.events) { $allEvents += $res.events }
    $s = $res.state
    $wr = if ($s.closed_count -gt 0) { [math]::Round(($s.wins / $s.closed_count) * 100, 0) } else { 0 }
    $leaderboard += ("- {0}: PnL `${1:N2} | Cash `${2:N2} | {3}W/{4}L ({5}%)" -f `
        $d.name, $s.realized_pnl, $s.cash_usd, $s.wins, $s.losses, $wr)
}

if ($allEvents.Count -gt 0 -or $NotifyAlways) {
    $lines = @("Polymarket Multi-Desk Report", "")
    $lines += "Leaderboard:"
    $lines += $leaderboard
    if ($allEvents.Count -gt 0) {
        $lines += ""
        $lines += "New Activity:"
        $lines += $allEvents
    }
    $lines += ""
    $lines += "Dashboard: https://adityad00.github.io/polymarket-paper-desk/"
    Send-TelegramAlert -Message ($lines -join "`n")
}
