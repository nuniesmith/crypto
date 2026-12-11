# crypto-bot: the Kraken regime bot (src/bot), compiled from source.
#
# Build context is the REPO ROOT (docker-compose.yml sets it): the bot
# depends by path on the crates vendored in crates/. .dockerignore admits
# only crates/, src/bot/ and docker/, so .env (the Kraken key) never enters
# the context.
#
# The deploy workflow builds this ON princess, a 1 GB Linode, so:
#   - CARGO_BUILD_JOBS defaults to 1 (one rustc at a time keeps the peak
#     memory of the build inside RAM + swap);
#   - the cargo registry and target dir are BuildKit cache mounts, so a
#     change to the bot recompiles the bot, not its ~200 dependencies.
# The cache lives in Docker's build cache: `docker builder prune` drops it
# and the next build starts cold.
#
#   docker compose build                    # what the deploy runs
#   docker compose build --build-arg CARGO_BUILD_JOBS=4   # a bigger machine

ARG RUST_VERSION=1.96
ARG DEBIAN_RELEASE=bookworm

# ---------- build ----------
# The slim Rust image (1.2 GB, against 2.2 GB for the full one) has the gcc
# that ring's C code needs, and the disk on a 25 GB Linode is worth saving.
FROM rust:${RUST_VERSION}-slim-${DEBIAN_RELEASE} AS builder

ARG CARGO_BUILD_JOBS=1
ENV CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS} \
    CARGO_INCREMENTAL=0 \
    CARGO_TERM_COLOR=never

WORKDIR /build
COPY crates ./crates
COPY src/bot ./src/bot

WORKDIR /build/src/bot
# The binary is copied out of the cache mount inside the same RUN: files
# left in a cache mount are not part of the image.
RUN --mount=type=cache,id=crypto-cargo-registry,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,id=crypto-bot-target,target=/build/src/bot/target,sharing=locked \
    cargo build --release --locked \
    && install -D -m 0755 target/release/crypto-bot /out/crypto-bot

# ---------- runtime ----------
FROM debian:${DEBIAN_RELEASE}-slim

# deploy.sh prunes superseded builds of this image by this label.
LABEL org.opencontainers.image.title="crypto-bot" \
      org.opencontainers.image.source="https://github.com/nuniesmith/crypto"

# TLS roots for Kraken and Discord (the bot uses rustls, no OpenSSL).
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /out/crypto-bot /usr/local/bin/crypto-bot
COPY --chmod=0755 docker/entrypoint.sh /usr/local/bin/entrypoint.sh

# The bot keeps state.json, journal.jsonl and balances.json under
# $CRYPTO_BOT_ROOT/data/paper. Compose bind-mounts the host's data dir on
# /app/data and runs the container as the deploy user's uid:gid, so the
# files belong to that user on princess. The default user below (10001)
# is for a plain `docker run`.
ENV CRYPTO_BOT_ROOT=/app \
    CRYPTO_BOT_MODE=dry-run \
    RUST_LOG=info \
    NO_COLOR=1
RUN mkdir -p /app/data/paper && chown -R 10001:10001 /app/data
WORKDIR /app
USER 10001:10001

# No ports: there is no web UI. The logs are the interface (`docker compose logs -f`).
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
