# Live runbook — princess

What is running: **crypto-bot** on **princess** (a 1 GB Linode), in Docker,
Kraken spot, the trend policy described in the [README](../README.md). Setup,
secrets and the cutover from oryx are in the [top-level README](../../README.md).

## Process

| | |
|---|---|
| Container | `crypto-bot`, compose project `crypto`, in the deploy user's `~/crypto` ([`docker-compose.yml`](../../docker-compose.yml)) |
| Image | `crypto-bot:latest`, compiled on princess by every deploy; `crypto-bot:last-good` is the last one that passed its healthcheck |
| Command | [`docker/entrypoint.sh`](../../docker/entrypoint.sh) picks it from `CRYPTO_BOT_MODE`: `live` runs `live --confirm I_UNDERSTAND_REAL_MONEY --loop`, `dry-run` (the default) `live --dry-run --loop`, `paper` `paper --loop` |
| Env | `~/crypto/.env` (mode 600), rewritten by every deploy from the repo's GitHub secrets and variables |
| State | `~/crypto-data/paper/`: `state.json`, `journal.jsonl`, `balances.json` (`CRYPTO_BOT_ROOT=/app`, `~/crypto-data` mounted at `/app/data`) |
| Health | `docker compose ps`: healthy while the loop keeps writing `balances.json` (live) or `state.json` (other modes), at most 10 minutes old |

The entrypoint refuses `live` from a `state.json` that was not last run live
(a fresh directory, or one a dry run wrote): starting live there would adopt the
whole wallet at today's prices and re-size every coin. Import the live state
first, or set `CRYPTO_BOT_ALLOW_FRESH_LIVE=1` to start from scratch on purpose.

The systemd units in `scripts/` are retired. Never run one, or a second
container, beside this one: two loops on one account trade against each other
and clash on the API nonce.

## Deploy

Merge to `main`. [`ci-cd.yml`](../../.github/workflows/ci-cd.yml) runs the
tests. It then pushes the commit to princess over Tailscale and runs
[`scripts/deploy.sh`](../../scripts/deploy.sh) there. The script writes
`.env`, builds the new image while the old container keeps running, recreates
the container and waits for the healthcheck. A failed build changes nothing.
After a failed healthcheck, `scripts/deploy.sh --rollback` (or Run workflow →
`rollback`) returns to `crypto-bot:last-good`. A restart sends a Discord
startup snapshot and flattens nothing.

## Looking at it

As the deploy user on princess:

| | |
|---|---|
| The log, which is the interface (UTC) | `docker compose logs -f crypto-bot` |
| State and health | `docker compose ps` |
| The healthcheck's last results | `docker inspect -f '{{json .State.Health}}' crypto-bot` |
| The forward test (public candles only) | `docker compose run --rm crypto-bot forward --actual` |

All of them run in `~/crypto`.

**Not** `crypto-bot status`, `report`, `live --dry-run` or `rebalance` while
the loop runs: each opens its own private-API session on the live key, and
Kraken rejects one of the two callers (`EAPI:Invalid nonce`). Stop the loop
first:

```bash
docker compose stop crypto-bot && docker compose run --rm crypto-bot status; docker compose start crypto-bot
```

Never run `paper` here: it writes the same `state.json` as live.

## Safety

- Live and rebalance will not start without the exact confirm string.
- Orders are post-only limits with a client order id and a 10-minute
  Kraken-side expiry, so nothing rests on the book holding USD the next tick
  thinks is spendable. Only orders this bot recorded are ever cancelled; a
  hand-placed order is left alone, and the hourly foreign-trade check reports
  its fills on Discord.
- **Spendable USD is not the USD balance.** Kraken's `Balance` still counts
  money an open buy order has claimed. Every open buy, whoever placed it,
  counts against spendable USD before anything is sized (measured 2026-09-21:
  `ZUSD balance=120.41 hold_trade=37.38`).
- A rebalance needs a complete set of marks. A ticker outage leaves prices at
  0, which would understate the account and every target, so the policy
  refuses rather than sizing a real order from that.
- Order minimums are read live from `/0/public/AssetPairs`, not constants.
- `Policy::FROZEN` (`bot/src/alloc.rs`) is the tested kill switch:
  monitoring and reports continue, nothing is placed.
- zsh treats a pasted `#` comment line as a command. Use bash, or drop the
  comment lines.

## Not live

Anything outside BTC, ETH and SOL (LINK, XRP and INJ are at 0% since policy v4). Adding coins lost in the basket study
(point-in-time picks cost 2.4–3.7% a year), and monthly trending-coin picks
lost too: [basket-study-2026-10-16.md](basket-study-2026-10-16.md),
[janus-and-crates-2026-10-17.md](janus-and-crates-2026-10-17.md).
