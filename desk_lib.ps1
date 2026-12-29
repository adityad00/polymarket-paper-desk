<#
.SYNOPSIS
Shared helper library for the Polymarket Paper-Trading Desk.
#>

function Get-DeskConfig {
    param([string]$RootDir, [string]$ConfigPath = "config.json")
    $path = Join-Path $RootDir $ConfigPath
    return Get-Content -Path $path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Get-DeskState {
    param([string]$RootDir, $Config, [string]$StatePath = "state.json")
    $path = Join-Path $RootDir $StatePath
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
        Save-DeskState -RootDir $RootDir -State $init -StatePath $StatePath
        return $init
    }
    $state = Get-Content -Path $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $state.open_positions) {
        $state.open_positions = @()
    } else {
        $state.open_positions = @($state.open_positions)
    }
    $today = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd")
    if ($state.daily_date -ne $today) {
        $state.daily_date = $today
        $state.daily_pnl = 0.0
    }
    return $state
}

function Save-DeskState {
    param([string]$RootDir, $State, [string]$StatePath = "state.json")
    $path = Join-Path $RootDir $StatePath
    $parent = Split-Path -Parent $path
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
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
        [string]$Reason,
        [string]$JournalPath = "journal.csv"
    )
    $path = Join-Path $RootDir $JournalPath
    $parent = Split-Path -Parent $path
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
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
    param([int]$Limit = 100)
    $u1 = "https://gamma-api.polymarket.com/markets?active=true&closed=false&limit=$Limit&order=volume24hr&ascending=false"
    $u2 = "https://gamma-api.polymarket.com/markets?active=true&closed=false&limit=$Limit&order=liquidityNum&ascending=false"
    $m1 = Invoke-RestMethod -Uri $u1 -TimeoutSec 15
    $m2 = Invoke-RestMethod -Uri $u2 -TimeoutSec 15
    $seen = @{}
    $all = @()
    foreach ($m in ($m1 + $m2)) {
        $id = [string]$m.id
        if (-not $seen.ContainsKey($id)) {
            $seen[$id] = $true
            $all += $m
        }
    }
    return $all
}

function Get-MarketById {
    param([string]$MarketId)
    $uri = "https://gamma-api.polymarket.com/markets/$MarketId"
    return Invoke-RestMethod -Uri $uri -TimeoutSec 15
}

function Get-MarketTopicTokens {
    param([string]$Question)
    if ([string]::IsNullOrWhiteSpace($Question)) { return @() }
    $stop = @(
        "will","the","be","by","in","on","of","to","at","or","and","for","with","from","as","is","it","an",
        "any","all","not","no","has","have","after","before","through","during","between","until","end","start",
        "fall","falls","win","wins","lose","out","into","over","under","above","below",
        "more","less","than","least","most","new","next","first","last","best","top","average","price",
        "january","february","march","april","may","june","july","august","september","october","november","december",
        "jan","feb","mar","apr","jun","jul","aug","sep","sept","oct","nov","dec",
        "effective","continues","continue","vs","game","map","winner","city","leader","model",
        "usd","bps","box","office","domestic","opening","weekend","exact","score","draw","spread"
    )
    $clean = $Question.ToLowerInvariant()
    $clean = [regex]::Replace($clean, '\$[0-9,]+(?:\.[0-9]+)?[kmb]?', ' ')
    $clean = [regex]::Replace($clean, '[^a-z\s]', ' ')
    $tokens = @{}
    foreach ($w in ($clean -split '\s+')) {
        if ($w.Length -le 2 -or ($stop -contains $w)) { continue }
        switch ($w) {
            "cuban"     { $w = "cuba" }
            "iranian"   { $w = "iran" }
            "russian"   { $w = "russia" }
            "israeli"   { $w = "israel" }
            "ukrainian" { $w = "ukraine" }
            "chinese"   { $w = "china" }
            default {
                if ($w.Length -gt 4 -and $w.EndsWith("s") -and -not $w.EndsWith("ss")) {
                    $w = $w.Substring(0, $w.Length - 1)
                }
            }
        }
        $tokens[$w] = $true
    }
    return @($tokens.Keys)
}

function Test-CorrelatedPosition {
    param(
        [string]$CandidateQuestion,
        [string]$CandidateEventId,
        [object[]]$OpenPositions
    )
    if (-not $OpenPositions -or $OpenPositions.Count -eq 0) { return $false }
    $candTokens = @(Get-MarketTopicTokens -Question $CandidateQuestion)
    foreach ($pos in $OpenPositions) {
        if ($CandidateEventId -and $pos.event_id -and ([string]$pos.event_id -eq $CandidateEventId)) {
            return $true
        }
        if ($candTokens.Count -ge 2) {
            $posTokens = @(Get-MarketTopicTokens -Question ([string]$pos.question))
            $overlap = 0
            foreach ($t in $candTokens) {
                if ($posTokens -contains $t) { $overlap++ }
            }
            if ($overlap -ge 2) {
                return $true
            }
        }
    }
    return $false
}

