<#
.SYNOPSIS
Prints a performance summary of the Polymarket Paper-Trading Desk.
#>
$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RootDir "desk_lib.ps1")

$config = Get-DeskConfig -RootDir $RootDir
$state = Get-DeskState -RootDir $RootDir -Config $config
$journalPath = Join-Path $RootDir "journal.csv"

Write-Output "=== Paper-Trading Desk Report ==="
Write-Output ("Virtual Starting Cash : `${0:N2}" -f $config.starting_cash_usd)
Write-Output ("Current Free Cash     : `${0:N2}" -f $state.cash_usd)
Write-Output ("Open Positions        : {0} / {1}" -f $state.open_positions.Count, $config.max_open_positions)
Write-Output ("Closed Trades         : {0} (Wins: {1}, Losses: {2})" -f $state.closed_count, $state.wins, $state.losses)
Write-Output ("Realized PnL          : `${0:N2}" -f $state.realized_pnl)

if ($state.closed_count -gt 0) {
    $winRate = ($state.wins / $state.closed_count) * 100.0
    $expectancy = $state.realized_pnl / $state.closed_count
    Write-Output ("Win Rate              : {0:N1}%" -f $winRate)
    Write-Output ("Expectancy / Trade    : `${0:N3}" -f $expectancy)
}

$ready = ($state.closed_count -ge 30 -and $state.realized_pnl -gt 0)
Write-Output ("Live Graduation Gate  : {0} (Need >= 30 closed trades with positive realized PnL)" -f $(if ($ready) { "PASS" } else { "NOT YET" }))

if ($state.open_positions.Count -gt 0) {
    Write-Output "`n--- Open Paper Positions ---"
    foreach ($p in $state.open_positions) {
        Write-Output ("- [{0}] {1} | Entry: {2:N3} | Target: {3:N3} | Stop: {4:N3} | Size: `${5:N2}" -f `
            $p.strategy, $p.question, $p.entry_price, $p.target_price, $p.stop_price, $p.cost_usd)
    }
}

if (Test-Path $journalPath) {
    $rows = Import-Csv $journalPath
    Write-Output ("`nJournal entries logged: {0} (file: journal.csv)" -f $rows.Count)
}
