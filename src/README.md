# crypto — a long-term Kraken bot in Rust

One Kraken spot account, held for the long term: three coins and cash at fixed
target weights, each coin cut to a smaller core in a bear market and restored when
the bull returns. It trades a handful of times a year: on a regime flip, to
invest a deposit, or when told to. Everything here is Rust; the Python research
that chose the policy is archived ([docs/research-code.md](docs/research-code.md)).

## What runs

| | |
|---|---|
| Where | Docker container `crypto-bot` on **princess** (Linode), compose project `crypto` in the deploy user's `~/crypto`: see the [top-level README](../README.md) |
| Image | `crypto-bot:latest`, compiled on princess from this repo by [`docker/Dockerfile`](../docker/Dockerfile) |
| Command | the trading loop itself, picked by `CRYPTO_BOT_MODE` in [`docker/entrypoint.sh`](../docker/entrypoint.sh): `live --confirm I_UNDERSTAND_REAL_MONEY --loop`, `live --dry-run --loop` (the default) or `paper --loop`. No web UI: the log is the interface |
| State | `~/crypto-data/paper/state.json` on princess (`CRYPTO_BOT_ROOT=/app`, `~/crypto-data` mounted at `/app/data`) |
| Deploy | merge to `main` → [`ci-cd.yml`](../.github/workflows/ci-cd.yml) tests, pushes the commit to princess over Tailscale and runs [`scripts/deploy.sh`](../scripts/deploy.sh) there |

Until the cutover described in the top-level README, the live trader is still
the FKS-managed `fks-bot-crypto-regime` on oryx. Never run both live.

## The policy (`bot/src/alloc.rs`, `bot/src/regime.rs`)

Policy v5 (2026-12-23):

| Regime | BTC | ETH | SOL | LINK | XRP | INJ | Cash |
|---|---|---|---|---|---|---|---|
| Bull | 44% | 22% | 12% | 0% | 0% | 0% | 22% |
| Bear | 28% | 5% | 6% | 0% | 0% | 0% | 61% |

Those are shares of the account's **total** value. Each coin follows its own
regime, so the two rows can mix. v5 moved 6 points of the bear core from ETH to
BTC; v4 halved every coin (BTC 22 / ETH 11 / SOL 6).
LINK, XRP and INJ stay in the code at 0%: the basket study found the
hindsight-picked satellites lost under rules you could have followed at the time.

- **Trend rule.** A coin turns bear when its daily close falls more than 5%
  below its 200-day average, and bull when it rises more than 5% above. Inside
  that band the regime holds. In a bear a coin targets its bear weight; cash
  takes the rest.
- **No drift rebalancing.** A coin's holding changes only when its own regime
  flips, when a deposit is invested, on a move onto a new policy, or on the
  `rebalance` command. The research found that rebalancing on drift added about
  30 trades a year for no extra return.
- **Deposits** are read from Kraken's Ledgers and invested across the coins by
  their current targets. A USDC/USDT balance at or above Kraken's $5 minimum is
  swept to USD. Withdrawals are recorded, never traded on. Because every target
  is a share of the total, a deposit needs no bookkeeping.
- **Orders** are post-only limits at the touch, each with a client order id and
  a 10-minute Kraken-side expiry, at most one open per pair. An unfilled order
  is re-priced on the next hourly work tick.
- **Kill switch.** `Policy::FROZEN` keeps monitoring and reporting and places
  nothing.

Why these coins and this rule: [docs/basket-study-2026-10-16.md](docs/basket-study-2026-10-16.md)
(keep the trend rule, add no coins) and
[docs/janus-and-crates-2026-10-17.md](docs/janus-and-crates-2026-10-17.md)
(Janus's detectors lose to the 200-day rule, so the long-term rule stays static).

## Supervision

- Docker owns the loop (`restart: unless-stopped`). The healthcheck turns the
  container unhealthy when the loop stops writing: `balances.json` in live
  mode (written after each successful Kraken Balance read), `state.json`
  otherwise, more than 10 minutes old.
- SIGTERM (`docker stop`, every redeploy) lets the cycle in progress finish
  and save before the loop exits.
- Every hour the loop checks Kraken's closed orders for trades it did not
  place, and alerts on Discord.
- **One process calls Kraken's private API: the trading loop.** A second
  caller on the same key causes `EAPI:Invalid nonce`, so do not run `status`,
  `report`, `live --dry-run` or `rebalance` with the live key while the loop
  runs.
- Discord reports: on startup, daily at 15:00 UTC, weekly on Monday, monthly
  on the 1st.

Runbook: [docs/live.md](docs/live.md).

## Commands

```text
crypto-bot webui [--port 8090] [--autostart]     dashboard + start/stop + forecast (not used on princess)
crypto-bot live --confirm I_UNDERSTAND_REAL_MONEY --loop
crypto-bot live --dry-run                        real wallet read, no orders (private API: not beside a running loop)
crypto-bot rebalance --dry-run | --confirm I_UNDERSTAND_REAL_MONEY
crypto-bot status | report                       account summary / Discord snapshot now (private API too)
crypto-bot paper [--loop]                        paper bookkeeping only
crypto-bot forward [--actual [STATE.json]]       the forward test frozen 2026-10-16 (public candles: safe beside the loop)
```

Live and rebalance refuse to run without the exact confirm string.

## Layout

```
bot/                     the bot (Cargo crate `crypto-bot`)
  src/alloc.rs           the policy: base weights, effective targets, order sizing
  src/regime.rs          the 200-day ±5% trend rule
  src/main.rs            CLI, the hourly work tick, deposits, reports
  src/live.rs            Kraken gateway (orders, balances, ledgers, closed orders)
  src/ledger.rs          live P&L from settled fills
  src/paper.rs           state.json: schema, migrations, snapshots
  src/webui.rs, webui/   web UI, watchdog, /api/status
  src/foreign.rs         alert on trades the bot did not place
  src/discord.rs         reports and alerts
  src/minimums.rs        Kraken order minimums
tools/regime-replay/     replays indicators-ta's regime detectors over daily candles
docs/                    runbook, study write-ups, the research-code archive
scripts/                 run-bot.sh for a local build; the retired systemd units
```

Crates (nuniesmith), vendored in [`../crates`](../crates/README.md) because none
is on crates.io: `exchange-apiws` 0.12 (Kraken REST), `indicators-ta` 0.3.1
(`sma_band`, the 200-day rule behind `regime.rs`) and `rustrade-framework`
0.5.2 (`live.rs` implements its `ExchangeClient` for Kraken).

## Research

| Doc | Question |
|---|---|
| [research.md](docs/research.md) | 1m–4h strategies after Kraken fees (2026-09-20): none beat holding |
| [coin-analysis-2026-09-23.md](docs/coin-analysis-2026-09-23.md) | which coins to consider |
| [basket-study-2026-10-16.md](docs/basket-study-2026-10-16.md) | the six-coin policy with weekly deposits; the frozen forward test |
| [janus-and-crates-2026-10-17.md](docs/janus-and-crates-2026-10-17.md) | Janus's regimes, trending coins, what the crates need |
| [research-code.md](docs/research-code.md) | where the Python went, and how to run the forward test |

## Disclaimer

A small live bot plus research notes. Markets run 24/7, and fees kill most
short-horizon retail strategies. Never risk money you cannot afford to lose.
Past net-of-fee results are not a forecast.
