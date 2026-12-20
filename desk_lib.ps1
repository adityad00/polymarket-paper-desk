<#
.SYNOPSIS
Shared helper library for the Polymarket Paper-Trading Desk.
#>

function Get-DeskConfig {
    param([string]$RootDir)
    $path = Join-Path $RootDir "config.json"
    return Get-Content -Path $path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Get-DeskState {
    param([string]$RootDir, $Config)
    $path = Join-Path $RootDir "state.json"
    if (-not (Test-Path $path)) {
        $init = [PSCustomObject]@{
            cash_usd        = [double]$Config.starting_cash_usd
            realized_pnl    = 0.0
            daily_pnl       = 0.0
            daily_date      = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd")
            open_positions  = @()
            closed_count    = 0
            wins            = 0
            losses          = 0
        }
        Save-DeskState -RootDir $RootDir -State $init
        return $init
    }
    $state = Get-Content -Path $path -Raw -Encoding UTF8 | ConvertFrom-Json
    # Ensure open_positions is always an array
    if ($null -eq $state.open_positions) {
        $state.open_positions = @()
    } else {
        $state.open_positions = @($state.open_positions)
    }
    # Reset daily PnL on new UTC day
    $today = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd")
    if ($state.daily_date -ne $today) {
        $state.daily_date = $today
        $state.daily_pnl = 0.0
    }
    return $state
}

function Save-DeskState {
    param([string]$RootDir, $State)
    $path = Join-Path $RootDir "state.json"
    $State | ConvertTo-Json -Depth 6 | Set-Content -Path $path -Encoding UTF8
}

function Write-JournalRow {
    param(
        [string]$RootDir,
        [string]$Action,
        [string]$Strategy,
        [string]$MarketId,
        [string]$Question,
        [double]$Price,
        [double]$SizeUsd,
        [double]$Shares,
        [double]$FeeUsd,
        [double]$PnlUsd,
        [string]$Reason
    )
    $path = Join-Path $RootDir "journal.csv"
    $row = [PSCustomObject]@{
        timestamp_utc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        action        = $Action
        strategy      = $Strategy
        market_id     = $MarketId
        question      = ($Question -replace '[\r\n]+', ' ').Trim()
        price         = [math]::Round($Price, 4)
        size_usd      = [math]::Round($SizeUsd, 2)
        shares        = [math]::Round($Shares, 4)
        fee_usd       = [math]::Round($FeeUsd, 4)
        pnl_usd       = [math]::Round($PnlUsd, 2)
        reason        = $Reason
    }
    if (Test-Path $path) {
        $row | Export-Csv -Path $path -Append -NoTypeInformation -Encoding UTF8
    } else {
        $row | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    }
}

function Get-ActiveMarkets {
    param([int]$Limit = 40)
    $uri = "https://gamma-api.polymarket.com/markets?active=true&closed=false&limit=$Limit&order=volume24hr&ascending=false"
    return Invoke-RestMethod -Uri $uri -TimeoutSec 15
}

function Get-MarketById {
    param([string]$MarketId)
    $uri = "https://gamma-api.polymarket.com/markets/$MarketId"
    return Invoke-RestMethod -Uri $uri -TimeoutSec 15
}

function Send-TelegramAlert {
    param([string]$Message)
    $token = if ($env:TELEGRAM_BOT_TOKEN) { $env:TELEGRAM_BOT_TOKEN.Trim() } else { "" }
    $chatId = if ($env:TELEGRAM_CHAT_ID) { $env:TELEGRAM_CHAT_ID.Trim() } else { "" }
    if ([string]::IsNullOrWhiteSpace($token) -or [string]::IsNullOrWhiteSpace($chatId)) {
        return
    }
    try {
        $uri = "https://api.telegram.org/bot$token/sendMessage"
        $payload = @{
            chat_id = $chatId
            text    = $Message
        } | ConvertTo-Json -Compress

        if ($IsLinux -or $IsMacOS) {
            $tmp = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllText($tmp, $payload, [System.Text.Encoding]::UTF8)
            $resp = (& curl -4 -sS -X POST $uri -H "Content-Type: application/json" --data-binary "@$tmp" 2>&1) -join "`n"
            Remove-Item $tmp -ErrorAction SilentlyContinue
            if ($LASTEXITCODE -ne 0) {
                Write-Warning "Telegram curl failed: $resp"
                return
            }
            $respObj = $resp | ConvertFrom-Json -ErrorAction SilentlyContinue
            if (-not $respObj -or $respObj.ok -ne $true) {
                Write-Warning "Telegram API error: $resp"
            } else {
                Write-Output "Telegram notification sent."
            }
        } else {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $respObj = Invoke-RestMethod -Uri $uri -Method Post -ContentType "application/json; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 10
            if ($respObj.ok -eq $true) {
                Write-Output "Telegram notification sent."
            }
        }
    } catch {
        Write-Warning "Telegram notification failed: $($_.Exception.Message)"
    }
}

function Get-OrderBookSummary {
    param([string]$TokenId)
    $uri = "https://clob.polymarket.com/book?token_id=$TokenId"
    $book = Invoke-RestMethod -Uri $uri -TimeoutSec 15
    if (-not $book.bids -or -not $book.asks -or $book.bids.Count -eq 0 -or $book.asks.Count -eq 0) {
        return $null
    }
    $bestBidObj = $book.bids | Sort-Object { [double]$_.price } -Descending | Select-Object -First 1
    $bestAskObj = $book.asks | Sort-Object { [double]$_.price } | Select-Object -First 1

    $bestBid = [double]$bestBidObj.price
    $bestAsk = [double]$bestAskObj.price
    $bidDepthUsd = $bestBid * [double]$bestBidObj.size
    $askDepthUsd = $bestAsk * [double]$bestAskObj.size

    return [PSCustomObject]@{
        best_bid      = $bestBid
        best_ask      = $bestAsk
        spread        = [math]::Round($bestAsk - $bestBid, 4)
        mid           = [math]::Round(($bestBid + $bestAsk) / 2.0, 4)
        bid_depth_usd = [math]::Round($bidDepthUsd, 2)
        ask_depth_usd = [math]::Round($askDepthUsd, 2)
    }
}
