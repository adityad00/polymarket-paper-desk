# Polymarket Paper-Trading Desk Rules

These rules govern the automated scanner and paper-trading simulator in this workspace. Every rule is enforced in code via `config.json`.

## Capital & Sizing (Virtual \$30 Bankroll)
- **Starting Virtual Cash:** \$30.00
- **Max Position Size:** \$3.00 per market (10% of starting bankroll)
- **Max Open Positions:** 3 simultaneous markets (max \$9.00 deployed at any time)
- **Daily Loss Limit:** \$2.50 (if realized daily loss reaches \$2.50, all new entries pause until the next UTC day)

## Red-Flag Filters (Auto-Skip)
A market is **skipped** and logged to `journal.csv` if any of these fail:
1. **Disputed Resolution:** `umaResolutionStatus` is `"disputed"`.
2. **Expired / Closed:** Market is closed or `endDate` is in the past.
3. **Thin Liquidity or Volume:** `liquidityNum < $5,000` or `volume24hr < $2,000`.
4. **Thin Orderbook:** Top-of-book bid or ask depth `< $50` (prevents simulated fills on illiquid books).
5. **Kill Switch:** If `kill_switch` is `true` in `config.json`, no new orders are placed.

## Strategies
1. **Spread Capture (`spread_capture`):**
   - Looks for active markets with `0.02 <= spread <= 0.08` and mid-price between `0.15` and `0.85`.
   - Places a simulated **0% maker fee** limit buy at `bestBid + 0.01`, targeting `bestAsk - 0.01` (min `+$0.02` per share) with a `-15%` stop-loss.
2. **High-Probability Bond (`high_prob_bond`):**
   - Looks for markets with `liquidityNum >= $15,000`, resolving within 7 days, and `0.93 <= bestAsk <= 0.98`.
   - Places a simulated limit buy at `bestBid + 0.01` (capped at `bestAsk`), targeting `$0.995` / `$1.00` resolution with a `-10%` stop-loss.

## Graduation Gate (Before Ever Using Real Money)
Do **not** fund a real wallet until `report.ps1` shows:
- At least **30 closed paper trades**
- **Positive expectancy after simulated fees**
- **Zero rule breaks**
