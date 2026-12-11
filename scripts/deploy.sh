#!/usr/bin/env bash
# Build the bot and (re)start its container on this host: the deploy half of
# .github/workflows/ci-cd.yml, which runs it over SSH as the deploy user right
# after pushing the commit into this checkout:
#
#   scripts/deploy.sh --ci --env-stdin < KEY=value lines   # what CI does
#   scripts/deploy.sh                                      # by hand: rebuild + restart, keep .env
#   scripts/deploy.sh --rollback                           # back to the last image that passed
#
# --env-stdin writes .env from the KEY=value lines (the GitHub secrets and
# variables) plus this host's CRYPTO_UID, CRYPTO_GID and CRYPTO_DATA_DIR.
# Values are never printed.
#
# --ci prints none of the bot's own log lines: the repo is public, so its
# workflow logs are too, and the bot logs deposits, balances and orders.
# Only the entrypoint's messages (mode, refusals) and the health status go
# to the workflow log; the full log stays on this host.
#
# Order matters: the image is built while the old container keeps running,
# so a failed build changes nothing. Only then is the container recreated
# (compose only recreates it when the image or .env changed), and the
# script waits for the healthcheck. An image that passes it is tagged
# crypto-bot:last-good, which is what --rollback returns to.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SERVICE=crypto-bot
CONTAINER=crypto-bot
IMAGE=crypto-bot
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-240}"

ENV_FROM_STDIN=false
CI_LOG=false
ROLLBACK=false
while [ $# -gt 0 ]; do
    case "$1" in
        --env-stdin) ENV_FROM_STDIN=true ;;
        --ci) CI_LOG=true ;;
        --rollback) ROLLBACK=true ;;
        -h | --help)
            awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
            exit 0
            ;;
        *)
            echo "unknown option: $1 (see --help)" >&2
            exit 2
            ;;
    esac
    shift
done

log() { printf '\n==> %s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }
die() {
    printf '::error::%s\n' "$*"
    exit 1
}

# A value from .env, with the quotes deploy.sh writes (or none) removed.
env_value() {
    [ -f .env ] || return 0
    sed -n -E "s/^$1=['\"]?([^'\"]*)['\"]?\$/\\1/p" .env | tail -n 1
}

# Trim leading and trailing whitespace.
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

write_env() {
    local data_dir="$1" tmp line key val n=0
    local -a lines=()
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [ -n "$line" ] || continue
        case "$line" in \#*) continue ;; esac
        key="${line%%=*}"
        val="$(trim "${line#*=}")"
        if [ "$key" = "$line" ] || ! [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
            die "line $n on stdin is not KEY=value (values are not shown)"
        fi
        case "$key" in
            CRYPTO_UID | CRYPTO_GID | CRYPTO_DATA_DIR) continue ;; # this host decides these
        esac
        if [[ "$val" == *"'"* ]]; then
            die "$key contains a single quote, which .env cannot hold"
        fi
        # Checked here, before .env is replaced: a bad mode must leave the
        # last good .env in place.
        if [ "$key" = CRYPTO_BOT_MODE ]; then
            case "$val" in
                live | dry-run | paper | "") ;;
                *) die "CRYPTO_BOT_MODE is '$val': use dry-run, live or paper" ;;
            esac
        fi
        # Single quotes: compose takes the value literally, no $ expansion.
        lines+=("$key='$val'")
    done
    tmp="$(mktemp "$ROOT/.env.XXXXXX")" # mode 600
    {
        echo "# Written by scripts/deploy.sh at $(date -u +%Y-%m-%dT%H:%M:%SZ) for $(git rev-parse --short HEAD 2>/dev/null || echo unknown)."
        echo "# Every deploy rewrites it from the repo's GitHub secrets and variables: change those, not this."
        if [ "${#lines[@]}" -gt 0 ]; then printf '%s\n' "${lines[@]}"; fi
        printf "CRYPTO_UID='%s'\nCRYPTO_GID='%s'\nCRYPTO_DATA_DIR='%s'\n" "$(id -u)" "$(id -g)" "$data_dir"
    } >"$tmp"
    mv -f "$tmp" .env
    echo ".env written: ${#lines[@]} settings from CI, plus this host's uid/gid and data dir"
}