function Get-TelegramSummary {
    param(
        [string]$RootDir,
        $State,
        $Config,
        [string[]]$Events
    )
    $lines = @("Polymarket Paper Desk")
    if ($Events -and $Events.Count -gt 0) {
        $lines += ""
        $lines += "Events:"
        $lines += $Events
    }

    $openCost = 0.0
    foreach ($p in $State.open_positions) { $openCost += [double]$p.cost_usd }
    $winRate = if ($State.closed_count -gt 0) { ($State.wins / $State.closed_count) * 100.0 } else { 0.0 }

    $lines += ""
    $lines += "Account:"
    $lines += ("- Cash: `${0:N2} | Deployed: `${1:N2}" -f $State.cash_usd, $openCost)
    $lines += ("- Realized PnL: `${0:N2} | Today: `${1:N2}" -f $State.realized_pnl, $State.daily_pnl)
    $lines += ("- Closed: {0} ({1}W / {2}L, {3:N1}% win)" -f $State.closed_count, $State.wins, $State.losses, $winRate)
    $lines += ("- Gate: {0}/30 trades" -f $State.closed_count)

    if ($State.open_positions.Count -gt 0) {
        $lines += ""
        $lines += "Open Positions:"
        foreach ($p in $State.open_positions) {
            $lines += ("- [{0}] {1} @ {2:N3} (T:{3:N3} / S:{4:N3})" -f $p.strategy, $p.question, $p.entry_price, $p.target_price, $p.stop_price)
        }
    }

    $journalPath = Join-Path $RootDir "journal.csv"
    if (Test-Path $journalPath) {
        $recentClosed = @(Import-Csv $journalPath | Where-Object { $_.action -eq "PAPER_CLOSE" } | Select-Object -Last 3)
        if ($recentClosed.Count -gt 0) {
            $lines += ""
            $lines += "Recent Closes:"
            foreach ($c in $recentClosed) {
                $lines += ("- {0} | PnL: `${1} ({2})" -f $c.question, $c.pnl_usd, $c.reason)
            }
        }
    }

    $lines += ""
    $lines += "Dashboard: https://adityad00.github.io/polymarket-paper-desk/"

    return ($lines -join "`n")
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
        if ($IsLinux -or $IsMacOS) {
            $resp = (& curl -4 -sS -X POST $uri --form-string "chat_id=$chatId" --form-string "text=$Message" 2>&1) -join "`n"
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
            $payload = @{
                chat_id = $chatId
                text    = $Message
            } | ConvertTo-Json -Compress
            $respObj = Invoke-RestMethod -Uri $uri -Method Post -ContentType "application/json; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 10
            if ($respObj.ok -eq $true) {
                Write-Output "Telegram notification sent."
            }
        }
    } catch {
        Write-Warning "Telegram notification failed: $($_.Exception.Message)"
    }
}

function Invoke-AIRuleCheck {
    param(
        [string]$Question,
        [string]$Description,
        [string]$Strategy,
        [double]$Bid,
        [double]$Ask
    )
    $apiKey = if ($env:GEMINI_API_KEY) { $env:GEMINI_API_KEY.Trim() } else { "" }
    if ([string]::IsNullOrWhiteSpace($apiKey)) {
        return [PSCustomObject]@{ approved = $true; reason = "AI_KEY_NOT_SET" }
    }

    $descSnippet = if ($Description) {
        $clean = ($Description -replace '[\r\n]+', ' ').Trim()
        if ($clean.Length -gt 800) { $clean.Substring(0, 800) } else { $clean }
    } else { "No description provided." }

    $prompt = @"
You are a strict Polymarket risk-gate analyst. Decide if this candidate trade has clear, unambiguous resolution rules and is NOT a live in-play sports coin-flip or subjective trap.
Strategy: $Strategy
Market: $Question
Bid/Ask: $Bid / $Ask
Rules: $descSnippet

Reply with ONLY one line:
PASS: <short reason>
or
SKIP: <short reason>
"@

    $uri = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=$apiKey"
    $bodyObj = @{
        contents = @(@{
            parts = @(@{ text = $prompt })
        })
        generationConfig = @{
            temperature     = 0.0
            maxOutputTokens = 120
            thinkingConfig  = @{ thinkingBudget = 0 }
        }
    }
    $payload = $bodyObj | ConvertTo-Json -Depth 6 -Compress

    try {
        if ($IsLinux -or $IsMacOS) {
            $resp = (& curl -4 -sS -X POST $uri -H "Content-Type: application/json" --data-raw $payload 2>&1) -join "`n"
            if ($LASTEXITCODE -ne 0) {
                return [PSCustomObject]@{ approved = $true; reason = "AI_FALLBACK_CURL_ERR" }
            }
            $json = $resp | ConvertFrom-Json -ErrorAction SilentlyContinue
        } else {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $json = Invoke-RestMethod -Uri $uri -Method Post -ContentType "application/json; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 15
        }
        if ($json -and $json.error) {
            $errMsg = ([string]$json.error.message).Replace($apiKey, "***")
            Write-Warning "AI rule-check API error ($($json.error.code)): $errMsg"
            return [PSCustomObject]@{ approved = $true; reason = "AI_FALLBACK_API_ERR" }
        }
        if (-not $json -or -not $json.candidates -or $json.candidates.Count -eq 0 -or -not $json.candidates[0].content.parts) {
            $fr = if ($json -and $json.candidates -and $json.candidates.Count -gt 0) { $json.candidates[0].finishReason } else { "none" }
            Write-Warning "AI rule-check returned empty candidates (finishReason=$fr)"
            return [PSCustomObject]@{ approved = $true; reason = "AI_FALLBACK_EMPTY" }
        }
        $reply = ([string]$json.candidates[0].content.parts[0].text).Trim()
        if ($reply -match '^SKIP:') {
            return [PSCustomObject]@{ approved = $false; reason = $reply }
        }
        return [PSCustomObject]@{ approved = $true; reason = $reply }
    } catch {
        $errMsg = ($_.Exception.Message).Replace($apiKey, "***")
        Write-Warning "AI rule-check error: $errMsg"
        return [PSCustomObject]@{ approved = $true; reason = "AI_FALLBACK_ERR" }
    }
}

function Get-OrderBookSummary {
    param([string]$TokenId)
    $uri = "https://clob.polymarket.com/book?token_id=$TokenId"
    try {
        $book = Invoke-RestMethod -Uri $uri -TimeoutSec 15
    } catch {
        return $null
    }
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
