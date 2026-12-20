<#
.SYNOPSIS
Runs one scan, mark-to-market settlement, and paper-trade cycle for Polymarket.
#>
param(
    [switch]$LogSkips,
    [switch]$NotifyAlways
)

$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RootDir "desk_lib.ps1")

$config = Get-DeskConfig -RootDir $RootDir
$state = Get-DeskState -RootDir $RootDir -Config $config
$alertLines = @()

Write-Output "=== Polymarket Paper-Trading Desk ==="
Write-Output ("UTC Time: {0} | Cash: `${1:N2} | Open: {2}/{3} | Daily PnL: `${4:N2}" -f `
    (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd HH:mm"),
    $state.cash_usd, $state.open_positions.Count, $config.max_open_positions, $state.daily_pnl)

# 1. Settle / evaluate open positions
$remainingPositions = @()
foreach ($pos in $state.open_positions) {
    try {
        $mkt = Get-MarketById -MarketId $pos.market_id
        $book = Get-OrderBookSummary -TokenId $pos.token_id
        $currentBid = if ($book) { $book.best_bid } else { [double]$mkt.bestBid }
        $currentAsk = if ($book) { $book.best_ask } else { [double]$mkt.bestAsk }

        $exitReason = $null
        $exitPrice = $currentBid
        $feePct = 0.0

        if ($mkt.closed -eq $true) {
            $prices = $mkt.outcomePrices | ConvertFrom-Json
            $settledPrice = [double]$prices[0]
            $exitPrice = $settledPrice
            $exitReason = "MARKET_RESOLVED"
        } elseif ($currentBid -ge [double]$pos.target_price) {
            $exitPrice = [double]$pos.target_price
            $exitReason = "TARGET_HIT"
            $feePct = 0.0  # resting maker limit sell
        } elseif ($currentBid -le [double]$pos.stop_price) {
            $exitPrice = $currentBid
            $exitReason = "STOP_LOSS"
            $feePct = 0.005 # taker exit on stop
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
                -SizeUsd $netProceeds -Shares $pos.shares -FeeUsd $exitFee -PnlUsd $pnl -Reason $exitReason

            $line = ("  [CLOSE] {0} | {1} | Exit @ {2:N3} | PnL: `${3:N2} ({4})" -f `
                $pos.strategy, $pos.question, $exitPrice, $pnl, $exitReason)
            Write-Output $line
            $alertLines += $line
        } else {
            $remainingPositions += $pos
            $unrealized = ([double]$pos.shares * $currentBid) - [double]$pos.cost_usd
            Write-Output ("  [HOLD]  {0} | {1} | Entry {2:N3} -> Bid {3:N3} | uPnL: `${4:N2}" -f `
                $pos.strategy, $pos.question, $pos.entry_price, $currentBid, $unrealized)
        }
    } catch {
        Write-Warning "Failed to update position $($pos.market_id): $($_.Exception.Message)"
        $remainingPositions += $pos
    }
}
$state.open_positions = @($remainingPositions)

# 2. Check kill switch, daily loss limit, and open position cap
if ($config.kill_switch) {
    Write-Output "Kill switch is ON. Skipping new scans."
    Save-DeskState -RootDir $RootDir -State $state
    exit 0
}
if ($state.daily_pnl -le (-1.0 * [double]$config.daily_loss_limit_usd)) {
    Write-Output "Daily loss limit reached. Pausing new entries until next UTC day."
    Save-DeskState -RootDir $RootDir -State $state
    if ($alertLines.Count -gt 0 -or $NotifyAlways) {
        $alertLines += ("- Daily loss limit reached (`${0:N2}). New entries paused until next UTC day." -f $state.daily_pnl)
        $msg = Get-TelegramSummary -RootDir $RootDir -State $state -Config $config -Events $alertLines
        Send-TelegramAlert -Message $msg
    }
    exit 0
}
if ($state.open_positions.Count -ge [int]$config.max_open_positions) {
    Write-Output "Max open positions reached ($($config.max_open_positions)). Skipping new entries."
    Save-DeskState -RootDir $RootDir -State $state
    if ($alertLines.Count -gt 0 -or $NotifyAlways) {
        $alertLines += ("- Max open positions reached ({0}/{1})." -f $state.open_positions.Count, $config.max_open_positions)
        $msg = Get-TelegramSummary -RootDir $RootDir -State $state -Config $config -Events $alertLines
        Send-TelegramAlert -Message $msg
    }
    exit 0
}

# 3. Scan active markets
$markets = Get-ActiveMarkets -Limit ([int]$config.scan_limit)
$nowUtc = (Get-Date).ToUniversalTime()
$openIds = @($state.open_positions | ForEach-Object { $_.market_id })
$openedThisRun = 0
$skippedCount = 0