container_field() {
    docker inspect -f "$1" "$CONTAINER" 2>/dev/null || echo "$2"
}

# 0 once the healthcheck passes; 1 if the container stops, restarts or is
# still not healthy after HEALTH_TIMEOUT seconds.
wait_healthy() {
    local deadline=$((SECONDS + HEALTH_TIMEOUT)) status health restarts
    while :; do
        status="$(container_field '{{.State.Status}}' missing)"
        health="$(container_field '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' unknown)"
        restarts="$(container_field '{{.RestartCount}}' 0)"
        if [ "$health" = healthy ]; then
            echo "healthy (status $status)"
            return 0
        fi
        case "$status" in
            exited | dead | missing)
                echo "container is $status"
                return 1
                ;;
        esac
        # The loop catches its own errors, so an exit is a refusal or a bad
        # setting (see the log), not something waiting longer fixes.
        if [ "$status" = restarting ] || [ "$restarts" -gt 0 ]; then
            echo "container exited and is restarting (restart #$restarts)"
            return 1
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "still $health after ${HEALTH_TIMEOUT}s"
            return 1
        fi
        echo "  $status, health: $health ..."
        sleep 10
    done
}

# The container's recent log: whole by hand; in CI only the entrypoint's
# lines, which carry no amounts, plus a count of the bot's warnings.
show_logs() {
    local tail="$1" all warns
    all="$(docker compose logs --no-color --tail "$tail" "$SERVICE" 2>&1 || true)"
    if [ "$CI_LOG" != true ]; then
        printf '%s\n' "$all"
        return
    fi
    printf '%s\n' "$all" | grep ' entrypoint: ' || echo "(no entrypoint messages)"
    warns="$(printf '%s\n' "$all" | grep -c -E ' (WARN|ERROR) ' || true)"
    echo "(bot log lines are not shown here: the workflow log is public. ${warns} WARN/ERROR lines in the last $tail.)"
    echo "Read them on $(hostname):  cd ~/$(basename "$ROOT") && docker compose logs --tail $tail $SERVICE"
}

report_failure() {
    echo
    docker compose ps "$SERVICE" || true
    echo
    echo "--- last healthcheck output ---"
    docker inspect -f '{{if .State.Health}}{{range .State.Health.Log}}{{.Output}}{{end}}{{end}}' "$CONTAINER" 2>/dev/null | tail -n 3 || true
    echo "--- log (last 60 lines) ---"
    show_logs 60
    echo
    if [ "$ROLLBACK" != true ] && docker image inspect "$IMAGE:last-good" >/dev/null 2>&1; then
        echo "Back to the last image that passed:  ~/$(basename "$ROOT")/scripts/deploy.sh --rollback"
    fi
    die "$SERVICE did not become healthy"
}

# ---------------------------------------------------------------- preflight
command -v docker >/dev/null 2>&1 || die "docker is not installed on $(hostname)"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is missing on $(hostname)"
docker info >/dev/null 2>&1 || die "$(id -un) cannot reach the Docker daemon: add it to the docker group (scripts/generate-secrets.sh does)"

echo "deploying $(git rev-parse --short HEAD 2>/dev/null || echo '(no git)') as $(id -un) on $(hostname)"

if [ "$ROLLBACK" = true ]; then
    docker image inspect "$IMAGE:last-good" >/dev/null 2>&1 || die "there is no $IMAGE:last-good image to roll back to"
    [ -f .env ] || die "no .env in $ROOT"
    log "Rolling back: $IMAGE:last-good becomes $IMAGE:latest (.env stays as it is)"
    docker tag "$IMAGE:last-good" "$IMAGE:latest"
    docker compose up -d --no-build --force-recreate "$SERVICE"
    wait_healthy || report_failure
    show_logs 25
    echo "Rolled back. The checkout still holds the newer commit: the next deploy builds it again."
    exit 0
