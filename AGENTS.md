# AGENTS.md — crypto

A long-term Kraken spot bot in Rust (`src/bot`), and its deployment on
**princess**, the $5/mo Linode (1 GB RAM, 1 vCPU) that also runs the
`7gram.xyz` nginx edge from its own repo. Policy v5: BTC 44 / ETH 22 / SOL 12 /
cash 22 of the account's total value, cut to BTC 28 / ETH 5 / SOL 6 in each coin's bear regime (daily
close more than 5% below its 200-day average) and restored in a bull. It trades
rarely: on a regime flip, to invest a deposit, or on an explicit rebalance.
There is no web UI. The container's text log is the interface.

## Shared context

Read the shared agent context first: `soul.md` and `memory.md` (especially §4) in the [agents repo](https://github.com/nuniesmith/agents).

## What runs: check before touching anything

- **princess**: container `crypto-bot` in compose project `crypto`, built on the
  box from the deploy user's checkout `~/crypto`. The deploy user is
  `SSH_USER` (a repo variable or secret). State lives in
  `~/crypto-data/paper/` (`state.json`, `journal.jsonl`, `balances.json`).
  Every deploy rewrites `~/crypto/.env`.
- The repo variable `CRYPTO_BOT_MODE` sets the mode:
  - `dry-run` (the default): reads the wallet and places no orders.
  - `live`: places real orders.
  - `paper`: bookkeeping only.
- **Until the cutover in README.md is done, the live trader is
  `fks-bot-crypto-regime` on oryx** (managed by the FKS spawner). Before you
  change either host, find out which one is live: run `docker ps` on both, and
  `grep -o '"mode": *"[^"]*"' state.json` on each host's state file.
- **Real money.** Any change that could affect live trading gets a dry run,
  Jordan's explicit OK, and a rollback path, in that order. A merge to `main`
  deploys.

## Hard rules (each has already cost money or an outage)

1. **Never run two bots on the same Kraken account.** From 2026-10-11 to 10-15 two bots traded the account and double-invested a deposit. princess goes `live` only after oryx's bot is stopped and its state imported (README: Cutover). `docker/entrypoint.sh` refuses live from a state that never ran live; `CRYPTO_BOT_ALLOW_FRESH_LIVE=1` is for a deliberate fresh start, never a way past that refusal.
2. **Never `cargo build`, switch branches, or edit inside the deploy checkout** (`~/crypto` on princess). Every deploy overwrites it with `git checkout -f`, and the bot is only ever compiled by `docker compose build`. Develop in your own clone, and deploy by merging to `main`.
3. **Never call Kraken private endpoints with a key a running bot uses.** Nonces are per key, and an out-of-order nonce breaks the bot's next call. `status`, `report`, `live --dry-run` and `rebalance` all call them: stop the bot first. Each host gets its own key, and princess's is whitelisted to its IPv4.
4. Every coin order is post-only at the touch with a client order id; USDC/USDT sells are the one taker exception. No drift rebalancing: it was tested and rejected.
5. Secrets live in `.env` (mode 600), which `scripts/deploy.sh` writes from the GitHub secrets. Never print key values; report presence and length only. **The repo is public, so its Actions logs are too.** Never print the bot's log lines (they hold deposits, balances and orders) or anything from `.env` in a workflow: that is what `deploy.sh --ci` is for.
6. **princess also serves 7gram.xyz.** Leave the edge's containers, networks and volumes alone:
   - No `--remove-orphans`, no `docker system prune` or `docker volume prune`, and no published ports here.
   - Builds run one `rustc` job (`CARGO_BUILD_JOBS=1`). The box has 1 GB of RAM, and a build that runs it out of memory can take the edge down with it.

## Layout

```
src/bot/                     the bot, crate crypto-bot (src/README.md)
src/tools/regime-replay/     research tool
src/docs/                    live runbook (live.md) and research notes
crates/                      vendored nuniesmith crates, not on crates.io (crates/README.md)
docker/Dockerfile            compiles the bot on princess (BuildKit cache, one job)
docker/entrypoint.sh         mode → command, the live guard, the healthcheck
docker-compose.yml           the crypto-bot service
scripts/deploy.sh            on princess: .env, build, restart, healthcheck, rollback
scripts/generate-secrets.sh  on princess, once, as root: deploy user, SSH key, secrets
.github/workflows/ci-cd.yml  tests every push and PR; deploys main
```

## Deploy pipeline

- "🪙 Crypto Bot CI/CD" runs:
  - on push to `main`. Markdown, `docs/**` and `src/docs/**` are paths-ignored.
  - on pull requests (tests only).
  - by hand ("Run workflow": deploy or rollback).
- **Test:** rustfmt, clippy `-D warnings`, `cargo test --locked`, shellcheck, and `docker compose config`. Rust is 1.96, the Dockerfile's `RUST_VERSION`: keep the two in step.
- **Deploy:**
  1. Join the tailnet as `tag:ci` and SSH to princess as the deploy user.
  2. `git push` the commit to `refs/deploy/main` in `~/crypto`, then `git checkout -f`. The server needs no GitHub credentials.
  3. Run `deploy.sh --ci --env-stdin`. It writes `.env` and builds the image while the old container keeps running. Then it recreates the container, waits for the healthcheck, and tags the image `crypto-bot:last-good`.
- **Healthy** means the loop keeps writing a file that is at most 10 minutes old:
  - live: `balances.json`, written after each successful Kraken Balance read, so a dead key or IP whitelist turns it unhealthy.
  - dry-run and paper: `state.json`.
- **Failures:** a failed build changes nothing. A failed healthcheck leaves the new container in place. `deploy.sh --rollback` (or Run workflow with rollback) returns to `last-good`; it restores the image, not `.env`.

## Changing the bot

- Before pushing, run `cd src/bot && cargo fmt --check && cargo clippy --all-targets --locked -- -D warnings && cargo test --locked`.
- A run on your own machine writes its state under `src/data/`: `bot_root()` is `CRYPTO_BOT_ROOT`, or else the directory above the crate.
- **Policy versions.** A state below the current `policy_version` is moved onto the current policy on the first live tick:
  - From v0 (a fresh state): adopt the holdings at current marks and set the ledger baseline to now.
  - From v2 or v3: clear `regime_applied`, which re-sizes every coin.
  - From v4: re-size BTC and ETH only, and only those in a bear regime.
  - Either way it trades: the "Real money" rule applies.
- **Stopping.** The loop stops on SIGTERM between cycles (`StopSignal` in `main.rs`), so `docker stop` and every redeploy let the current cycle finish and save its state. `stop_grace_period` is 2 minutes.
- **Unused code.** The web UI (`crypto-bot webui`) and the FKS status server (`BOT_STATUS_PORT`) are still in the binary, but nothing on princess runs them.
- **Vendored crates.** `crates/` is a copy of the fks monorepo's crates. Fix a bug there first and copy it over (`crates/README.md`), so the two do not drift.
