# Polymarket Paper-Trading Desk — Project Context

> **Purpose of this file:** Complete handoff & context so you (or any Antigravity session on mobile/desktop) can understand the project, architecture, rules, and current status immediately.

---

## 1. Project Overview
- **What it is:** A **\$0-risk Polymarket paper-trading simulator** running 24/7 in the cloud via GitHub Actions. No real money or wallet keys are connected.
- **Goal:** Test 4 distinct prediction-market strategies in parallel on live Polymarket orderbook data until at least one desk passes the **Graduation Gate** (`>= 30` closed paper trades with positive realized PnL after simulated fees).
- **Repo:** `https://github.com/adityad00/polymarket-paper-desk` (`main` branch, public)
- **Live Dashboard (GitHub Pages):** `https://adityad00.github.io/polymarket-paper-desk/`
- **Telegram Bot:** `@the_money_huter_bot` (receives trade opens/closes, daily-limit alerts, and Sunday AI Coach reviews)

---

## 2. File Map
| File | Role |
| :--- | :--- |
| `desks.json` | Manifest listing all 4 simulation desks (`safe_bonds`, `conservative_flip`, `active_ai`, `wide_spread`) and their config/state/journal paths. |
| `run_all.ps1` | Main cloud entrypoint. Fetches top 200 unique Polymarket markets once (`100` by 24h volume + `100` by liquidity), runs all 4 desks, and sends one combined Telegram leaderboard/activity message. |
| `run_desk.ps1` | Core single-desk engine: settles open positions (`MARKET_RESOLVED`, `TARGET_HIT`, `STOP_LOSS`, `TIME_STOP_72H`), enforces kill switch / daily loss limit / 24h stop-loss cooldown / AI gate, and opens new paper trades. |
| `desk_lib.ps1` | Shared PowerShell helpers: Polymarket Gamma & CLOB API fetchers, state/CSV persistence, `Invoke-AIRuleCheck` (`gemini-3.5-flash-lite`, gated via `use_ai_check` on Desk C only), `Send-TelegramAlert` (IPv4 `curl --form-string` on Linux), and `Get-TelegramSummary`. |
| `report.ps1` | Prints a local/CLI performance summary for the default desk (`state.json` / `journal.csv`). |
| `weekly_review.ps1` | Generates a plain-English AI Coach summary across all 4 desks via Gemini and sends it to Telegram. |
| `config.json` | Config for **Desk C (`Active Flip + AI`)**. |
| `configs/safe_bonds.json` | Config for **Desk A (`Safe Bonds`)**. |
| `configs/conservative_flip.json` | Config for **Desk B (`Conservative Flip`)**. |
| `configs/wide_spread.json` | Config for **Desk D (`Wide Spread Hunter`)**. |
| `state.json` & `journal.csv` | Live state and trade journal for **Desk C**. |
| `data/state_*.json` & `data/journal_*.csv` | Live state and trade journals for **Desks A, B, and D**. |
| `index.html` | Beginner-friendly dark-mode monitoring dashboard (GitHub Pages): 4-desk leaderboard, auto-selects most active desk, interactive SVG PnL chart, win/loss donut, `?` helper tooltips, clickable Polymarket links, 60s auto-refresh, and next-scan countdown. |
| `DESK_RULES.md` | Human-readable summary of risk limits and graduation rules. |
| `.github/workflows/paper_desk.yml` | Runs `./run_all.ps1` every 30 minutes (`*/30 * * * *`) on `ubuntu-latest` (`pwsh`), commits updated state/journals, and pushes to `main`. |
| `.github/workflows/weekly_review.yml` | Runs `./weekly_review.ps1` every Sunday at `12:00 UTC` (`5:30 PM IST`). |

---

## 3. The 4 Parallel Simulation Desks (Snapshot: Dec 27, 2026)
Each desk starts with **\$30.00 virtual cash**, max **3 open positions**, and a **-\$2.50 UTC daily loss limit**.

1. **Desk A: Safe Bonds** (`configs/safe_bonds.json`)
   - Strategy: `high_prob_bond` — buys `90¢–98¢` outcomes resolving within `30` days (`min_liquidity: $5,000`), `-10%` stop-loss.
   - Snapshot: `\$21.00` cash, `3` open ceasefire bonds (resolving Dec 28–31), `0` closed.
