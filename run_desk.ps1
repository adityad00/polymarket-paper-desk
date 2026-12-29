<#
.SYNOPSIS
Runs one scan, mark-to-market settlement, and paper-trade cycle for a single desk.
#>
param(
    [string]$DeskName = "Polymarket Paper-Trading Desk",
    [string]$ConfigPath = "config.json",
    [string]$StatePath = "state.json",
    [string]$JournalPath = "journal.csv",
    [object[]]$SharedMarkets = $null,
    [switch]$LogSkips,
    [switch]$NotifyAlways,
    [switch]$SkipTelegram
)

$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RootDir "desk_lib.ps1")

$config = Get-DeskConfig -RootDir $RootDir -ConfigPath $ConfigPath
$state = Get-DeskState -RootDir $RootDir -Config $config -StatePath $StatePath
$alertLines = @()

Write-Host "=== $DeskName ==="
Write-Host ("UTC Time: {0} | Cash: `${1:N2} | Open: {2}/{3} | Daily PnL: `${4:N2}" -f `
    (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd HH:mm"),
    $state.cash_usd, $state.open_positions.Count, $config.max_open_positions, $state.daily_pnl)

# 1. Settle / evaluate open positions
$remainingPositions = @()
foreach ($pos in $state.open_positions) {
    try {
        $mkt = Get-MarketById -MarketId $pos.market_id
        $book = Get-OrderBookSummary -TokenId $pos.token_id
        $currentBid = if ($book) { $book.best_bid } else { [double]$mkt.bestBid }

        $exitReason = $null
        $exitPrice = $currentBid
        $feePct = 0.0

        $maxHoldHrs = if ($config.spread_capture.max_hold_hours) { [double]$config.spread_capture.max_hold_hours } else { 72.0 }
        $heldHrs = if ($pos.opened_utc) { ((Get-Date).ToUniversalTime() - ([datetime]$pos.opened_utc).ToUniversalTime()).TotalHours } else { 0.0 }

        if ($mkt.closed -eq $true) {
            $prices = $mkt.outcomePrices | ConvertFrom-Json
            $exitPrice = [double]$prices[0]
            $exitReason = "MARKET_RESOLVED"
        } elseif ($currentBid -ge [double]$pos.target_price) {
            $exitPrice = [double]$pos.target_price
            $exitReason = "TARGET_HIT"
            $feePct = 0.0
        } elseif ($currentBid -le [double]$pos.stop_price) {
            $exitPrice = $currentBid
            $exitReason = "STOP_LOSS"
            $feePct = 0.005
        } elseif ($pos.strategy -eq "spread_capture" -and $heldHrs -ge $maxHoldHrs) {
            $exitPrice = $currentBid
            $exitReason = "TIME_STOP_72H"
            $feePct = 0.005
        }

        if ($exitReason) {
            $grossProceeds = [double]$pos.shares * $exitPrice
            $exitFee = $grossProceeds * $feePct
            $netProceeds = $grossProceeds - $exitFee
            $pnl = $netProceeds - [double]$pos.cost_usd

            $state.cash_usd = [math]::Round($state.cash_usd + $netProceeds, 4)
            $state.realized_pnl = [math]::Round($state.realized_pnl + $pnl, 4)
            $state.daily_pnl = [math]::Round($state.daily_pnl + $pnl, 4)
            $state.closed_count++
            if ($pnl -ge 0) { $state.wins++ } else { $state.losses++ }

            Write-JournalRow -RootDir $RootDir -Action "PAPER_CLOSE" -Strategy $pos.strategy `
                -MarketId $pos.market_id -Question $pos.question -Price $exitPrice `
                -SizeUsd $netProceeds -Shares $pos.shares -FeeUsd $exitFee -PnlUsd $pnl -Reason $exitReason -JournalPath $JournalPath

            $line = ("[{0}] CLOSE {1} | PnL: `${2:N2} ({3})" -f $DeskName, $pos.question, $pnl, $exitReason)
            Write-Host "  $line"
            $alertLines += $line
        } else {
            $remainingPositions += $pos
            $unrealized = ([double]$pos.shares * $currentBid) - [double]$pos.cost_usd
            Write-Host ("  [HOLD]  {0} | Entry {1:N3} -> Bid {2:N3} | uPnL: `${3:N2}" -f `
                $pos.question, $pos.entry_price, $currentBid, $unrealized)
        }
    } catch {
        Write-Warning "Failed to update position $($pos.market_id): $($_.Exception.Message)"
        $remainingPositions += $pos
    }
}
$state.open_positions = @($remainingPositions)

$canScan = $true
if ($config.kill_switch) {
    Write-Host "Kill switch is ON. Skipping new scans."
    $canScan = $false
} elseif ($state.daily_pnl -le (-1.0 * [double]$config.daily_loss_limit_usd)) {
    Write-Host "Daily loss limit reached. Pausing new entries until next UTC day."
    $canScan = $false
} elseif ($state.open_positions.Count -ge [int]$config.max_open_positions) {
    Write-Host "Max open positions reached ($($config.max_open_positions)). Skipping new entries."
    $canScan = $false
}

$openedThisRun = 0
$skippedCount = 0

if ($canScan) {
    $markets = if ($SharedMarkets) { $SharedMarkets } else { Get-ActiveMarkets -Limit ([int]$config.scan_limit) }
    $nowUtc = (Get-Date).ToUniversalTime()
    $openIds = @($state.open_positions | ForEach-Object { $_.market_id })

    $cooldownIds = @{}
    $jFullPath = Join-Path $RootDir $JournalPath
    if (Test-Path $jFullPath) {
        $cutoff = $nowUtc.AddHours(-24)
        Import-Csv $jFullPath | Where-Object { $_.action -eq "PAPER_CLOSE" -and $_.reason -eq "STOP_LOSS" } | ForEach-Object {
            try {
                if (([datetime]$_.timestamp_utc).ToUniversalTime() -gt $cutoff) {
                    $cooldownIds[[string]$_.market_id] = $true
                }
            } catch { }
        }
    }

    foreach ($m in $markets) {
        if ($state.open_positions.Count -ge [int]$config.max_open_positions) { break }
        if ($state.cash_usd -lt [double]$config.max_position_usd) { break }

        $skipReason = $null
        $mktId = [string]$m.id
        $mktEventId = if ($m.events -and $m.events.Count -gt 0 -and $m.events[0].id) { [string]$m.events[0].id } else { "" }

        if ($openIds -contains $mktId) {
            $skipReason = "ALREADY_OPEN"
        } elseif ($cooldownIds.ContainsKey($mktId)) {
            $skipReason = "STOP_LOSS_COOLDOWN_24H"
        } elseif (Test-CorrelatedPosition -CandidateQuestion ([string]$m.question) -CandidateEventId $mktEventId -OpenPositions $state.open_positions) {
            $skipReason = "CORRELATED_EXPOSURE"
        } elseif ($m.umaResolutionStatus -eq "disputed") {
            $skipReason = "RED_FLAG_DISPUTED"
        } elseif ([double]$m.liquidityNum -lt [double]$config.min_liquidity_usd) {
            $skipReason = "LOW_LIQUIDITY"
        } elseif ([double]$m.volume24hr -lt [double]$config.min_volume_24h_usd) {
            $skipReason = "LOW_VOLUME"
        } elseif (-not $m.clobTokenIds) {
            $skipReason = "NO_CLOB_TOKENS"
        }

        $endDt = $null
        if (-not $skipReason -and $m.endDate) {
            try {
                $endDt = ([datetime]$m.endDate).ToUniversalTime()
                if ($endDt -le $nowUtc) { $skipReason = "PAST_END_DATE" }
            } catch { }
        }

        if ($skipReason) {
            $skippedCount++
            if ($LogSkips) {
                Write-JournalRow -RootDir $RootDir -Action "SKIP" -Strategy "filter" -MarketId $mktId `
                    -Question $m.question -Price 0 -SizeUsd 0 -Shares 0 -FeeUsd 0 -PnlUsd 0 -Reason $skipReason -JournalPath $JournalPath
            }
            continue
        }

        $tokens = $m.clobTokenIds | ConvertFrom-Json
        $yesToken = [string]$tokens[0]
        $book = Get-OrderBookSummary -TokenId $yesToken

        if (-not $book) { $skippedCount++; continue }
        if ($book.bid_depth_usd -lt [double]$config.min_book_depth_usd -or $book.ask_depth_usd -lt [double]$config.min_book_depth_usd) {
            $skippedCount++
            continue
        }

        $chosenStrategy = $null
        $entryPrice = 0.0
        $targetPrice = 0.0
        $stopPrice = 0.0

        $sc = $config.spread_capture
        $hoursLeft = if ($endDt) { ($endDt - $nowUtc).TotalHours } else { 999.0 }
        $minHours = if ($sc.min_hours_to_end) { [double]$sc.min_hours_to_end } else { 12.0 }
        if ($sc.enabled -and $hoursLeft -ge $minHours `
            -and $book.spread -ge [double]$sc.min_spread -and $book.spread -le [double]$sc.max_spread `
            -and $book.mid -ge [double]$sc.min_mid -and $book.mid -le [double]$sc.max_mid) {
            $chosenStrategy = "spread_capture"
            $entryPrice = if ($book.spread -ge 0.02) { [math]::Round($book.best_bid + 0.01, 4) } else { [math]::Round($book.best_bid, 4) }
            $minTarget = [math]::Max($entryPrice * 1.10, $entryPrice + 0.04)
            $targetPrice = [math]::Round([math]::Min(0.98, [math]::Max($minTarget, $book.best_ask - 0.01)), 4)
            $stopPrice = [math]::Round($entryPrice * (1.0 - [double]$sc.stop_loss_pct), 4)
        }

        $hb = $config.high_prob_bond
        if (-not $chosenStrategy -and $hb.enabled -and $endDt) {
            $daysLeft = ($endDt - $nowUtc).TotalDays
            if ([double]$m.liquidityNum -ge [double]$hb.min_liquidity_usd `
                -and $daysLeft -le [double]$hb.max_days_to_end `
                -and $book.best_ask -ge [double]$hb.min_ask -and $book.best_ask -le [double]$hb.max_ask) {
                $chosenStrategy = "high_prob_bond"
                $entryPrice = [math]::Round([math]::Min($book.best_ask, $book.best_bid + 0.01), 4)
                $targetPrice = 0.995
                $stopPrice = [math]::Round($entryPrice * (1.0 - [double]$hb.stop_loss_pct), 4)
            }
        }

        if (-not $chosenStrategy) { $skippedCount++; continue }

        if ($config.use_ai_check -eq $true) {
            $aiCheck = Invoke-AIRuleCheck -Question $m.question -Description $m.description -Strategy $chosenStrategy -Bid $book.best_bid -Ask $book.best_ask
            if (-not $aiCheck.approved) {
                $skippedCount++
                Write-Host ("  [AI-SKIP] {0} | {1}" -f $m.question, $aiCheck.reason)
                Write-JournalRow -RootDir $RootDir -Action "SKIP" -Strategy "ai_gate" -MarketId $mktId `
                    -Question $m.question -Price $book.mid -SizeUsd 0 -Shares 0 -FeeUsd 0 -PnlUsd 0 -Reason $aiCheck.reason -JournalPath $JournalPath
                continue
            }
            Write-Host ("  [AI-PASS] {0} | {1}" -f $m.question, $aiCheck.reason)
        }

        $sizeUsd = [math]::Min([double]$config.max_position_usd, $state.cash_usd)
        $shares = [math]::Round($sizeUsd / $entryPrice, 4)
        $state.cash_usd = [math]::Round($state.cash_usd - $sizeUsd, 4)

        $posObj = [PSCustomObject]@{
            market_id    = $mktId
            event_id     = $mktEventId
            token_id     = $yesToken
            question     = $m.question
            strategy     = $chosenStrategy
            entry_price  = $entryPrice
            target_price = $targetPrice
            stop_price   = $stopPrice
            cost_usd     = $sizeUsd
            shares       = $shares
            opened_utc   = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
        }
        $state.open_positions += $posObj
        $openIds += $mktId
        $openedThisRun++

        Write-JournalRow -RootDir $RootDir -Action "PAPER_OPEN" -Strategy $chosenStrategy `
            -MarketId $mktId -Question $m.question -Price $entryPrice `
            -SizeUsd $sizeUsd -Shares $shares -FeeUsd 0.0 -PnlUsd 0.0 `
            -Reason ("bid={0} ask={1} target={2} stop={3}" -f $book.best_bid, $book.best_ask, $targetPrice, $stopPrice) `
            -JournalPath $JournalPath

        $openLine = ("[{0}] OPEN {1} @ {2:N2} (`${3:N2})" -f $DeskName, $m.question, $entryPrice, $sizeUsd)
        Write-Host "  $openLine"
        $alertLines += $openLine
    }
}

Save-DeskState -RootDir $RootDir -State $state -StatePath $StatePath
Write-Host ("Scan complete: Opened {0}, skipped {1}. Cash: `${2:N2} | Realized PnL: `${3:N2}" -f `
    $openedThisRun, $skippedCount, $state.cash_usd, $state.realized_pnl)

if (-not $SkipTelegram -and ($alertLines.Count -gt 0 -or $NotifyAlways)) {
    $msg = Get-TelegramSummary -RootDir $RootDir -State $state -Config $config -Events $alertLines
    Send-TelegramAlert -Message $msg
}

return [PSCustomObject]@{
    name   = $DeskName
    state  = $state
    events = $alertLines
}
