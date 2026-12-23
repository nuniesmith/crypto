# crypto

A long-term Kraken spot bot in Rust, and everything needed to run it on
**princess**, a 1 GB Linode. A push to `main` tests the code, then a GitHub
Actions job joins the tailnet, SSHes to princess as a deploy user, compiles the
bot there into a Docker image and restarts the container. There is no web UI:
the bot writes a plain-text log and nothing else.

The bot itself (the policy, the order rules, the research behind them) is
described in [src/README.md](src/README.md). The live runbook is
[src/docs/live.md](src/docs/live.md).

| | |
|---|---|
| Host | princess (Linode Nanode: 1 GB RAM, 1 vCPU), which also runs the 7gram.xyz nginx edge |
| Container | `crypto-bot`, compose project `crypto`, in the deploy user's `~/crypto` |
| Image | `crypto-bot:latest`, built on princess from this repo (`docker/Dockerfile`) |
| Mode | the repo variable `CRYPTO_BOT_MODE`: `dry-run` (default), `live` or `paper` |
| State | `~/crypto-data/paper/`: `state.json`, `journal.jsonl`, `balances.json` |
| Logs | `docker compose logs -f crypto-bot` in `~/crypto`, timestamps in UTC |
| Health | the loop keeps writing its files: `balances.json` (live) or `state.json`, at most 10 minutes old |

## How a deploy works

1. A push to `main` runs [`ci-cd.yml`](.github/workflows/ci-cd.yml). Changes to Markdown or docs alone do not.
2. **Test:** rustfmt, clippy, the bot's tests, shellcheck and the compose file. Pull requests stop here.
3. **Deploy:**
   1. The runner joins the tailnet and SSHes to princess as `SSH_USER`.
   2. It pushes the commit straight into `~/crypto`, so princess needs no GitHub access.
   3. It runs [`scripts/deploy.sh`](scripts/deploy.sh) there, which:
      - writes `~/crypto/.env` (mode 600) from the repo's secrets and variables;
      - builds a new image while the old container keeps trading;
      - recreates the container and waits for its healthcheck;
      - tags the image `crypto-bot:last-good`.
4. **If it fails:** a failed build changes nothing on princess. A failed healthcheck leaves the new container in place, and the job fails with the reason. Actions → Run workflow → `rollback` returns to the last image that passed.

The repo is public, so its workflow logs are too. The deploy prints only the
container's status and the entrypoint's messages. The bot's own log lines,
which carry deposits, balances and orders, stay on princess.

## First-time setup

### 1. princess

Docker with the compose plugin, and git, are already there for the nginx edge.
The bot needs:

- **Memory.** The first build compiles about 200 crates, one `rustc` at a time. Its measured peak was about 980 MB inside a 1 GB limit. Linode images come with a 512 MB swap disk; add a 2 GB swap file so the build cannot squeeze nginx:

  ```bash
  sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile
  ```

  ```bash
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
  ```

- **Disk.** About 3 GB: the Rust build image (1.2 GB) and the build cache. `docker builder prune` frees the cache; the next build then starts cold.

### 2. The deploy user and its secrets

On princess, with sudo:

```bash
curl -fsSLO https://raw.githubusercontent.com/nuniesmith/crypto/main/scripts/generate-secrets.sh
less generate-secrets.sh
sudo bash generate-secrets.sh
```

Read the script first: it runs as root. Run in a terminal with no options, it
is interactive:

1. It asks for the deploy user (default `actions`). A dedicated user such as `crypto` keeps this repo's key and checkout apart from the edge's deploy.
2. It creates the user if it is missing: home directory, bash, key-only login (no password), and the docker group. The docker group is root-equivalent on that host.
3. If sshd has `AllowUsers` or `AllowGroups`, it adds the user. It writes `/etc/ssh/sshd_config.d/60-deploy-<user>.conf`, checks with `sshd -t` that every user allowed before still is, then reloads sshd.
4. It generates the user's ed25519 key and authorizes it, honouring a custom `AuthorizedKeysFile`.
5. It prints princess's Tailscale IP, its SSH port, and its public IPv4 (for the Kraken whitelist).
6. It saves every value to a root-only credentials file, plus one file per secret for `gh secret set NAME < file`. If `gh` is logged in for root, it can set them directly.

Answer no to the root-recovery question unless no other repo holds princess's
root credentials: it changes the root password. Delete both outputs once the
secrets are in GitHub. Run the script again to rotate the key.

Non-interactive: `sudo bash generate-secrets.sh --user crypto --no-confirm`.
`--help` lists the options.

### 3. GitHub secrets and variables

