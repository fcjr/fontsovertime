#!/usr/bin/env bash
# Runs as root on the crawl server when GitHub Actions deploys (installed as
# /usr/local/sbin/fontsovertime-deploy; the deploy SSH key can run nothing else).
set -euo pipefail

exec 8>/run/fontsovertime-deploy.lock
flock 8

as_crawler() { runuser -u crawler -- bash -lc "$1"; }
# GitHub Actions passes the commit SHA as the SSH command; sudoers keeps it for this script.
sha="${SSH_ORIGINAL_COMMAND:-}"
[[ "$sha" =~ ^[0-9a-f]{7,40}$ ]] || sha=manually
echo "deploying $sha"

# Root installs this script and the systemd units only from its own checkout. The crawler's
# checkouts are off limits: it runs Chrome on thousands of untrusted pages.
release=/opt/fontsovertime
[ -d "$release/.git" ] || git clone -q https://github.com/fcjr/fontsovertime.git "$release"
git -C "$release" fetch -q origin main
git -C "$release" reset -q --hard origin/main
echo "release: $(git -C "$release" log -1 --format='%h %s')"

running() {
  case "$(systemctl show -p ActiveState --value "fontsovertime@$1.service")" in
    active | activating | deactivating | reloading) return 0 ;;
  esac
  return 1
}

for dir in crawl backfill; do
  case "$dir" in
    crawl) kinds="weekly daily hn" ;;
    backfill) kinds="backfill" ;;
  esac
  result=""
  for kind in $kinds; do
    if running "$kind"; then result=busy; fi
  done
  # The lock also keeps a job from starting while the checkout changes under it.
  [ -n "$result" ] || result="$(as_crawler "mkdir -p ~/.locks && exec 9>~/.locks/$dir.lock
    flock -n 9 || { echo busy; exit; }
    cd ~/$dir
    [ -z \"\$(git status --porcelain -- data)\" ] || { echo unsaved; exit; }
    git fetch -q origin main && git reset -q --hard origin/main && pnpm install --frozen-lockfile --silent && echo updated || echo failed")"
  case "$result" in
    *updated) echo "$dir: updated to $(as_crawler "cd ~/$dir && git rev-parse --short HEAD")" ;;
    *busy) echo "$dir: a job is running; it picks up the new code when it next starts" ;;
    *unsaved) echo "$dir: has data from an interrupted run; the next job saves it and updates" ;;
    *) echo "$dir: update failed" ;;
  esac
  if [ "$dir" = crawl ] && [[ "$result" == *updated ]]; then
    as_crawler 'cd ~/crawl && pnpm exec playwright install chromium >/dev/null'
  fi
done

if dpkg -s google-chrome-stable >/dev/null 2>&1; then
  apt-get install -y -q --only-upgrade google-chrome-stable >/dev/null
  echo "chrome: $(google-chrome-stable --version)"
fi

changed=0
for unit in "$release"/deploy/systemd/*; do
  target="/etc/systemd/system/$(basename "$unit")"
  if ! cmp -s "$unit" "$target"; then
    install -m 644 "$unit" "$target"
    changed=1
  fi
done
if [ "$changed" = 1 ]; then
  systemctl daemon-reload
  echo "systemd units updated"
fi
systemctl enable --now fontsovertime-weekly.timer fontsovertime-daily.timer fontsovertime-hn.timer fontsovertime-backfill.timer fontsovertime-reboot.timer >/dev/null 2>&1

install -m 755 "$release/deploy/reboot-if-needed.sh" /usr/local/sbin/fontsovertime-reboot-if-needed
install -m 755 "$release/deploy/deploy.sh" /usr/local/sbin/fontsovertime-deploy
systemctl list-timers 'fontsovertime-*' --no-pager
