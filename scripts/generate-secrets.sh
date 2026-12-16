#!/usr/bin/env bash
# shellcheck disable=SC2059 # the printf formats hold the color codes on purpose
# generate-secrets.sh: set up the deploy user that GitHub Actions logs in as
# (over Tailscale SSH), and print the secrets a repo's CI/CD needs.
# Supports: Ubuntu/Debian, Fedora/RHEL/CentOS, Arch Linux.
#
# Usage (as root, on the server):
#   sudo ./scripts/generate-secrets.sh            # in a terminal: interactive
#   sudo ./scripts/generate-secrets.sh -i         # interactive, explicitly
#   sudo ./scripts/generate-secrets.sh --user crypto --repo nuniesmith/crypto --no-confirm
#
# Options:
#   -i, --interactive    Ask for every setting. The default when the script runs
#                        in a terminal with no options at all.
#   -u, --user NAME      Deploy user to create or reuse (default: actions)
#   --env ENV            Secret prefix: prod (PROD_, default), dev (DEV_), staging (STAGING_)
#   --repo OWNER/REPO    Repository the secrets are for (default: nuniesmith/crypto)
#   --root-recovery      Also rotate root's recovery password and SSH key. This
#                        CHANGES the root password: only for a server no other
#                        repo already holds root credentials for.
#   --app-secrets        Also generate generic app secrets (JWT, DB password, ...)
#   --set-github-secrets Store the secrets with the gh CLI, if root has it logged in
#   --no-confirm         Never ask: reuse an existing SSH key, create a missing user
#   --ci-output          Plain, machine-friendly output of every value (do not use in CI logs)
#   -h, --help           Show this help
#
# What it does:
#   1. Creates the deploy user if it is missing (home, bash, key-only login, docker
#      group). On a fresh server without Docker it runs the full production setup
#      (nuniesmith/scripts setup-prod-server.sh) for that user instead.
#   2. Checks sshd lets that user in (AllowUsers / AllowGroups) and offers the fix.
#   3. Generates the user's ed25519 key and authorizes it for SSH.
#   4. Detects the Tailscale IP, SSH port and public IPv4 (for an API key's IP whitelist).
#   5. Writes the values to a root-only credentials file and one file per GitHub
#      secret (for `gh secret set NAME < file`), and prints what to set where.

if [ -z "${BASH_VERSION:-}" ]; then
    exec bash "$0" "$@"
fi
set -euo pipefail
umask 077

DEPLOY_USER="actions"
ENVIRONMENT="prod"
REPO="nuniesmith/crypto"
CI_OUTPUT=false
NO_CONFIRM=false
INTERACTIVE=false
ROOT_RECOVERY=false
APP_SECRETS=false
SET_GH_SECRETS=false

# The comment block at the top of this file.
usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1 && !/^# shellcheck/ { sub(/^# ?/, ""); print }' "$0"; }

if [ $# -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    INTERACTIVE=true
fi
while [ $# -gt 0 ]; do
    case "$1" in
        -i | --interactive) INTERACTIVE=true ;;
        -u | --user)
            DEPLOY_USER="${2:?--user needs a name}"
            shift
            ;;
        --user=*) DEPLOY_USER="${1#*=}" ;;
        --env)
            ENVIRONMENT="${2:?--env needs dev, staging or prod}"
            shift
            ;;
        --env=*) ENVIRONMENT="${1#*=}" ;;
        --repo)
            REPO="${2:?--repo needs OWNER/REPO}"
            shift
            ;;
        --repo=*) REPO="${1#*=}" ;;
        --root-recovery) ROOT_RECOVERY=true ;;
        --app-secrets) APP_SECRETS=true ;;
        --set-github-secrets) SET_GH_SECRETS=true ;;
        --no-confirm) NO_CONFIRM=true ;;
        --ci-output) CI_OUTPUT=true ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1 (see --help)" >&2
            exit 2
            ;;
    esac
    shift
done
if [ "$CI_OUTPUT" = true ] || [ "$NO_CONFIRM" = true ]; then
    INTERACTIVE=false
fi

# Colors for output (disabled in CI mode)
if [ "$CI_OUTPUT" = true ]; then
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' NC=''
else
    RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BLUE='\033[0;34m'
    CYAN='\033[0;36m' BOLD='\033[1m' NC='\033[0m'
fi

log_info() { printf "${BLUE}[INFO]${NC} %s\n" "$*"; }
log_success() { printf "${GREEN}[SUCCESS]${NC} %s\n" "$*"; }
log_warn() { printf "${YELLOW}[WARN]${NC} %s\n" "$*"; }
log_error() { printf "${RED}[ERROR]${NC} %s\n" "$*" >&2; }
log_header() {
    printf "\n${BOLD}${CYAN}================================================================================${NC}\n"
    printf "${BOLD}${CYAN}  %s${NC}\n" "$*"
    printf "${BOLD}${CYAN}================================================================================${NC}\n\n"
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ask VAR "Question" "default": reads a line into VAR (the default on Enter).
ask() {
    local answer
    printf "${BOLD}%s${NC} [%s]: " "$2" "$3"
    IFS= read -r answer || answer=""
    answer="$(trim "$answer")"
    printf -v "$1" '%s' "${answer:-$3}"
}

# confirm "Question" Y|N: yes/no in interactive mode, otherwise the default.
confirm() {
    local answer default="${2:-N}" hint="y/N"
    [ "$default" = "Y" ] && hint="Y/n"
    if [ "$INTERACTIVE" != true ]; then
        [ "$default" = "Y" ]
        return
    fi
    printf "${BOLD}%s${NC} (%s) " "$1" "$hint"
    IFS= read -r answer || answer=""
    case "$answer" in
        [Yy]*) return 0 ;;
        [Nn]*) return 1 ;;
        *) [ "$default" = "Y" ] ;;
    esac
}

generate_password() {
    openssl rand -base64 48 | tr -d '=+/\n' | cut -c1-24
}

generate_hex_secret() {
    openssl rand -hex "${1:-32}"
}

