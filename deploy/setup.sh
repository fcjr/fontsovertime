#!/usr/bin/env bash
# One-time setup for the crawl server (Ubuntu 24.04 or newer, run as root). Safe to rerun.
# Ends by making SSH post-quantum only (deploy/harden-ssh.sh); all keys are ssh-mldsa44-ed25519.
# ADMIN_USER: the sudo user you log in as, not root. Defaults to whoever ran sudo.
# ADMIN_PUBKEY: that user's public key. It replaces their other keys.
# DEPLOY_PUBKEY: public key GitHub Actions uses to deploy; it can only run the deploy script.
set -euo pipefail

REPO="${REPO:-git@github.com:fcjr/fontsovertime.git}"
USER_NAME=crawler
HOME_DIR="/home/$USER_NAME"
PNPM_VERSION=10.28.0

if [ "$(id -u)" != 0 ]; then echo "run as root" >&2; exit 1; fi
export ADMIN_USER="${ADMIN_USER:-${SUDO_USER:-}}" ADMIN_PUBKEY="${ADMIN_PUBKEY:-}"
for key in "$ADMIN_PUBKEY" "${DEPLOY_PUBKEY:-ssh-mldsa44-ed25519 }"; do
  case "$key" in
    "ssh-mldsa44-ed25519 "*) ;;
    *) echo "ADMIN_PUBKEY and DEPLOY_PUBKEY must be ssh-mldsa44-ed25519 keys (ssh-keygen -t mldsa44-ed25519, OpenSSH 10.6+)" >&2; exit 1 ;;
  esac
done
if [ -z "$ADMIN_USER" ] || [ "$ADMIN_USER" = root ]; then
  echo "run with sudo, or set ADMIN_USER to the sudo user you log in as (not root)" >&2
  exit 1
fi
export DEBIAN_FRONTEND=noninteractive

apt-get update -q
apt-get install -y -q git curl ca-certificates jq xz-utils gnupg