Settings → Secrets and variables → Actions, or with `gh` from your machine:
`gh secret set NAME --repo nuniesmith/crypto` and
`gh variable set NAME --body VALUE --repo nuniesmith/crypto`.

| Name | Kind | Value |
|---|---|---|
| `PRINCESS_TAILSCALE_IP` | secret | princess's tailnet IPv4 |
| `SSH_KEY` | secret | the deploy user's private key, the whole file |
| `SSH_USER` | variable or secret | the deploy user (default `actions`) |
| `SSH_PORT` | variable or secret | sshd's port (default 22) |
| `TAILSCALE_OAUTH_CLIENT_ID`, `TAILSCALE_OAUTH_SECRET` | secret | the Tailscale OAuth client your other deploy repos use (`tag:ci`) |
| `KRAKEN_API_KEY`, `KRAKEN_API_SECRET` | secret | princess's own Kraken key (below) |
| `CRYPTO_DISCORD_WEBHOOK_URL` | secret, required for live deploys | private bot reports and live activity, including order IDs and amounts |
| `DISCORD_WEBHOOK_URL` | secret | CI, deployment and rollback results. A delivery failure fails the notification job only. |
| `CRYPTO_BOT_MODE` | variable | `dry-run` until the cutover, then `live` |
| `CRYPTO_BOT_ALLOW_FRESH_LIVE` | variable, normally unset | `1` only to start live without an imported state |
| `RUST_LOG` | variable, optional | default `info` |

Notes:

- **User and port can be variables.** GitHub hides a secret's value everywhere in the log, so a secret user named `crypto` would print every "crypto" as `***`. Variables are not hidden.
- **The tailnet policy** must let `tag:ci` reach princess on the SSH port.
- **Tailscale SSH.** If princess runs it (`tailscale up --ssh`), the tailnet's SSH rules decide who logs in, not the key.

### 4. Kraken API key

Make a **new key for princess**. Don't reuse the key of the bot that trades on
oryx: two programs on one key break each other's nonces, which is hard rule 3
in [AGENTS.md](AGENTS.md).

- **Permissions:** Query Funds, Query Open Orders & Trades, Query Closed Orders & Trades, Query Ledger Entries, Create & Modify Orders, Cancel/Close Orders. Nothing else: never Withdraw Funds.
- **IP whitelist:** princess's public IPv4, as `generate-secrets.sh` printed it. To check it on princess: `ip -4 route get 1.1.1.1` shows it after `src`. The container reaches Kraken over IPv4, because Docker's default network has no IPv6, so the IPv4 address is the one to allow.
- Store the key as the `KRAKEN_API_KEY` and `KRAKEN_API_SECRET` secrets.

### 5. First deploy: dry-run

With `CRYPTO_BOT_MODE` unset or `dry-run`, start the workflow: push to `main`,
or use Actions → 🪙 Crypto Bot CI/CD → Run workflow. The first build takes a
while on one vCPU; later ones recompile only the bot. Then, on princess:

```bash
cd ~/crypto && docker compose logs -f crypto-bot
```

A dry run reads the real wallet with princess's key, logs the regimes and what
it would do, and places nothing. If the deploy warns that the bot cannot read
the Kraken balance, the log says why: a wrong key, a missing permission, or an
IP the key's whitelist doesn't allow. Leave `CRYPTO_DISCORD_WEBHOOK_URL` unset
until the cutover: a dry run posts "paper" reports.

## Cutover from oryx

Today the live trader is `fks-bot-crypto-regime`, run by the FKS spawner on
oryx. **Never let two bots trade the account:** in October 2026 two of them
double-invested a deposit. The princess bot goes live with the oryx bot's
state, so it keeps the deposit baseline, the ledger and the P&L history.

1. **Watch the dry run.** Run princess in dry-run for at least one hourly work tick. The wallet is read without warnings, and the regimes match oryx's.
2. **Stop the oryx bot for good.**
   - Stop it through the spawner, then check that `docker ps` on oryx no longer lists `fks-bot-crypto-regime`.
   - In the fks repo, rename `bots/crypto-regime.yaml` to `bots/crypto-regime.yaml.disabled`, so neither botsync nor its restart policy brings it back.