fi

DATA_DIR="${CRYPTO_DATA_DIR:-$HOME/crypto-data}"
if [ "$ENV_FROM_STDIN" = true ]; then
    log "Writing .env"
    write_env "$DATA_DIR"
else
    [ -f .env ] || die "no .env in $ROOT: run the CI/CD workflow, or write one from .env.example"
    DATA_DIR="$(env_value CRYPTO_DATA_DIR)"
    DATA_DIR="${DATA_DIR:-$ROOT/data}"
fi

MODE="$(env_value CRYPTO_BOT_MODE)"
MODE="${MODE:-dry-run}"
case "$MODE" in
    live | dry-run | paper) ;;
    *) die "CRYPTO_BOT_MODE is '$MODE': use dry-run, live or paper" ;;
esac

log "Data dir: $DATA_DIR"
mkdir -p "$DATA_DIR/paper"
[ -w "$DATA_DIR/paper" ] || die "$DATA_DIR/paper is not writable by $(id -un)"
# The container runs as this user, so it cannot write files someone copied
# in as root (an imported state, say).
foreign="$(find "$DATA_DIR" ! -user "$(id -u)" -print -quit 2>/dev/null || true)"
if [ -n "$foreign" ]; then
    die "$foreign (and maybe more) is not owned by $(id -un): sudo chown -R $(id -un): $DATA_DIR"
fi
ls -la "$DATA_DIR/paper"

# A 1 GB server compiles with one job; less than ~1.5 GB of RAM + swap
# together risks the build being OOM-killed.
mem_kb="$(awk '/^(MemTotal|SwapTotal):/ {sum += $2} END {print sum + 0}' /proc/meminfo 2>/dev/null || echo 0)"
if [ "$mem_kb" -gt 0 ] && [ "$mem_kb" -lt 1500000 ]; then
    warn "RAM + swap is $((mem_kb / 1024)) MB: if the build gets OOM-killed, add swap (README: princess setup)"
fi
avail_kb="$(df -Pk "$ROOT" | awk 'NR == 2 {print $4}')"
if [ "${avail_kb:-0}" -lt 3000000 ]; then
    warn "only $((avail_kb / 1024)) MB free on disk: the Rust build image and cache need ~3 GB"
fi

# ---------------------------------------------------------------- build
log "Building $IMAGE (compiles the bot; the running container is untouched)"
started=$SECONDS
docker compose build "$SERVICE"
echo "built in $((SECONDS - started))s"

# ---------------------------------------------------------------- run
log "Starting $SERVICE in mode $MODE"
# No --remove-orphans: this host runs other compose projects (the 7gram.xyz
# edge), and a project-name clash would let it remove their containers.
docker compose up -d --no-build "$SERVICE"

log "Waiting for the healthcheck (up to ${HEALTH_TIMEOUT}s)"
wait_healthy || report_failure

# Only an image that passed becomes the rollback target, so two failed
# deploys in a row still roll back to one that worked. Superseded builds
# are then untagged; prune them.
docker tag "$IMAGE:latest" "$IMAGE:last-good"
docker image prune -f --filter "label=org.opencontainers.image.title=$IMAGE" >/dev/null || true

log "Log"
show_logs 25

# The healthcheck cannot see a key problem in dry-run mode (only live writes
# balances.json), so look for the bot's own complaint.
if docker compose logs --no-color --since 10m "$SERVICE" 2>/dev/null | grep -q "Kraken balance read failed"; then
    warn "the bot cannot read the Kraken balance: check the key, its permissions and its IP whitelist (the bot's log on $(hostname) says which)"
fi

case "$MODE" in
    live) echo "LIVE: the bot is placing real Kraken orders." ;;
    dry-run) echo "DRY-RUN: the bot reads the wallet and places no orders. Set the CRYPTO_BOT_MODE variable to live to trade." ;;
    paper) echo "PAPER: bookkeeping only." ;;
esac
echo "Follow it:  cd ~/$(basename "$ROOT") && docker compose logs -f $SERVICE"