if ! command -v node >/dev/null || ! node -v | grep -qE '^v2[4-9]'; then
  if ! { curl -fsSL https://deb.nodesource.com/setup_24.x | bash - && apt-get install -y -q nodejs; }; then
    arch="$(dpkg --print-architecture | sed 's/amd64/x64/')"
    version="$(curl -fsSL https://nodejs.org/dist/index.json | jq -r '[.[] | select(.version | startswith("v24."))][0].version')"
    curl -fsSL "https://nodejs.org/dist/$version/node-$version-linux-$arch.tar.xz" | tar -xJ -C /usr/local --strip-components=1
  fi
fi
npm install -g -s "pnpm@$PNPM_VERSION"

# Genuine Google Chrome where it exists (x86-64); Playwright's Chromium otherwise.
channel=chromium
if [ "$(dpkg --print-architecture)" = amd64 ]; then
  if ! dpkg -s google-chrome-stable >/dev/null 2>&1; then
    curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | gpg --dearmor --yes -o /usr/share/keyrings/google-chrome.gpg
    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" > /etc/apt/sources.list.d/google-chrome.list
    apt-get update -q
    apt-get install -y -q google-chrome-stable
  fi
  channel=chrome
fi

if [ ! -f /swapfile ]; then
  if fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; then
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
  else
    rm -f /swapfile
    echo "could not enable swap; continuing without it"
  fi
fi

id "$USER_NAME" >/dev/null 2>&1 || useradd -m -s /bin/bash "$USER_NAME"
as_user() { runuser -u "$USER_NAME" -- bash -lc "$1"; }

# GitHub doesn't accept ML-DSA keys yet, so the crawler's key is ed25519, but its key exchange
# is post-quantum and the crawler insists on that. GitHub's host keys come from its API.
install -d -m 700 -o "$USER_NAME" -g "$USER_NAME" "$HOME_DIR/.ssh"
curl -fsSL https://api.github.com/meta | jq -r '.ssh_keys[] | "github.com " + .' > "$HOME_DIR/.ssh/known_hosts"
pq_kex="$(ssh -Q kex | grep -x -E 'mlkem768x25519-sha256|sntrup761x25519-sha512(@openssh.com)?' | paste -sd, -)"
printf 'Host github.com\n  KexAlgorithms %s\n' "$pq_kex" > "$HOME_DIR/.ssh/config"
chown "$USER_NAME:$USER_NAME" "$HOME_DIR/.ssh/known_hosts" "$HOME_DIR/.ssh/config"
chmod 600 "$HOME_DIR/.ssh/config"
as_user '[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C "fontsovertime crawler" -f ~/.ssh/id_ed25519'

if ! as_user "git ls-remote -q $REPO HEAD >/dev/null 2>&1"; then
  echo
  echo "Add this deploy key to the repository with write access"
  echo "(GitHub: Settings > Deploy keys > Add deploy key, tick 'Allow write access'), then rerun this script:"
  echo
  cat "$HOME_DIR/.ssh/id_ed25519.pub"
  exit 1
fi

for dir in crawl backfill; do
  as_user "[ -d ~/$dir/.git ] || git clone -q $REPO ~/$dir
    cd ~/$dir
    git config user.name fontsovertime-bot
    git config user.email crawler@fontsovertime.com
    pnpm install --frozen-lockfile --silent"
done

# Root's own checkout, which the crawler can read but not change: root installs the deploy
# script, the systemd units and the SSH hardening only from here.
RELEASE=/opt/fontsovertime
[ -d "$RELEASE/.git" ] || git clone -q https://github.com/fcjr/fontsovertime.git "$RELEASE"
git -C "$RELEASE" fetch -q origin main
git -C "$RELEASE" reset -q --hard origin/main

as_user 'cd ~/crawl && pnpm exec playwright install chromium >/dev/null'
if [ "$channel" = chromium ]; then
  playwright_version="$(as_user 'cd ~/crawl && node -p "require(\"playwright/package.json\").version"')"
  npx -y "playwright@$playwright_version" install-deps chromium || echo "playwright install-deps failed; Chromium may be missing system libraries"
fi

cores="$(nproc)"
mem_gb="$(awk '/MemTotal/ {print int($2 / 1048576)}' /proc/meminfo)"
concurrency=$((cores * 2 < mem_gb - 1 ? cores * 2 : mem_gb - 1))
[ "$concurrency" -lt 2 ] && concurrency=2

if [ ! -f /etc/fontsovertime.env ]; then
  cat > /etc/fontsovertime.env <<ENV
# Browser: chrome (Google Chrome, x86-64 only) or chromium.
BROWSER_CHANNEL=$channel
# Parallel browsers for the weekly crawl; sized from $cores cores and ${mem_gb} GB RAM.
CRAWL_CONCURRENCY=$concurrency
# Residential proxy used only to retry sites that block the server. {session} is replaced per site
# for providers that keep one exit IP per session, e.g.
# PROXY_URL=http://USER-session-{session}:PASSWORD@gate.example.com:7000
PROXY_URL=
# Skip the proxy for sites whose robots.txt disallows all crawlers (1 = yes).
PROXY_RESPECT_ROBOTS=1
# Stop using the proxy after this many megabytes in one run.
PROXY_MAX_MB=2000
# Internet Archive request rate: start, and ceiling it may climb to while there are no 429s.
BACKFILL_RPM=15
BACKFILL_MAX_RPM=30
# How far back the archive backfill goes.
BACKFILL_YEARS=10
# Optional healthchecks.io ping URLs.
HC_WEEKLY=
HC_DAILY=
HC_BACKFILL=
ENV
fi
chown root:"$USER_NAME" /etc/fontsovertime.env
chmod 640 /etc/fontsovertime.env

# Deploy access for GitHub Actions: a user whose key can only run the deploy script.
install -m 755 "$RELEASE/deploy/deploy.sh" /usr/local/sbin/fontsovertime-deploy
install -m 755 "$RELEASE/deploy/reboot-if-needed.sh" /usr/local/sbin/fontsovertime-reboot-if-needed
id deploy >/dev/null 2>&1 || useradd -m -s /bin/sh deploy
cat > /etc/sudoers.d/fontsovertime-deploy <<'SUDOERS'
Defaults!/usr/local/sbin/fontsovertime-deploy env_keep += "SSH_ORIGINAL_COMMAND"
deploy ALL=(root) NOPASSWD: /usr/local/sbin/fontsovertime-deploy
SUDOERS
chmod 440 /etc/sudoers.d/fontsovertime-deploy
visudo -cq
if [ -n "${DEPLOY_PUBKEY:-}" ]; then
  install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
  echo "restrict,command=\"sudo -n /usr/local/sbin/fontsovertime-deploy\" $DEPLOY_PUBKEY" > /home/deploy/.ssh/authorized_keys
  chown deploy:deploy /home/deploy/.ssh/authorized_keys
  chmod 600 /home/deploy/.ssh/authorized_keys
fi

cp "$RELEASE/deploy/systemd/"* /etc/systemd/system/
# needrestart restarts services after library updates. Restarting a crawl job waits for the whole
# run to finish, which holds apt (and any reboot) for hours; the jobs start fresh from their timers.
if [ -d /etc/needrestart/conf.d ]; then
  echo '$nrconf{override_rc}{qr(^fontsovertime@)} = 0;' > /etc/needrestart/conf.d/fontsovertime.conf
fi
systemctl daemon-reload
systemctl enable --now fontsovertime-weekly.timer fontsovertime-daily.timer fontsovertime-hn.timer fontsovertime-backfill.timer fontsovertime-reboot.timer

# Nothing on a VPS needs modems, removable disks or multipath storage.
for unit in ModemManager.service udisks2.service multipathd.service multipathd.socket; do
  systemctl disable --now "$unit" >/dev/null 2>&1 || true
  systemctl mask "$unit" >/dev/null 2>&1 || true
done

bash "$RELEASE/deploy/harden-ssh.sh"

echo
echo "Done. Settings live in /etc/fontsovertime.env."
systemctl list-timers 'fontsovertime-*' --no-pager