3. **Copy its state to princess.**
   1. On oryx:

      ```bash
      sudo tar -C /var/lib/docker/volumes/fks-bot-state-crypto-regime/_data/data -czf /tmp/crypto-paper.tgz paper
      ```

   2. Copy the archive to princess over the tailnet, with `scp` as yourself.
   3. On princess, as the deploy user:

      ```bash
      cd ~/crypto && docker compose stop crypto-bot
      ```

      ```bash
      mv ~/crypto-data/paper ~/crypto-data/paper.dry-run
      ```

      ```bash
      tar -C ~/crypto-data -xzf /tmp/crypto-paper.tgz
      ```

      ```bash
      grep -o -E '"(mode|policy_version)": *("[^"]*"|[0-9]+)' ~/crypto-data/paper/state.json
      ```

      That shows `"mode": "live"`. It should also show `"policy_version": 5`: a 4 means the first live tick re-sizes BTC and ETH if they are in a bear regime, and a 2 or 3 means it re-sizes every coin and sells LINK, XRP and INJ.
   4. The files must belong to the deploy user. If you extracted them with sudo: `sudo chown -R <deploy user>: ~/crypto-data`.
4. **Go live.** Set `CRYPTO_BOT_MODE` to `live` and add `CRYPTO_DISCORD_WEBHOOK_URL` (copy the standard `https://discord.com/api/webhooks/…` URL). Then Run workflow. Live deploys send a test message before connecting to princess. Failed delivery stops deployment. Rollbacks skip this check.
   Use `crypto-bot discord-test` to check delivery from the bot environment without calling Kraken. The live loop sends a summary after saving each active cycle. Submissions and confirmed fills are separate. If delivery fails, check the journal: the bot logs the failure and does not replay the message.
   - The live guard accepts the imported state.
   - The healthcheck passes once the bot has read the balance.
   - Watch the startup report and the first work tick in the log.
5. **Revoke the old key.** Delete the oryx bot's key on Kraken.

oryx loses the views that read this bot: janus-bridge (its state volume),
fks-web `/exchanges` (its status port) and the Grafana and Prometheus panels.

If live starts are refused with "REFUSING live", the state in
`~/crypto-data/paper` did not come from a live run. Fix the import. To start
live from an empty state on purpose, set `CRYPTO_BOT_ALLOW_FRESH_LIVE=1` for one
deploy. On a fresh state, the first live tick adopts the whole wallet at
current prices and re-sizes every coin.

## Operating it

As the deploy user on princess:

```bash
cd ~/crypto
```

| Task | Command |
|---|---|
| Follow the log | `docker compose logs -f crypto-bot` |
| Problems in the last day | `docker compose logs --since 24h crypto-bot \| grep -E ' (WARN\|ERROR) '` |
| State and health | `docker compose ps` |
| Restart (the current cycle finishes and saves first) | `docker compose restart crypto-bot` |
| Stop trading now (it stays stopped until the next deploy) | `docker compose stop crypto-bot` |
| Rebuild and restart with the current `.env` | `scripts/deploy.sh` |
| Back to the last image that passed | `scripts/deploy.sh --rollback` |
| The frozen forward test (public candles only, safe beside the loop) | `docker compose run --rm crypto-bot forward --actual` |

- **Stopping for good.** `stop` lasts only until the next deploy. To keep the bot from trading across deploys, set `CRYPTO_BOT_MODE` to `dry-run` and Run workflow.
- **Private-API commands** (`status`, `report`, `live --dry-run`, `rebalance`) use the bot's key, so run them only while the bot is stopped:

  ```bash
  docker compose stop crypto-bot && docker compose run --rm crypto-bot status; docker compose start crypto-bot
  ```

- **Never run `paper` on princess.** It writes the same `state.json` as live.
- More, including what the bot guarantees about orders: [src/docs/live.md](src/docs/live.md).

## Development

```bash
cd src/bot
cargo test --locked
cargo clippy --all-targets --locked -- -D warnings
cargo fmt --check
cargo run -- forward
```

`forward` reads only public candles. A local run keeps any state it writes in
`src/data/`, never in princess's state.

To build the image on a bigger machine: `CARGO_BUILD_JOBS=8 docker compose build`.
The bot's three nuniesmith crates are vendored in [crates/](crates/README.md).

## Layout

```
src/bot/                     the bot, crate crypto-bot
src/tools/regime-replay/     replays indicators-ta's regime detectors (research)
src/docs/                    live runbook and research notes
crates/                      vendored nuniesmith crates (not on crates.io)
docker/                      Dockerfile and entrypoint (mode, live guard, healthcheck)
docker-compose.yml           the crypto-bot service
scripts/deploy.sh            on princess: .env, build, restart, health, rollback
scripts/generate-secrets.sh  on princess, once: deploy user, SSH key, secrets
.github/workflows/ci-cd.yml  test, then deploy from main
```

## Disclaimer

A small live bot plus research notes. Markets run 24/7, and fees kill most
short-horizon retail strategies. Never risk money you cannot afford to lose.
Past net-of-fee results are not a forecast.