foreach ($m in $markets) {
    if ($state.open_positions.Count -ge [int]$config.max_open_positions) { break }
    if ($state.cash_usd -lt [double]$config.max_position_usd) { break }

    $skipReason = $null
    $mktId = [string]$m.id

    if ($openIds -contains $mktId) {
        $skipReason = "ALREADY_OPEN"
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
                -Question $m.question -Price 0 -SizeUsd 0 -Shares 0 -FeeUsd 0 -PnlUsd 0 -Reason $skipReason
        }
        continue
    }

    $tokens = $m.clobTokenIds | ConvertFrom-Json
    $yesToken = [string]$tokens[0]
    $book = Get-OrderBookSummary -TokenId $yesToken

    if (-not $book) {
        $skippedCount++
        continue
    }
    if ($book.bid_depth_usd -lt [double]$config.min_book_depth_usd -or $book.ask_depth_usd -lt [double]$config.min_book_depth_usd) {
        $skippedCount++
        if ($LogSkips) {
            Write-JournalRow -RootDir $RootDir -Action "SKIP" -Strategy "book" -MarketId $mktId `
                -Question $m.question -Price $book.mid -SizeUsd 0 -Shares 0 -FeeUsd 0 -PnlUsd 0 -Reason "THIN_BOOK_DEPTH"
        }
        continue
    }

    # Evaluate strategies
    $chosenStrategy = $null
    $entryPrice = 0.0
    $targetPrice = 0.0
    $stopPrice = 0.0

    # Strategy 1: Spread Capture (resting maker limit buy inside spread)
    $sc = $config.spread_capture
    $hoursLeft = if ($endDt) { ($endDt - $nowUtc).TotalHours } else { 999.0 }
    $minHours = if ($sc.min_hours_to_end) { [double]$sc.min_hours_to_end } else { 12.0 }
    if ($sc.enabled -and $hoursLeft -ge $minHours `
        -and $book.spread -ge [double]$sc.min_spread -and $book.spread -le [double]$sc.max_spread `
        -and $book.mid -ge [double]$sc.min_mid -and $book.mid -le [double]$sc.max_mid) {
        $chosenStrategy = "spread_capture"
        $entryPrice = [math]::Round($book.best_bid + 0.01, 4)
        $targetPrice = [math]::Round([math]::Max($entryPrice + 0.02, $book.best_ask - 0.01), 4)
        $stopPrice = [math]::Round($entryPrice * (1.0 - [double]$sc.stop_loss_pct), 4)
    }

    # Strategy 2: High-Probability Bond (near-certain outcome resolving soon)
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

    if (-not $chosenStrategy) {
        $skippedCount++
        continue
    }

    # Optional AI Resolution-Rule Gate (active when GEMINI_API_KEY is set)
    $aiCheck = Invoke-AIRuleCheck -Question $m.question -Description $m.description -Strategy $chosenStrategy -Bid $book.best_bid -Ask $book.best_ask
    if (-not $aiCheck.approved) {
        $skippedCount++
        if ($LogSkips) {
            Write-JournalRow -RootDir $RootDir -Action "SKIP" -Strategy $chosenStrategy -MarketId $mktId `
                -Question $m.question -Price $book.mid -SizeUsd 0 -Shares 0 -FeeUsd 0 -PnlUsd 0 -Reason ("AI_" + $aiCheck.reason)
        }
        Write-Output ("  [AI-SKIP] {0} | {1}" -f $m.question, $aiCheck.reason)
        continue
    }

    # Simulate opening paper position (0% maker fee on resting limit order)
    $sizeUsd = [math]::Min([double]$config.max_position_usd, $state.cash_usd)
    $shares = [math]::Round($sizeUsd / $entryPrice, 4)
    $state.cash_usd = [math]::Round($state.cash_usd - $sizeUsd, 4)

    $posObj = [PSCustomObject]@{
        market_id    = $mktId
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
        -Reason ("bid={0} ask={1} target={2} stop={3}" -f $book.best_bid, $book.best_ask, $targetPrice, $stopPrice)

    $openLine = ("  [OPEN]  {0} | {1} | Limit Buy {2} sh @ {3:N3} (`${4:N2}) | Target {5:N3} / Stop {6:N3}" -f `
        $chosenStrategy, $m.question, $shares, $entryPrice, $sizeUsd, $targetPrice, $stopPrice)
    Write-Output $openLine
    $alertLines += $openLine
}

Save-DeskState -RootDir $RootDir -State $state
$summaryLine = ("Scan complete: Opened {0} paper trades, skipped {1} markets. Cash: `${2:N2} | Realized PnL: `${3:N2}" -f `
    $openedThisRun, $skippedCount, $state.cash_usd, $state.realized_pnl)
Write-Output $summaryLine
if ($alertLines.Count -gt 0 -or $NotifyAlways) {
    $alertLines += $summaryLine
    $msg = Get-TelegramSummary -RootDir $RootDir -State $state -Config $config -Events $alertLines
    Send-TelegramAlert -Message $msg
}
