# AGENTS.md — exchange-apiws

Async Rust client for exchange REST APIs and WebSocket feeds (six exchanges, three signing schemes, four envelope variants), published on crates.io. Adding an exchange means implementing one trait; the shared runner handles connection lifecycle, reconnect, rate limiting, heartbeats and supervised token refresh.

## Shared context

Read the shared agent context first: `soul.md` and `memory.md` (especially §4 and §9) in the [agents repo](https://github.com/nuniesmith/agents).

## Rules

- **This repo is squash-merged.** A PR's commit SHA is not on main afterwards — anything pinning this crate as a git dependency must pin the *squash* commit (the live crypto bot does exactly this).
- Publishing runs through the reusable crates.io lane in `nuniesmith/actions` (version-bump action + publish workflow); per-repo `CRATES_IO_TOKEN` secret. Follow the existing release pattern in `CHANGELOG.md` and `.github/workflows/release.yml` rather than inventing a new one.
- Public API changes are downstream-breaking (the crypto bot and FKS crates consume this crate): call them out explicitly in the PR and the changelog.
- Verify with `cargo test`, clippy and fmt before calling anything done; a PR is ready only when its own CI (`ci.yml`) is green on its own head.
- No exchange credentials in code, tests or fixtures — fake values only, and make them obviously fake (GitGuardian watches this repo).
