#!/bin/sh
# crypto-bot container entrypoint.
#
# With no arguments it runs the trading loop that CRYPTO_BOT_MODE names:
#
#   dry-run  (default) reads the real wallet, logs what it would do, places
#            NO orders:              crypto-bot live --dry-run --loop
#   live     places REAL Kraken orders:
#                                    crypto-bot live --confirm I_UNDERSTAND_REAL_MONEY --loop
#   paper    paper bookkeeping only, no Kraken key used:
#                                    crypto-bot paper --loop
#
# `healthcheck` is the compose healthcheck. Any other arguments run the bot
# once with them, e.g. `docker compose run --rm crypto-bot forward`.
#
# Live refuses to start from a state.json that has never run live (a fresh
# volume, or one a dry run wrote): that would adopt the whole account at
# today's prices and re-size every coin. Import the previous host's
# data/paper first (README: "Cutover"), or set CRYPTO_BOT_ALLOW_FRESH_LIVE=1
# to start live from scratch on purpose.
set -eu

DATA_DIR="${CRYPTO_BOT_ROOT:-/app}/data/paper"
MODE="${CRYPTO_BOT_MODE:-dry-run}"
# The old web UI's watchdog called a loop that wrote nothing for 10 minutes
# hung; the healthcheck keeps that limit.
MAX_AGE_SECS="${CRYPTO_HEALTH_MAX_AGE_SECS:-600}"

log() {
    printf '%s entrypoint: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

keys_present() {
    [ -n "${KRAKEN_API_KEY:-}" ] && [ -n "${KRAKEN_API_SECRET:-}" ]
}

# Healthy while the loop keeps writing. Live: balances.json, written every
# minute after a successful Kraken Balance read (so a dead key or IP
# whitelist turns the container unhealthy). Dry-run and paper: state.json,
# saved at the end of every one-minute cycle.
healthcheck() {
    case "$MODE" in
        live) file="$DATA_DIR/balances.json" ;;
        *) file="$DATA_DIR/state.json" ;;
    esac
    if [ ! -f "$file" ]; then
        echo "unhealthy: $file not written yet"
        exit 1
    fi
    age=$(( $(date +%s) - $(stat -c %Y "$file") ))
    if [ "$age" -gt "$MAX_AGE_SECS" ]; then
        echo "unhealthy: $file last written ${age}s ago (limit ${MAX_AGE_SECS}s)"
        exit 1
    fi
    echo "healthy: $file written ${age}s ago"
}

# Live only from a state that was last run live. `"mode": "live-dry"` does
# not match: the closing quote has to follow `live`.
live_guard() {
    state="$DATA_DIR/state.json"
    if [ "${CRYPTO_BOT_ALLOW_FRESH_LIVE:-0}" = "1" ]; then
        log "CRYPTO_BOT_ALLOW_FRESH_LIVE=1: starting live from whatever state is here"
        return 0
    fi
    if [ -f "$state" ] && grep -q '"mode": *"live"' "$state"; then
        return 0
    fi
    if [ -f "$state" ]; then
        found=$(sed -n 's/.*"mode": *"\([^"]*\)".*/\1/p' "$state" | head -n 1)
        log "REFUSING live: $state was last run as '${found:-unknown}', not live."
    else
        log "REFUSING live: there is no $state."
    fi
    log "Starting live from it would adopt the whole account at today's prices,"
    log "re-size every coin and lose the deposit baseline and P&L history."
    log "Import the live state from the previous host (README: Cutover), or set"
    log "CRYPTO_BOT_ALLOW_FRESH_LIVE=1 to start live from scratch on purpose."
    exit 1
}

case "${1:-}" in
    healthcheck)
        healthcheck
        exit 0
        ;;
    "")
        ;;
    *)
        exec crypto-bot "$@"
        ;;
esac

if ! mkdir -p "$DATA_DIR" 2>/dev/null || ! touch "$DATA_DIR/.write-test" 2>/dev/null; then
    log "cannot write $DATA_DIR as uid $(id -u), gid $(id -g)."
    log "The host data dir must belong to that uid/gid: CRYPTO_UID/CRYPTO_GID in .env."
    exit 1
fi
rm -f "$DATA_DIR/.write-test"

case "$MODE" in
    live)
        if ! keys_present; then
            log "CRYPTO_BOT_MODE=live needs KRAKEN_API_KEY and KRAKEN_API_SECRET."
            exit 1
        fi
        live_guard
        log "mode=live: the bot places REAL Kraken orders (state: $DATA_DIR)"
        exec crypto-bot live --confirm I_UNDERSTAND_REAL_MONEY --loop
        ;;
    dry-run)
        if keys_present; then
            log "mode=dry-run: reads the real wallet, places NO orders (state: $DATA_DIR)"
        else
            log "mode=dry-run without KRAKEN_API_KEY/KRAKEN_API_SECRET: no wallet to read,"
            log "so this only tracks regimes. Add the key to read the real account."
        fi
        exec crypto-bot live --dry-run --loop
        ;;
    paper)
        log "mode=paper: bookkeeping only, no Kraken key used (state: $DATA_DIR)"
        exec crypto-bot paper --loop
        ;;
    *)
        log "unknown CRYPTO_BOT_MODE '$MODE': use dry-run, live or paper."
        exit 64
        ;;
esac
