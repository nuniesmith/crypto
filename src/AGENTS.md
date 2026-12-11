# AGENTS.md — crypto

A long-term Kraken spot bot in Rust: six coins and cash at fixed target weights (policy v3: BTC 44 / ETH 22 / SOL 12 / LINK 5 / XRP 5 / INJ 5 / cash 7), each coin halved in a bear regime (daily close >5% below its 200-day average) and restored in a bull. It trades rarely: on a regime flip, to invest a deposit, or on an explicit rebalance. The Python research that chose the policy is archived (see `docs/research-code.md`).

## Shared context

Read the shared agent context first: `soul.md` and `memory.md` (especially §4) in the [agents repo](https://github.com/nuniesmith/agents).

## What actually runs — read this before touching anything

- **The live trader is the FKS-managed `fks-bot-crypto-regime` container on oryx** (verified 2026-11-25), built from the fks-spawner side of the platform. There is **no standalone `crypto-bot-live` container**. This repo is the bot's source and the rollback path.
- **Real money.** Any change that could affect live trading gets a dry run, Jordan's explicit OK, a backup binary and a rollback path — in that order.

## Hard rules (each has already cost money or an outage)

1. **Never run two bots on the same Kraken account.** From 2026-10-11 to 10-15 the standalone and the FKS bot both traded the account and double-invested a deposit.
2. **Never `cargo build`, switch branches, or edit inside the live checkout on oryx.** Develop in a worktree. A worktree-built binary deployed without `CRYPTO_BOT_ROOT` set uses the worktree's state file — that blanked the live state twice on 2026-10-07.
3. **Never call Kraken private endpoints from a shell with the live bot's key.** Nonces are per-key; an out-of-order nonce breaks the bot's next call.
4. Every coin order is post-only at the touch with a client order id; USDC/USDT sells are the one taker exception. No drift rebalancing — it was tested and rejected.
5. Secrets live in `.env` (mode 600). Never print key values; presence and length only.

## Deploying (standalone rollback path)

Build in a worktree → copy to `bot/target/release/crypto-bot.new` → stop, `mv`, start → keep `crypto-bot.pre-*` backups. The systemd unit sets `CRYPTO_BOT_ROOT=%h/github/crypto`. A dry run needs the live bot paused (shared Kraken key).
