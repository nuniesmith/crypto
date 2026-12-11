# Vendored crates

The bot (`src/bot`) depends on three of nuniesmith's crates by path. None of
them is on crates.io, so they are copied here from the fks monorepo's
`crates/` (its main branch as of 2026-12-04):

| Directory | Crate | Version | The bot uses it for |
|---|---|---|---|
| `exchange-apiws/` | `exchange-apiws` | 0.12.0 | Kraken REST, public and private (feature `kraken`) |
| `indicators-ta/` | `indicators-ta` | 0.3.1 | `sma_band`, the 200-day rule behind `regime.rs` |
| `rustrade/` | `rustrade-framework` (`rustrade/crates/rustrade`) | 0.5.2 | `ExchangeClient`, which `live.rs` implements for Kraken |

Left out of the copy: each crate's `.github/` (their CI belongs to the
monorepo), `.zed/` and `target/`. Everything else is as it was upstream,
including each crate's own README, AGENTS.md and LICENSE.

The Docker build copies only `crates/` and `src/bot/`, so nothing else in
the repo has to exist for the bot to compile.

## Updating

Change a crate in the fks monorepo first, so the two copies do not drift,
then copy it over the one here:

```bash
rm -rf crates/exchange-apiws
cp -a ../fks/crates/exchange-apiws crates/
rm -rf crates/exchange-apiws/{.github,.zed,target}
cd src/bot
cargo update -p exchange-apiws
cargo test --locked && cargo clippy --all-targets --locked -- -D warnings
```

`cargo update -p` is needed only when the crate's version changed.

`src/bot/Cargo.lock` pins these crates' versions and their dependencies, and
every build runs with `--locked`, so a new version fails to build until the
lockfile is updated and committed with it.