2. **Desk B: Conservative Flip** (`configs/conservative_flip.json`)
   - Strategy: `spread_capture` — `24h+` events, `1¢–8¢` spread, `\$2.00` max bet, `-20%` stop-loss.
   - Snapshot: `\$23.22` cash, `3` open, `21` closed (`14W / 7L`, `66.7%` win rate), Realized PnL `-\$0.78`.
3. **Desk C: Active Flip + AI** (`config.json`)
   - Strategy: `spread_capture` + `high_prob_bond` — `12h+` events, `\$3.00` max bet, `-15%` stop-loss, Gemini AI gate.
   - Snapshot: `\$16.14` cash, `3` open, `8` closed (`5W / 3L`, `62.5%` win rate), Realized PnL `-\$4.86` (mostly from an early `-\$3.00` live esports loss before the `12h` filter was added).
4. **Desk D: Wide Spread Hunter** (`configs/wide_spread.json`)
   - Strategy: `spread_capture` — `12h+` events, `2¢–12¢` spread, `min_liquidity: $1,000`, `\$2.50` max bet, `-25%` stop-loss.
   - Snapshot: `\$24.79` cash, `2` open, `7` closed (`5W / 2L`, `71.4%` win rate), Realized PnL `-\$0.21`.

---

## 4. Key Engineering Rules & Lessons Learned
- **Polymarket Fee Model:** Resting maker limit buys/sells use `0%` fee; market-crossing stop-losses and time-stops apply a `0.5%` taker fee.
- **No Live In-Play Sports:** `spread_capture` requires `min_hours_to_end >= 12` (or `24`) to avoid coin-flip live match resolutions.
- **Target vs. Stop Ratio:** `spread_capture` targets at least **`+10%` or `+4¢`** above entry (`Dec 26` fix) after early data showed `+2¢` targets needed an unrealistic `84%+` win rate to beat `-20%` stops.
- **24h Stop-Loss Cooldown:** After a `STOP_LOSS`, a desk skips re-entering that same `market_id` for 24 hours (`STOP_LOSS_COOLDOWN_24H`).
- **Correlated-Exposure Filter:** A desk skips any candidate market that shares a parent `event_id` or `>= 2` normalized topic tokens (e.g., `cuba`+`regime`, `iran`+`ceasefire`, `bitcoin`+`reach`) with an already-open position (`CORRELATED_EXPOSURE`).
- **72h Time-Stop:** `spread_capture` positions open for `>= 72` hours exit at current bid (`TIME_STOP_72H`) to free up capital.
- **GitHub Actions Cron Throttling:** Although `paper_desk.yml` requests `*/30 * * * *`, GitHub's shared runner scheduler actually runs it every **1.6h–11.1h (avg ~5.6h)**, which can cause stop-loss overshoot on fast-moving markets. To tighten stop-loss execution, trigger `workflow_dispatch` on a 30-min schedule from an external cron service (e.g., cron-job.org) with a fine-grained PAT (`actions: write`).
- **Telegram on Ubuntu:** Uses `curl -4 --form-string` in `Send-TelegramAlert` to avoid .NET IPv6 SSL errors and UTF-8 BOM issues.

---

## 5. GitHub Secrets Required (Configured in Repo Settings)
- `TELEGRAM_BOT_TOKEN` — Bot token from `@BotFather`
- `TELEGRAM_CHAT_ID` — Numeric Telegram chat ID (`725083007`)
- `GEMINI_API_KEY` — Google AI Studio key for `gemini-3.5-flash-lite` rule-checking and Sunday reviews

---

## 6. Side-by-Side Workflow (Desktop & Mobile Antigravity)
- **Always pull before editing or pushing:** GitHub Actions commits updated `state*.json` and `journal*.csv` files automatically every 30 minutes, so run `git pull --rebase` before making/pushing changes.
- **Testing locally:** Run `powershell -ExecutionPolicy Bypass -File ".\run_all.ps1"` (or `./run_all.ps1` in `pwsh`).
- **Manual cloud test:** In GitHub → **Actions** → **Polymarket Paper-Trading Desk** → **Run workflow** (tick `notify_always` to force a Telegram ping even when there are no new trades; leave unchecked for quiet external cron pings).
