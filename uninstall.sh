#!/usr/bin/env bash
#
# uninstall.sh — revert the T480 fingerprint setup back to stock Ubuntu.
#
# Order matters: the PAM profile is removed BEFORE the modules leave disk
# (per pam-auth-update(8)), so PAM is never left referencing a missing module.
# Fingerprints live on the sensor chip, not in these packages — to wipe them
# run `fix.sh --factory-reset` BEFORE uninstalling (e.g. to hand the sensor
# back to Windows Hello).
#
# Usage: bash uninstall.sh

set -euo pipefail

log()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" != "0" ] || die "run as your normal user, not as root"

read -r -p "Uninstall the python-validity fingerprint stack and restore stock fprintd? [y/N] " ans
case "${ans:-n}" in
  [yY]*) ;;
  *) echo "aborted."; exit 0 ;;
esac

log "Elevating privileges"
sudo -v
( while true; do sudo -n true 2>/dev/null; sleep 60; kill -0 "$$" 2>/dev/null || exit 0; done ) &
KEEPALIVE=$!
trap 'kill $KEEPALIVE 2>/dev/null || true' EXIT

# 1. PAM profile out FIRST (man pam-auth-update: --remove before module removal)
log "Removing fingerprint PAM profile"
if grep -q pam_fprintd /etc/pam.d/common-auth 2>/dev/null; then
  sudo pam-auth-update --remove fprintd || warn "pam-auth-update --remove failed (handled by safety net below)"
  ok "profile removal attempted"
else
  ok "no fingerprint PAM profile active"
fi

# 2. stop the services while packages are still on disk
log "Stopping services"
sudo systemctl disable --now python3-validity.service 2>/dev/null || true
sudo systemctl disable --now open-fprintd-resume.service open-fprintd-suspend.service 2>/dev/null || true
sudo rm -f /usr/lib/systemd/system-sleep/50-python-validity
ok "services stopped and disabled, sleep hook removed"

# 3. remove the stack
log "Removing packages"
sudo apt-get remove -y open-fprintd fprintd-clients python3-validity
ok "packages removed"

# 4. safety net: never leave common-auth pointing at a missing module
if grep -q pam_fprintd /etc/pam.d/common-auth 2>/dev/null; then
  if [ ! -f /lib/x86_64-linux-gnu/security/pam_fprintd.so ] && [ ! -f /usr/lib/x86_64-linux-gnu/security/pam_fprintd.so ]; then
    warn "common-auth still references pam_fprintd but the module is gone — cleaning the line (backup: common-auth.bak-*)"
    sudo cp /etc/pam.d/common-auth "/etc/pam.d/common-auth.bak-$(date +%s)"
    sudo sed -i '/pam_fprintd/d' /etc/pam.d/common-auth
    ok "stale PAM line removed"
  fi
fi

# 5. remove the PPA
log "Removing PPA"
sudo add-apt-repository -r -y ppa:uunicorn/open-fprintd 2>/dev/null \
  || warn "PPA removal failed — remove it via Software & Updates → Ubuntu Software if needed"
sudo apt-get update -qq
ok "PPA removed"

# 6. restore stock fprintd so the system looks like a default install
log "Restoring stock fprintd"
sudo apt-get install -y fprintd libpam-fprintd
ok "stock fprintd reinstalled"

cat <<'EOF'

Done. Notes:
  - Stock fprintd cannot drive the 06cb:009a sensor (that's why this repo
    exists), so fingerprint auth is inactive until fix.sh is run again.
  - Password auth (sudo / lock screen / login) was never touched — it works.
  - Fingerprints stored on the sensor CHIP survive this uninstall and are
    invisible to stock fprintd. To wipe them (e.g. to reuse with Windows
    Hello): run `fix.sh --factory-reset` first, or reset from Windows.
EOF