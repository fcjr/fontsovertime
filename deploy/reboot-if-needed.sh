#!/usr/bin/env bash
# Reboots into kernel and library updates that unattended-upgrades installed, unless a crawl
# that can't resume is running. Runs as root from fontsovertime-reboot.timer; deploy.sh
# installs it as /usr/local/sbin/fontsovertime-reboot-if-needed.
set -euo pipefail

[ -f /run/reboot-required ] || exit 0
for kind in weekly daily hn; do
  case "$(systemctl show -p ActiveState --value "fontsovertime@$kind.service")" in
    active | activating | deactivating)
      echo "fontsovertime@$kind is running; trying again next hour"
      exit 0
      ;;
  esac
done
# An interrupted backfill saves its data when it next starts.
echo "rebooting for: $(tr '\n' ' ' </run/reboot-required.pkgs 2>/dev/null || true)"
systemctl reboot || echo "reboot refused (apt may be busy); trying again next hour"