generate_base64_secret() {
    openssl rand -base64 $(("${1:-32}" * 2)) | tr -d '=+/\n' | head -c "${1:-32}"
}

normalize_environment() {
    case "$ENVIRONMENT" in
        dev | DEV | development) ENVIRONMENT="dev" ENV_PREFIX="DEV" ;;
        staging | STAGING | stage) ENVIRONMENT="staging" ENV_PREFIX="STAGING" ;;
        prod | PROD | production) ENVIRONMENT="prod" ENV_PREFIX="PROD" ;;
        *)
            log_error "Unknown environment '$ENVIRONMENT': use prod, dev or staging"
            exit 2
            ;;
    esac
}

validate_settings() {
    if ! [[ "$DEPLOY_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || [ "$DEPLOY_USER" = "root" ]; then
        log_error "'$DEPLOY_USER' is not a usable deploy user name (lowercase letters, digits, - and _, not root)"
        exit 2
    fi
    if ! [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
        log_error "'$REPO' is not OWNER/REPO"
        exit 2
    fi
    normalize_environment
}

# Run setup in a subshell so temporary files are removed on success or failure.
setup_production_server() (
    REPO_RAW="https://raw.githubusercontent.com/nuniesmith/scripts/main/scripts/setup"

    for dependency in curl bash; do
        if ! command -v "$dependency" >/dev/null 2>&1; then
            log_error "$dependency is required to download and run setup-prod-server.sh. Please install it first."
            exit 1
        fi
    done

    SETUP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/generate-secrets-setup.XXXXXX") || {
        log_error "Could not create a temporary directory for production setup."
        exit 1
    }
    trap 'rm -rf "$SETUP_DIR"' 0
    trap 'exit 1' HUP INT TERM

    # Download the library alongside the installer so both use the same source.
    for setup_file in setup-prod-server.sh setup-ubuntu.sh; do
        log_info "Downloading $setup_file..."
        if ! curl -fsSL "${REPO_RAW}/${setup_file}" -o "$SETUP_DIR/$setup_file"; then
            log_error "Failed to download $setup_file. Server setup was not started."
            exit 1
        fi
        if [ ! -s "$SETUP_DIR/$setup_file" ] || ! bash -n "$SETUP_DIR/$setup_file"; then
            log_error "Downloaded $setup_file is empty or has invalid shell syntax. Server setup was not started."
            exit 1
        fi
    done

    log_info "Running full production setup (system packages, Docker, SSH, firewall, and Tailscale)."
    # Generate secrets here; configure Tailscale HTTPS after account sign-in.
    if ! bash "$SETUP_DIR/setup-prod-server.sh" --actions-user "$DEPLOY_USER" \
        --skip-secrets --skip-tailscale-serve --no-confirm; then
        log_error "Production server setup failed. Resolve the error above before generating secrets."
        exit 1
    fi
)

# =============================================================================
# Step 0: Settings
# =============================================================================
interactive_settings() {
    log_header "Deploy user and GitHub secrets (interactive)"
    printf "This sets up the user that GitHub Actions logs in as over Tailscale, generates\n"
    printf "its SSH key, and prints the secrets to add to the repository. Press Enter to\n"
    printf "keep a default.\n\n"

    ask DEPLOY_USER "Deploy user (a new name creates the user)" "$DEPLOY_USER"
    ask ENVIRONMENT "Environment, for the secret prefix (prod, dev, staging)" "$ENVIRONMENT"
    ask REPO "GitHub repository the secrets are for" "$REPO"
    validate_settings

    printf "\n"
    if confirm "Also rotate root's recovery password and SSH key? This CHANGES the root password: say no if another repo already holds this server's root credentials" N; then
        ROOT_RECOVERY=true
    fi
    if confirm "Also generate generic app secrets (JWT, DB password, ...)? The crypto bot needs none" N; then
        APP_SECRETS=true
    fi

    printf "\n${BOLD}Settings${NC}\n"
    printf "  Deploy user:     %s\n" "$DEPLOY_USER"
    printf "  Secret prefix:   %s_\n" "$ENV_PREFIX"
    printf "  Repository:      %s\n" "$REPO"
    printf "  Root recovery:   %s\n" "$([ "$ROOT_RECOVERY" = true ] && echo "rotate" || echo "leave as is")"
    printf "  App secrets:     %s\n\n" "$([ "$APP_SECRETS" = true ] && echo "generate" || echo "skip")"
    if ! confirm "Continue?" Y; then
        log_info "Nothing changed."
        exit 0
    fi
}

# =============================================================================
# Step 1: Deploy user
# =============================================================================
ensure_deploy_user() {
    if id "$DEPLOY_USER" >/dev/null 2>&1; then
        log_info "User '$DEPLOY_USER' exists"
        return
    fi

    if ! command -v docker >/dev/null 2>&1; then
        # A fresh server: the full setup installs Docker, SSH hardening,
        # the firewall and Tailscale, and creates the deploy user.
        log_warn "User '$DEPLOY_USER' does not exist and Docker is not installed: this looks like a fresh server."
        if ! confirm "Run the full production setup (setup-prod-server.sh) for '$DEPLOY_USER'?" Y; then
            log_error "Cannot continue without the user."
            exit 1
        fi
        setup_production_server
        if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
            log_error "Production setup finished but user '$DEPLOY_USER' is still missing. Cannot generate secrets."
            exit 1
        fi
        log_success "Production server setup completed. Continuing with secrets generation."
        return
    fi

    # A server that is already set up: add the one user, change nothing else.
    log_warn "User '$DEPLOY_USER' does not exist."
    if ! confirm "Create '$DEPLOY_USER' (home directory, bash, key-only login, docker group)?" Y; then
        log_error "Cannot continue without the user."
        exit 1
    fi
    useradd --create-home --shell /bin/bash "$DEPLOY_USER"
    # '*' = no password, but not locked: sshd still accepts its key even
    # with UsePAM off, where a '!'-locked account is refused.
    usermod -p '*' "$DEPLOY_USER"
    log_success "Created user '$DEPLOY_USER' (SSH key login only)"
}

ensure_docker_group() {
    if ! getent group docker >/dev/null 2>&1; then
        log_warn "There is no docker group: install Docker (with the compose plugin) before deploying"
        return
    fi
    if id -nG "$DEPLOY_USER" | tr ' ' '\n' | grep -qx docker; then
        log_info "'$DEPLOY_USER' is in the docker group"
        return
    fi
    # Membership of the docker group is root-equivalent on this host:
    # the deploy cannot build and run containers without it.
    if confirm "Add '$DEPLOY_USER' to the docker group (needed to build and run the bot; root-equivalent)?" Y; then
        usermod -aG docker "$DEPLOY_USER"
        log_success "Added '$DEPLOY_USER' to the docker group"
    else
        log_warn "'$DEPLOY_USER' is not in the docker group: deploys will fail until it is"
    fi
}

check_tools() {
    if ! command -v git >/dev/null 2>&1; then
        log_warn "git is not installed: the deploy pushes the code with git over SSH, so install it"
    fi
    if command -v docker >/dev/null 2>&1 && ! docker compose version >/dev/null 2>&1; then
        log_warn "The docker compose plugin is missing: install docker-compose-plugin"
    fi
}

# =============================================================================
# Step 2: sshd lets the deploy user in
# =============================================================================
SSHD_EFFECTIVE=""
sshd_effective() {
    command -v sshd >/dev/null 2>&1 || return 0
    mkdir -p /run/sshd 2>/dev/null || true
    SSHD_EFFECTIVE="$(sshd -T -C "user=$DEPLOY_USER,host=localhost,addr=100.100.100.100" 2>/dev/null || true)"
}

sshd_values() {
    printf '%s\n' "$SSHD_EFFECTIVE" | awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print }'
}

user_matches_any() {
    local pattern
    for pattern in "$@"; do
        # shellcheck disable=SC2053  # the pattern is a glob on purpose
        if [[ "$DEPLOY_USER" == ${pattern%%@*} ]]; then
            return 0
        fi
    done
    return 1
}

reload_sshd() {
    local unit
    for unit in ssh sshd; do
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            systemctl reload "$unit" && log_success "Reloaded $unit"
            return
        fi
    done
    log_info "sshd is not running as a service now; it reads the change when it next starts"
}

check_ssh_access() {
    local -a allow_users=() allow_groups=() deny_users=() user_groups=()
    local dropin="/etc/ssh/sshd_config.d/60-deploy-$DEPLOY_USER.conf" group

    sshd_effective
    if [ -z "$SSHD_EFFECTIVE" ]; then
        log_warn "Could not read sshd's effective config (sshd -T); check that '$DEPLOY_USER' may log in"
        return
    fi
    mapfile -t allow_users < <(sshd_values allowusers)
    mapfile -t allow_groups < <(sshd_values allowgroups)
    mapfile -t deny_users < <(sshd_values denyusers)
    read -r -a user_groups <<<"$(id -nG "$DEPLOY_USER")"

    if [ "$(sshd_values pubkeyauthentication)" = "no" ]; then
        log_warn "sshd has PubkeyAuthentication no: key logins (what the deploy uses) are off"
    fi
    if [ "${#deny_users[@]}" -gt 0 ] && user_matches_any "${deny_users[@]}"; then
        log_warn "sshd's DenyUsers matches '$DEPLOY_USER': remove it there, or SSH logins fail"
    fi

    if [ "${#allow_users[@]}" -gt 0 ] && ! user_matches_any "${allow_users[@]}"; then
        log_warn "sshd allows only these users: ${allow_users[*]}"
        if ! grep -Eqs '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
            log_warn "Add '$DEPLOY_USER' to the AllowUsers line in /etc/ssh/sshd_config, then: sshd -t && systemctl reload ssh"
        elif confirm "Let '$DEPLOY_USER' in with $dropin (AllowUsers lines add up, so the users above keep access)?" Y; then
            printf '# Written by generate-secrets.sh: the %s deploy user logs in over Tailscale.\nAllowUsers %s\n' \
                "$REPO" "$DEPLOY_USER" >"$dropin"
            chmod 644 "$dropin"
            if ! sshd -t 2>/dev/null; then
                rm -f "$dropin"
                log_error "sshd -t rejected the change; removed $dropin. Add the user by hand."
            else
                local -a after=()
                sshd_effective
                mapfile -t after < <(sshd_values allowusers)
                local u missing=""
                for u in "${allow_users[@]}"; do
                    printf '%s\n' "${after[@]}" | grep -qxF "$u" || missing="$missing $u"
                done
                if [ -n "$missing" ] || ! user_matches_any "${after[@]}"; then
                    rm -f "$dropin"
                    log_error "After the change sshd would not allow:$missing $DEPLOY_USER. Removed $dropin; add the user by hand."
                else
                    log_success "sshd now allows: ${after[*]}"
                    reload_sshd
                fi
            fi
        else
            log_warn "'$DEPLOY_USER' cannot log in over SSH until sshd allows it"
        fi
    fi

    if [ "${#allow_groups[@]}" -gt 0 ]; then
        for group in "${user_groups[@]}"; do
            if user_matches_any_group "$group" "${allow_groups[@]}"; then
                return
            fi
        done
        log_warn "sshd allows only members of: ${allow_groups[*]}"
        group="${allow_groups[0]}"
        if getent group "$group" >/dev/null 2>&1 && confirm "Add '$DEPLOY_USER' to the group '$group'?" Y; then
            usermod -aG "$group" "$DEPLOY_USER"
            log_success "Added '$DEPLOY_USER' to '$group'"
        else
            log_warn "Add '$DEPLOY_USER' to one of those groups, or SSH logins fail"
        fi
    fi
}

user_matches_any_group() {
    local group="$1" pattern
    shift
    for pattern in "$@"; do
        # shellcheck disable=SC2053  # the pattern is a glob on purpose
        if [[ "$group" == $pattern ]]; then
            return 0
        fi
    done
    return 1
}

# The file sshd reads keys from, for the deploy user (AuthorizedKeysFile,
# first entry, with %h, %u, %U and %% expanded).
authorized_keys_path() {
    local path home="$1" uid
    path="$(sshd_values authorizedkeysfile | awk '{print $1}')"
    path="${path:-.ssh/authorized_keys}"
    [ "$path" = "none" ] && path=".ssh/authorized_keys"
    uid="$(id -u "$DEPLOY_USER")"
    path="${path//%%/$'\001'}"
    path="${path//%h/$home}"
    path="${path//%u/$DEPLOY_USER}"
    path="${path//%U/$uid}"
    path="${path//$'\001'/%}"
    case "$path" in
        /*) printf '%s' "$path" ;;
        *) printf '%s/%s' "$home" "$path" ;;
    esac
}

# =============================================================================
# Start
# =============================================================================
if [ "$(id -u)" -ne 0 ]; then
    log_error "Please run this script with sudo"
    exit 1
fi

validate_settings
if [ "$INTERACTIVE" = true ]; then
    interactive_settings
fi

log_header "Secrets Generation for ${ENV_PREFIX} Environment"
log_info "Deploy user: $DEPLOY_USER   Repository: $REPO   Prefix: ${ENV_PREFIX}_"
printf "\n"

log_info "Step 1/5: Deploy user..."
ensure_deploy_user
ensure_docker_group
check_tools
DEPLOY_HOME="$(getent passwd "$DEPLOY_USER" | cut -d: -f6)"
DEPLOY_GROUP="$(id -gn "$DEPLOY_USER")"
if [ -z "$DEPLOY_HOME" ] || [ ! -d "$DEPLOY_HOME" ]; then
    log_error "'$DEPLOY_USER' has no home directory"
    exit 1
fi
printf "\n"

log_info "Step 2/5: SSH access for '$DEPLOY_USER'..."
check_ssh_access
printf "\n"

for tool in openssl ssh-keygen; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        log_error "$tool is not installed. Please install it first."
        exit 1
    fi
done

# =============================================================================
# Step 3: Server information
# =============================================================================
log_info "Step 3/5: Detecting server information..."

SERVER_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
SERVER_IP="${SERVER_IP:-unknown}"
log_info "Server IP: $SERVER_IP"

# The source address of outbound traffic, read from the routing table (no
# request leaves the server). This is the IP an exchange API key's
# whitelist must allow; Docker's default bridge network egresses over IPv4.
PUBLIC_IPV4=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1 || true)
case "$PUBLIC_IPV4" in
    "" | 10.* | 192.168.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 100.6[4-9].* | 100.[7-9][0-9].* | 100.1[01][0-9].* | 100.12[0-7].*)
        log_warn "Outbound IPv4 is '${PUBLIC_IPV4:-none}', not public (NAT or an exit node): check it with curl -4 https://ifconfig.me"
        PUBLIC_IPV4_NOTE="not detected"
        ;;
    *)
        log_success "Public IPv4 (for API key whitelists): $PUBLIC_IPV4"
        PUBLIC_IPV4_NOTE="$PUBLIC_IPV4"
        ;;
esac
PUBLIC_IPV6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | sed -n 's/.* src \([0-9a-f:]*\).*/\1/p' | head -n 1 || true)
[ -n "$PUBLIC_IPV6" ] && log_info "Public IPv6: $PUBLIC_IPV6 (Docker containers do not use it by default)"

TAILSCALE_IP=""
if command -v tailscale >/dev/null 2>&1; then
    TAILSCALE_IP=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
    if [ -n "$TAILSCALE_IP" ]; then
        log_success "Tailscale IP detected: $TAILSCALE_IP"
    else
        log_warn "Tailscale is installed but not connected"
        log_warn "Run 'sudo tailscale up' to connect to your tailnet"
    fi
else
    log_warn "Tailscale not installed"
fi

# The port sshd really uses (drop-ins in sshd_config.d included).
SSH_PORT="$(sshd_values port | head -n 1)"
if [ -z "$SSH_PORT" ]; then
    SSH_PORT=$(grep -hE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}' | head -n 1 || true)
fi
SSH_PORT="${SSH_PORT:-22}"
log_info "SSH Port: $SSH_PORT"

HOSTNAME=$(hostname 2>/dev/null || echo "server")
log_info "Hostname: $HOSTNAME"
printf "\n"

# =============================================================================
# Step 4: SSH key for the deploy user
# =============================================================================
log_info "Step 4/5: SSH key for '$DEPLOY_USER'..."

SSH_DIR="$DEPLOY_HOME/.ssh"
install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_GROUP" "$SSH_DIR"

if [ -f "$SSH_DIR/id_ed25519" ]; then
    if [ "$INTERACTIVE" = true ]; then
        log_warn "'$DEPLOY_USER' already has an SSH key"
        if confirm "Regenerate it? The old key stops working, so update ${ENV_PREFIX}_SSH_KEY everywhere it is set" N; then
            OLD_PUB_KEY=$(cat "$SSH_DIR/id_ed25519.pub" 2>/dev/null || true)
            rm -f "$SSH_DIR/id_ed25519" "$SSH_DIR/id_ed25519.pub"
        else
            log_info "Using existing SSH key"
        fi
    else
        log_info "Using existing SSH key"
    fi
fi

if [ ! -f "$SSH_DIR/id_ed25519" ]; then
    ssh-keygen -q -t ed25519 -f "$SSH_DIR/id_ed25519" -N "" -C "$DEPLOY_USER@$HOSTNAME-$(date +%Y%m%d)"
    chown "$DEPLOY_USER:$DEPLOY_GROUP" "$SSH_DIR/id_ed25519" "$SSH_DIR/id_ed25519.pub"
    chmod 600 "$SSH_DIR/id_ed25519"
    chmod 644 "$SSH_DIR/id_ed25519.pub"
    log_success "SSH key generated"
fi

SSH_PRIVATE_KEY=$(cat "$SSH_DIR/id_ed25519")
SSH_PUBLIC_KEY=$(cat "$SSH_DIR/id_ed25519.pub")

# Authorize the key where sshd looks for it.
AUTH_KEYS="$(authorized_keys_path "$DEPLOY_HOME")"
AUTH_DIR="$(dirname "$AUTH_KEYS")"
AUTH_IN_HOME=false
case "$AUTH_KEYS" in "$DEPLOY_HOME"/*) AUTH_IN_HOME=true ;; esac
if [ ! -f "$AUTH_KEYS" ]; then
    if [ ! -d "$AUTH_DIR" ]; then
        if [ "$AUTH_IN_HOME" = true ]; then
            install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_GROUP" "$AUTH_DIR"
        else
            # A shared directory (AuthorizedKeysFile /etc/ssh/keys/%u, say):
            # every user's sshd session must be able to read through it.
            install -d -m 755 "$AUTH_DIR"
        fi
    fi
    install -m 600 -o "$DEPLOY_USER" -g "$DEPLOY_GROUP" /dev/null "$AUTH_KEYS"
fi
if [ -n "${OLD_PUB_KEY:-}" ]; then
    # Remove the replaced key, so it cannot log in any more. Rewritten in
    # place, so the file keeps its owner and mode.
    grep -vxF "$OLD_PUB_KEY" "$AUTH_KEYS" >"$AUTH_KEYS.tmp" || true
    cat "$AUTH_KEYS.tmp" >"$AUTH_KEYS"
    rm -f "$AUTH_KEYS.tmp"
    log_info "Old public key removed from $AUTH_KEYS"
fi
if grep -qxF "$SSH_PUBLIC_KEY" "$AUTH_KEYS" 2>/dev/null; then
    log_info "Public key already in $AUTH_KEYS"
else
    printf '%s\n' "$SSH_PUBLIC_KEY" >>"$AUTH_KEYS"
    log_success "Public key added to $AUTH_KEYS"
fi
if [ "$AUTH_IN_HOME" = true ]; then
    # sshd's StrictModes ignores a key file others can write to.
    chown "$DEPLOY_USER:$DEPLOY_GROUP" "$AUTH_KEYS"
    chmod 600 "$AUTH_KEYS"
fi
printf "\n"

# =============================================================================
# Step 4b (optional): Root recovery credentials
# =============================================================================
# The break-glass path for when the deploy user or sshd is broken. The key is
# installed first and password authentication for root over SSH is left
# untouched, so this step can never be the thing that locks the box out.
ROOT_PASSWORD=""
ROOT_SSH_PRIVATE_KEY=""
if [ "$ROOT_RECOVERY" = true ]; then
    log_info "Step 4b: Root recovery credentials..."
    ROOT_SSH_DIR="/root/.ssh"
    install -d -m 700 "$ROOT_SSH_DIR"
    if [ -f "$ROOT_SSH_DIR/id_ed25519" ]; then
        log_info "Root SSH key already exists; keeping it"
    else
        ssh-keygen -q -t ed25519 -N "" -C "root@$HOSTNAME-$(date +%Y%m%d)" -f "$ROOT_SSH_DIR/id_ed25519"
        log_success "Root SSH key generated"
    fi
    chmod 600 "$ROOT_SSH_DIR/id_ed25519"
    chmod 644 "$ROOT_SSH_DIR/id_ed25519.pub"
    [ -f "$ROOT_SSH_DIR/authorized_keys" ] || install -m 600 /dev/null "$ROOT_SSH_DIR/authorized_keys"
    ROOT_PUB_KEY=$(cat "$ROOT_SSH_DIR/id_ed25519.pub")
    if grep -qxF "$ROOT_PUB_KEY" "$ROOT_SSH_DIR/authorized_keys" 2>/dev/null; then
        log_info "Root public key already authorised"
    else
        printf '%s\n' "$ROOT_PUB_KEY" >>"$ROOT_SSH_DIR/authorized_keys"
        log_success "Root public key authorised"
    fi
    ROOT_SSH_PRIVATE_KEY=$(cat "$ROOT_SSH_DIR/id_ed25519")

    # The root password is for console and provider recovery consoles (Lish, Pi
    # keyboard), not for SSH. sshd is deliberately not reconfigured here: enabling
    # root password login over the network would trade a recovery path for a much
    # larger attack surface.
    ROOT_PASSWORD=$(generate_password)
    if printf 'root:%s\n' "$ROOT_PASSWORD" | chpasswd 2>/dev/null; then
        log_success "Root password set (console recovery only)"
    else
        log_warn "Could not set the root password; recording the generated value anyway"
    fi
    log_info "sshd PermitRootLogin: $(sshd_values permitrootlogin | head -n 1)"
    printf "\n"
else
    log_info "Root recovery credentials: left as they are (--root-recovery rotates them)"
fi

# =============================================================================
# Step 4c (optional): Application secrets
# =============================================================================
if [ "$APP_SECRETS" = true ]; then
    log_info "Step 4c: Generating application secrets..."
    JWT_SECRET=$(generate_hex_secret 64)
    ENCRYPTION_KEY=$(generate_hex_secret 32)
    API_KEY=$(generate_base64_secret 32)
    DB_PASSWORD=$(generate_password)
    SESSION_SECRET=$(generate_hex_secret 32)
    WEBHOOK_SECRET=$(generate_hex_secret 32)
    ADMIN_PASSWORD=$(generate_password)
    log_success "Application secrets generated"
    printf "\n"
fi

# =============================================================================
# Step 5: Save and print
# =============================================================================
log_info "Step 5/5: Saving credentials..."

# One file per GitHub secret, holding exactly the value: `gh secret set NAME < file`.
SECRETS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/github-secrets-${DEPLOY_USER}-XXXXXX")
put_secret() { printf '%s' "$2" >"$SECRETS_DIR/$1"; }
put_secret "${ENV_PREFIX}_SSH_KEY" "$SSH_PRIVATE_KEY"$'\n'
put_secret "${ENV_PREFIX}_SSH_USER" "$DEPLOY_USER"
put_secret "${ENV_PREFIX}_SSH_PORT" "$SSH_PORT"
if [ -n "$TAILSCALE_IP" ]; then
    put_secret "${ENV_PREFIX}_TAILSCALE_IP" "$TAILSCALE_IP"
fi
if [ "$ROOT_RECOVERY" = true ]; then
    put_secret "${ENV_PREFIX}_ROOT_PASSWORD" "$ROOT_PASSWORD"
    put_secret "${ENV_PREFIX}_ROOT_SSH_KEY" "$ROOT_SSH_PRIVATE_KEY"$'\n'
fi
if [ "$APP_SECRETS" = true ]; then
    put_secret "${ENV_PREFIX}_JWT_SECRET" "$JWT_SECRET"
    put_secret "${ENV_PREFIX}_ENCRYPTION_KEY" "$ENCRYPTION_KEY"
    put_secret "${ENV_PREFIX}_API_KEY" "$API_KEY"
    put_secret "${ENV_PREFIX}_DB_PASSWORD" "$DB_PASSWORD"
    put_secret "${ENV_PREFIX}_SESSION_SECRET" "$SESSION_SECRET"
    put_secret "${ENV_PREFIX}_WEBHOOK_SECRET" "$WEBHOOK_SECRET"
    put_secret "${ENV_PREFIX}_ADMIN_PASSWORD" "$ADMIN_PASSWORD"
fi

CREDENTIALS_FILE=$(mktemp "${TMPDIR:-/tmp}/server_credentials_XXXXXXXX.txt")
{
    cat <<EOF
# =============================================================================
# Server Credentials
# Generated: $(date)
# Hostname: $HOSTNAME
# Server IP: $SERVER_IP
# Public IPv4 (API key whitelists): $PUBLIC_IPV4_NOTE
# Tailscale IP: ${TAILSCALE_IP:-Not configured}
# SSH Port: $SSH_PORT
# Deploy user: $DEPLOY_USER
# Repository: $REPO
# =============================================================================

# =============================================================================
# SSH & DEPLOYMENT SECRETS
# =============================================================================

${ENV_PREFIX}_TAILSCALE_IP=${TAILSCALE_IP:-CONFIGURE_TAILSCALE_FIRST}
${ENV_PREFIX}_SSH_PORT=$SSH_PORT
${ENV_PREFIX}_SSH_USER=$DEPLOY_USER

# ${ENV_PREFIX}_SSH_KEY (copy entire block including BEGIN and END lines)
$SSH_PRIVATE_KEY

# SSH Public Key (in $AUTH_KEYS)
$SSH_PUBLIC_KEY
EOF
    if [ "$ROOT_RECOVERY" = true ]; then
        cat <<EOF

# =============================================================================
# ROOT RECOVERY (console / Lish only; sshd is not reconfigured by this script)
# =============================================================================

# Root password. Use it on a physical console or the provider's recovery
# console. It is NOT for SSH: root password login over the network stays off.
${ENV_PREFIX}_ROOT_PASSWORD=$ROOT_PASSWORD

# ${ENV_PREFIX}_ROOT_SSH_KEY (break-glass access when the deploy user is broken)
$ROOT_SSH_PRIVATE_KEY
EOF
    fi
    if [ "$APP_SECRETS" = true ]; then
        cat <<EOF

# =============================================================================
# APPLICATION SECRETS
# =============================================================================

${ENV_PREFIX}_JWT_SECRET=$JWT_SECRET
${ENV_PREFIX}_ENCRYPTION_KEY=$ENCRYPTION_KEY
${ENV_PREFIX}_API_KEY=$API_KEY
${ENV_PREFIX}_DB_PASSWORD=$DB_PASSWORD
${ENV_PREFIX}_SESSION_SECRET=$SESSION_SECRET
${ENV_PREFIX}_WEBHOOK_SECRET=$WEBHOOK_SECRET
${ENV_PREFIX}_ADMIN_PASSWORD=$ADMIN_PASSWORD
EOF
    fi
    cat <<EOF

# =============================================================================
# GITHUB SECRETS: https://github.com/$REPO/settings/secrets/actions
# =============================================================================
# One file per secret, value only, in $SECRETS_DIR:
#   gh secret set NAME --repo $REPO < $SECRETS_DIR/NAME
#
# ${ENV_PREFIX}_TAILSCALE_IP | ${TAILSCALE_IP:-YOUR_TAILSCALE_IP}
# ${ENV_PREFIX}_SSH_PORT     | $SSH_PORT
# ${ENV_PREFIX}_SSH_USER     | $DEPLOY_USER
# ${ENV_PREFIX}_SSH_KEY      | (entire private key above)
# =============================================================================
EOF
} >"$CREDENTIALS_FILE"

log_success "Credentials saved to: $CREDENTIALS_FILE"
log_success "One file per GitHub secret in: $SECRETS_DIR"
printf "\n"

# =============================================================================
# Optional: store the secrets with gh
# =============================================================================
push_github_secrets() {
    local file name count=0
    for file in "$SECRETS_DIR"/*; do
        name="$(basename "$file")"
        if gh secret set "$name" --repo "$REPO" <"$file" >/dev/null; then
            log_success "Set $name on $REPO"
            count=$((count + 1))
        else
            log_error "gh could not set $name"
        fi
    done
    log_info "$count secret(s) stored on $REPO"
}

GH_READY=false
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    GH_READY=true
fi
if [ "$SET_GH_SECRETS" = true ] && [ "$GH_READY" != true ]; then
    log_warn "--set-github-secrets: gh is not installed or not logged in for root; skipping"
fi
if [ "$GH_READY" = true ]; then
    if [ "$SET_GH_SECRETS" = true ] || confirm "gh is logged in here: store the ${ENV_PREFIX}_* secrets on $REPO now?" N; then
        push_github_secrets
        printf "\n"
    fi
fi

# =============================================================================
# CI Output Mode - Machine Readable Format
# =============================================================================
if [ "$CI_OUTPUT" = true ]; then
    log_header "CI OUTPUT - Copy Below This Line"

    printf "::group::GitHub Secrets for %s Environment (Add these to your repository)\n" "$ENV_PREFIX"
    printf "\n=== %s_SSH_KEY (copy entire key including BEGIN/END lines) ===\n" "$ENV_PREFIX"
    printf "%s\n" "$SSH_PRIVATE_KEY"
    printf "\n=== %s_SSH_PORT ===\n" "$ENV_PREFIX"
    printf "%s\n" "$SSH_PORT"
    printf "\n=== %s_TAILSCALE_IP ===\n" "$ENV_PREFIX"
    printf "%s\n" "${TAILSCALE_IP:-CONFIGURE_TAILSCALE_FIRST}"
    printf "\n=== %s_SSH_USER ===\n" "$ENV_PREFIX"
    printf "%s\n" "$DEPLOY_USER"
    if [ "$ROOT_RECOVERY" = true ]; then
        printf "\n=== %s_ROOT_PASSWORD ===\n" "$ENV_PREFIX"
        printf "%s\n" "$ROOT_PASSWORD"
        printf "\n=== %s_ROOT_SSH_KEY (copy entire key including BEGIN/END lines) ===\n" "$ENV_PREFIX"
        printf "%s\n" "$ROOT_SSH_PRIVATE_KEY"
    fi

    # Preserve the output names used by older calling workflows.
    printf "\nLegacy aliases for older workflows:\n"
    printf "\n=== %s_HOST ===\n" "$ENV_PREFIX"
    printf "%s\n" "${TAILSCALE_IP:-CONFIGURE_TAILSCALE_FIRST}"
    printf "\n=== %s_USER ===\n" "$ENV_PREFIX"
    printf "%s\n" "$DEPLOY_USER"

    printf "\n=== SSH_PUBLIC_KEY (for reference) ===\n"
    printf "%s\n" "$SSH_PUBLIC_KEY"
    printf "::endgroup::\n"

    if [ "$APP_SECRETS" = true ]; then
        printf "::group::Application Secrets (%s)\n" "$ENV_PREFIX"
        printf "%s_JWT_SECRET=%s\n" "$ENV_PREFIX" "$JWT_SECRET"
        printf "%s_ENCRYPTION_KEY=%s\n" "$ENV_PREFIX" "$ENCRYPTION_KEY"
        printf "%s_API_KEY=%s\n" "$ENV_PREFIX" "$API_KEY"
        printf "%s_DB_PASSWORD=%s\n" "$ENV_PREFIX" "$DB_PASSWORD"
        printf "%s_SESSION_SECRET=%s\n" "$ENV_PREFIX" "$SESSION_SECRET"
        printf "%s_WEBHOOK_SECRET=%s\n" "$ENV_PREFIX" "$WEBHOOK_SECRET"
        printf "%s_ADMIN_PASSWORD=%s\n" "$ENV_PREFIX" "$ADMIN_PASSWORD"
        printf "::endgroup::\n"
    fi

    printf "\n::group::GitHub Actions Environment Variables (%s)\n" "$ENV_PREFIX"
    printf "%s_TAILSCALE_IP=%s\n" "$ENV_PREFIX" "${TAILSCALE_IP:-NOT_CONFIGURED}"
    printf "%s_SSH_PORT=%s\n" "$ENV_PREFIX" "$SSH_PORT"
    printf "%s_SSH_USER=%s\n" "$ENV_PREFIX" "$DEPLOY_USER"
    printf "%s_HOSTNAME=%s\n" "$ENV_PREFIX" "$HOSTNAME"
    printf "%s_SERVER_IP=%s\n" "$ENV_PREFIX" "$SERVER_IP"
    printf "%s_PUBLIC_IPV4=%s\n" "$ENV_PREFIX" "$PUBLIC_IPV4_NOTE"
    printf "ENVIRONMENT=%s\n" "$ENVIRONMENT"
    printf "::endgroup::\n"

    # Create summary file for GitHub Actions
    SUMMARY_FILE=$(mktemp "${TMPDIR:-/tmp}/setup_summary_XXXXXXXX.txt")
    cat >"$SUMMARY_FILE" <<EOF
## Server Setup Complete ($ENV_PREFIX Environment)

| Property | Value |
|----------|-------|
| Environment | $ENV_PREFIX |
| Hostname | $HOSTNAME |
| Server IP | $SERVER_IP |
| Public IPv4 | $PUBLIC_IPV4_NOTE |
| Tailscale IP | ${TAILSCALE_IP:-Not configured} |
| SSH Port | $SSH_PORT |
| SSH User | $DEPLOY_USER |

### Required GitHub Secrets

| Secret Name | Description |
|-------------|-------------|
| ${ENV_PREFIX}_SSH_KEY | SSH private key for '$DEPLOY_USER' |
| ${ENV_PREFIX}_SSH_PORT | $SSH_PORT |
| ${ENV_PREFIX}_TAILSCALE_IP | ${TAILSCALE_IP:-Your Tailscale IP} |
| ${ENV_PREFIX}_SSH_USER | $DEPLOY_USER |

### Generated Secrets

These have been saved to \`$CREDENTIALS_FILE\` on the server.

### SSH Public Key

\`\`\`
$SSH_PUBLIC_KEY
\`\`\`
EOF

    # Step outputs, when a workflow runs this script itself.
    {
        printf "environment=%s\n" "$ENVIRONMENT"
        printf "env_prefix=%s\n" "$ENV_PREFIX"
        printf "tailscale_ip=%s\n" "${TAILSCALE_IP:-NOT_CONFIGURED}"
        printf "ssh_port=%s\n" "$SSH_PORT"
        printf "ssh_user=%s\n" "$DEPLOY_USER"
        printf "hostname=%s\n" "$HOSTNAME"
        printf "credentials_file=%s\n" "$CREDENTIALS_FILE"
        printf "summary_file=%s\n" "$SUMMARY_FILE"
    } >"${GITHUB_OUTPUT:-/dev/null}"
    # Legacy form, for callers that parse this script's output over SSH.
    printf "::set-output name=environment::%s\n" "$ENVIRONMENT"
    printf "::set-output name=env_prefix::%s\n" "$ENV_PREFIX"
    printf "::set-output name=tailscale_ip::%s\n" "${TAILSCALE_IP:-NOT_CONFIGURED}"
    printf "::set-output name=ssh_port::%s\n" "$SSH_PORT"
    printf "::set-output name=ssh_user::%s\n" "$DEPLOY_USER"
    printf "::set-output name=hostname::%s\n" "$HOSTNAME"
    printf "::set-output name=credentials_file::%s\n" "$CREDENTIALS_FILE"
    printf "::set-output name=summary_file::%s\n" "$SUMMARY_FILE"

else
    # =============================================================================
    # Interactive Output Mode
    # =============================================================================
    log_header "Credentials Generated Successfully!"

    printf "${BOLD}${YELLOW}⚠  IMPORTANT: Secure the credentials file${NC}\n"
    printf "   Location: ${CYAN}%s${NC}\n" "$CREDENTIALS_FILE"
    printf "   Per-secret files: ${CYAN}%s${NC}\n\n" "$SECRETS_DIR"

    log_header "GitHub Secrets Setup"

    printf "${BOLD}1. Open the repository's Actions secrets:${NC}\n"
    printf "   ${CYAN}https://github.com/%s/settings/secrets/actions${NC}\n\n" "$REPO"

    printf "${BOLD}2. Add these secrets (generated here):${NC}\n\n"
    printf "   ${YELLOW}%s_TAILSCALE_IP${NC}  ${CYAN}%s${NC}\n" "$ENV_PREFIX" "${TAILSCALE_IP:-⚠️ CONFIGURE TAILSCALE FIRST}"
    printf "   ${YELLOW}%s_SSH_PORT${NC}      ${CYAN}%s${NC}\n" "$ENV_PREFIX" "$SSH_PORT"
    printf "   ${YELLOW}%s_SSH_USER${NC}      ${CYAN}%s${NC}\n" "$ENV_PREFIX" "$DEPLOY_USER"
    printf "   ${YELLOW}%s_SSH_KEY${NC}       the whole private key:  ${CYAN}sudo cat %s/%s_SSH_KEY${NC}\n" "$ENV_PREFIX" "$SECRETS_DIR" "$ENV_PREFIX"
    if [ "$ROOT_RECOVERY" = true ]; then
        printf "   ${YELLOW}%s_ROOT_PASSWORD${NC} / ${YELLOW}%s_ROOT_SSH_KEY${NC}  in the credentials file (store them, do not use them in CI)\n" "$ENV_PREFIX" "$ENV_PREFIX"
    fi
    printf "\n   %s_SSH_USER and %s_SSH_PORT can be variables instead of secrets where the workflow\n" "$ENV_PREFIX" "$ENV_PREFIX"
    printf "   reads both (this repo's does): GitHub masks a secret's value everywhere in the logs.\n\n"

    printf "${BOLD}3. And these, which come from elsewhere:${NC}\n\n"
    printf "   ${YELLOW}TAILSCALE_OAUTH_CLIENT_ID${NC}, ${YELLOW}TAILSCALE_OAUTH_SECRET${NC}\n"
    printf "      Tailscale admin, Settings, OAuth clients (auth_keys write, tag:ci).\n"
    printf "      Your other deploy repos use the same pair. The tailnet ACL must let tag:ci reach this host on port %s.\n" "$SSH_PORT"
    printf "   ${YELLOW}KRAKEN_API_KEY${NC}, ${YELLOW}KRAKEN_API_SECRET${NC}\n"
    printf "      A key for this server only. Permissions: Query Funds, Query Open Orders & Trades,\n"
    printf "      Query Closed Orders & Trades, Query Ledger Entries, Create & Modify Orders,\n"
    printf "      Cancel & Close Orders. Never Withdraw. IP whitelist: ${CYAN}%s${NC}\n" "$PUBLIC_IPV4_NOTE"
    printf "   ${YELLOW}CRYPTO_DISCORD_WEBHOOK_URL${NC} (required for live deploys) the bot's Discord reports\n"
    printf "   ${YELLOW}DISCORD_WEBHOOK_URL${NC} CI and deploy notifications\n\n"

    printf "${BOLD}4. And this variable (Variables tab, same page):${NC}\n\n"
    printf "   ${YELLOW}CRYPTO_BOT_MODE${NC}  dry-run until the old bot is stopped and its state imported, then live\n\n"

    if [ "$GH_READY" != true ]; then
        printf "With the gh CLI logged in as root, every generated secret in one go:\n"
        printf "   ${CYAN}for f in %s/*; do gh secret set \"\$(basename \"\$f\")\" --repo %s < \"\$f\"; done${NC}\n\n" "$SECRETS_DIR" "$REPO"
    fi

    log_header "Quick Commands"

    printf "View full credentials file:\n"
    printf "   ${CYAN}sudo cat %s${NC}\n\n" "$CREDENTIALS_FILE"
    printf "Test SSH as the deploy user (from another machine on the tailnet):\n"
    printf "   ${CYAN}ssh -i <the private key> -p %s %s@%s 'docker ps'${NC}\n\n" "$SSH_PORT" "$DEPLOY_USER" "${TAILSCALE_IP:-TAILSCALE_IP}"

    log_header "Security Best Practices"

    printf "${YELLOW}✓${NC} Delete both once the secrets are in GitHub:\n"
    printf "   ${CYAN}sudo rm -rf %s %s${NC}\n" "$CREDENTIALS_FILE" "$SECRETS_DIR"
    printf "${YELLOW}✓${NC} '%s' is in the docker group, which is root-equivalent on this host: guard its key\n" "$DEPLOY_USER"
    printf "${YELLOW}✓${NC} Never commit secrets to version control\n"
    printf "${YELLOW}✓${NC} Rotate secrets periodically (run this again and answer yes to regenerate)\n"
    printf "\n"
fi

log_success "Secrets generation complete!"
printf "\n"

exit 0
