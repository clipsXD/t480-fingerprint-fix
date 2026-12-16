#!/usr/bin/env bash
#
# fix.sh — make the ThinkPad T480 fingerprint reader work on Ubuntu.
#
# The stock libfprint/fprintd stack has NO driver for the Synaptics 06cb:009a
# "Metallica MIS" sensor (it's on libfprint's Unsupported Devices list), so
# fprintd reports "No devices available" and enrollment is impossible. This
# script installs the python-validity driver + open-fprintd drop-in daemon from
# ppa:uunicorn/open-fprintd, wires PAM (sudo/lock-screen/GDM), enables the
# suspend/resume re-init that fixes the classic "works then breaks after
# sleep" bug, and enrolls your fingers.
#
# Usage:
#   bash fix.sh                  install + enroll (asks for sudo password once)
#   bash fix.sh --factory-reset  also wipe the sensor chip first — use this if
#                                enrollment fails with "device busy" or the
#                                sensor was previously used with Windows Hello
#
# Run as your NORMAL user (not sudo/root). The script elevates itself.

set -euo pipefail

PPA="ppa:uunicorn/open-fprintd"
FACTORY_RESET=0

log()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --factory-reset) FACTORY_RESET=1 ;;
    -h|--help)
      cat <<'HELP'
fix.sh — ThinkPad T480 (06cb:009a) fingerprint fix for Ubuntu 24.04

  bash fix.sh                  install + enroll
  bash fix.sh --factory-reset  wipe the sensor chip first (fixes "device busy"
                               / stale Windows-Hello state; deletes all stored
                               fingerprints on the sensor)

Run as your normal user; the script asks for your sudo password once.
See README.md for details and troubleshooting.
HELP
      exit 0 ;;
    *) die "unknown option: $arg (try --help)" ;;
  esac
done

# --- 0. sanity checks ---------------------------------------------------------
[ "$(id -u)" != "0" ] || die "run as your normal user, not as root"

. /etc/os-release
[ "${ID:-}" = "ubuntu" ] || warn "this is not Ubuntu ('$ID') — script targets Ubuntu 24.04; steps may differ"
[ "${VERSION_CODENAME:-}" = "noble" ] || warn "Ubuntu '${VERSION_CODENAME:-?}' is untested here (script targets noble/24.04); the PPA publishes other series"

if ! lsusb | grep -qiE '06cb:009a|138a:00(90|97|9d)'; then
  die "no supported fingerprint sensor found on USB.
       looked for: 06cb:009a (T480/T480s/X1C6/X280), 138a:0090/0097/009d
       if lsusb shows nothing: check BIOS → Security → I/O Port Access →
       Fingerprint Reader is Enabled"
fi
ok "sensor detected: $(lsusb | grep -iE '06cb:009a|138a:00(90|97|9d)' | head -1 | sed 's/^.*ID //;s/ Synaptics.*//;s/Validity.*//')"

log "Elevating privileges (one password prompt)"
sudo -v
( while true; do sudo -n true 2>/dev/null; sleep 60; kill -0 "$$" 2>/dev/null || exit 0; done ) &
KEEPALIVE=$!
trap 'kill $KEEPALIVE 2>/dev/null || true' EXIT

# --- 1. remove stock fprintd (it cannot drive this sensor) --------------------
log "Removing stock fprintd"
if dpkg -s fprintd >/dev/null 2>&1; then
  # simulate first so we never take unrelated desktop packages down with it
  extras=$(apt-get -s remove fprintd 2>/dev/null | awk '/^Remv/{print $2}' \
           | grep -vE '^(fprintd|libpam-fprintd)(:.*)?$' || true)
  [ -z "$extras" ] || warn "apt would also remove: $extras — aborting; investigate first"
  [ -z "$extras" ] || die "refusing to remove extra packages (see warning above)"
  sudo apt-get remove -y fprintd
  ok "stock fprintd removed (libpam-fprintd goes with it; the PPA replaces both)"
else
  ok "stock fprintd not installed — nothing to remove"
fi

# --- 2. add PPA + install the working stack -----------------------------------
log "Adding $PPA"
if grep -rqs uunicorn /etc/apt/sources.list.d/ /etc/apt/sources.list 2>/dev/null; then
  ok "PPA already present"
else
  sudo add-apt-repository -y "$PPA"
  ok "PPA added"
fi

log "Installing python-validity stack"
sudo apt-get install -y open-fprintd fprintd-clients python3-validity
ok "installed: open-fprintd (drop-in fprintd daemon), fprintd-clients (tools+PAM), python3-validity (driver)"

# apply the new udev rule to the already-present sensor (auto power-manage + start)
sudo udevadm control --reload
sudo udevadm trigger -s usb 2>/dev/null || true

# --- 3. suspend/resume fix + boot-time service --------------------------------
log "Enabling suspend/resume re-init (the 'fingerprint breaks after sleep' fix)"
sudo systemctl enable open-fprintd-resume.service open-fprintd-suspend.service
sudo systemctl enable python3-validity.service

# The package's own open-fprintd-resume.service is NOT enough: its Resume()
# RPC talks to the driver through the STALE USB handle and dies with errno 19
# ("No such device") exactly when the sensor re-enumerates on resume — the
# driver then keeps failing every read until it is restarted. Install a
# system-sleep hook that stops the driver before sleep and restarts it after
# resume, so it always re-opens the fresh device. (systemd-sleep(8): hooks are
# called with $1=pre / $1=post and $2=suspend|hibernate|…|resume.)
log "Installing system-sleep driver-restart hook"
sudo tee /usr/lib/systemd/system-sleep/50-python-validity >/dev/null <<'HOOK'
#!/bin/sh
# python-validity: never survive sleep with a stale USB handle.
# The sensor re-enumerates on resume; restart the driver so it re-opens the
# fresh device (otherwise every read fails: errno 19 "No such device").
case "$1" in
  pre)
    systemctl stop python3-validity.service >/dev/null 2>&1 || true
    ;;
  post)
    sleep 2
    systemctl restart python3-validity.service >/dev/null 2>&1 || true
    sleep 2
    # second chance: if the first restart raced the re-enumeration, retry once
    if ! systemctl is-active --quiet python3-validity.service; then
      systemctl restart python3-validity.service >/dev/null 2>&1 || true
    fi
    ;;
esac
HOOK
sudo chmod 755 /usr/lib/systemd/system-sleep/50-python-validity
ok "resume/suspend units + driver service enabled, sleep hook installed"

# --- 4. sensor firmware staging -------------------------------------------------
# python3-validity needs the QMatcher firmware extension at
# /var/run/python-validity/6_07f_lenovo_mis_qm.xpfwext — but /var/run is tmpfs
# and is wiped on every reboot. Stage it, and keep a persistent copy in /var/lib.
FWDIR=/var/run/python-validity
FWFILE=6_07f_lenovo_mis_qm.xpfwext
if [ ! -f "$FWDIR/$FWFILE" ] && [ -f "/var/lib/python-validity-fw/$FWFILE" ]; then
  log "Restoring sensor firmware from persistent copy"
  sudo mkdir -p "$FWDIR" && sudo cp "/var/lib/python-validity-fw/$FWFILE" "$FWDIR/"
fi
if [ ! -f "$FWDIR/$FWFILE" ] && command -v validity-sensors-firmware >/dev/null 2>&1; then
  log "Downloading sensor firmware from Lenovo (validity-sensors-firmware)"
  sudo validity-sensors-firmware || warn "firmware download failed — driver init will fail without it"
fi
if [ -f "$FWDIR/$FWFILE" ]; then
  sudo mkdir -p /var/lib/python-validity-fw
  sudo cp "$FWDIR/$FWFILE" /var/lib/python-validity-fw/ 2>/dev/null || true
  ok "sensor firmware staged"
else
  warn "sensor firmware missing — run: sudo validity-sensors-firmware"
fi

# --- 5. optional factory reset -------------------------------------------------
# The driver must NOT hold the USB device during the reset: the udev rule
# 60-python3-validity.rules restarts python3-validity on any USB event, and a
# running driver makes the reset fail (status 0401). Mask it for the duration.
# A 0401 failure is EXPECTED on an empty/uninitialized chip and is harmless —
# the driver formats the flash itself on first successful start. Never fatal.
if [ "$FACTORY_RESET" = 1 ]; then
  log "Preparing sensor for factory reset (masking driver so it cannot hold the device)"
  sudo rm -f /var/run/python-validity/backoff
  sudo systemctl mask python3-validity >/dev/null 2>&1 || true
  sudo systemctl stop python3-validity 2>/dev/null || true
  sleep 1
  if [ -f /usr/share/python-validity/playground/factory-reset.py ]; then
    log "Factory-resetting the sensor chip (WIPES all fingerprints stored on it)"
    if sudo python3 /usr/share/python-validity/playground/factory-reset.py; then
      ok "factory reset complete"
    else
      warn "factory reset failed (e.g. status 0401) — expected on an empty chip; continuing"
    fi
  else
    warn "factory-reset.py not found — skipping reset"
  fi
  sudo systemctl unmask python3-validity >/dev/null 2>&1 || true
fi

# --- 6. start driver, wait for the sensor to show up ---------------------------
log "Starting driver and waiting for the sensor"
sudo rm -f /var/run/python-validity/backoff
sudo systemctl unmask python3-validity >/dev/null 2>&1 || true
sudo systemctl reset-failed python3-validity 2>/dev/null || true
sudo systemctl restart python3-validity 2>/dev/null || sudo systemctl start python3-validity 2>/dev/null || true

devices=0
for _ in $(seq 1 15); do
  devices=$(busctl --system call net.reactivated.Fprint \
    /net/reactivated/Fprint/Manager net.reactivated.Fprint.Manager GetDevices 2>/dev/null \
    | awk '{print $2}' || echo 0)
  [ "${devices:-0}" -ge 1 ] 2>/dev/null && break
  sleep 1
done
if [ "${devices:-0}" -ge 1 ] 2>/dev/null; then
  ok "sensor visible to the driver ($devices device(s))"
else
  die "sensor not visible after 15s — driver is likely crash-looping (check: journalctl -u python3-validity -n 30).
       Recovery, in order:
         1. sudo rm -f /var/run/python-validity/backoff
         2. FULL power-cycle: shut down, wait 10s, power on (a reboot is not enough)
         3. sudo bash fix.sh --factory-reset
       Still stuck? The README's 'Sensor will not initialize' section has the
       Windows-side initialization fallback for 06cb:009a."
fi

# --- 7. PAM wiring (sudo / lock screen / GDM login) -----------------------------
log "Enabling fingerprint authentication in PAM"
if [ -f /usr/share/pam-configs/fprintd ]; then
  sudo pam-auth-update --enable fprintd || warn "pam-auth-update returned non-zero (see below)"
fi
if grep -q pam_fprintd /etc/pam.d/common-auth 2>/dev/null; then
  ok "pam_fprintd wired into /etc/pam.d/common-auth"
else
  warn "fingerprint not in PAM yet — run manually:  sudo pam-auth-update"
  warn "  (space-bar 'Fingerprint authentication', then OK)"
fi

# --- 8. enrollment --------------------------------------------------------------
log "Enrollment"
echo
echo "    When prompted, place your finger on the sensor REPEATEDLY — press,"
echo "    hold ~1s, lift, re-place, covering the whole sensor each time. It is a"
echo "    tap sensor (not a swipe); the LED lights up while it is listening."
echo
read -r -p "    Enroll your primary finger now? [Y/n] " ans
case "${ans:-y}" in
  [nN]*)
    warn "skipped — run 'fprintd-enroll' any time to add fingerprints"
    ;;
  *)
    fprintd-enroll \
      || die "enrollment failed.
       - press firmly over the whole oval, hold ~1s, lift, re-place (it is NOT a swipe sensor)
       - if the sensor was used with Windows Hello before, it may need
         Windows-side initialization — see README 'Sensor will not initialize'"
    ok "primary finger enrolled"
    read -r -p "    Enroll a second finger (recommended — improves match rate)? [y/N] " ans2
    case "${ans2:-n}" in
      [yY]*) fprintd-enroll && ok "second finger enrolled" || warn "second finger failed — primary still works" ;;
      *) ;;
    esac
    ;;
esac

# --- 9. summary ------------------------------------------------------------------
log "Done — test it"
cat <<EOF
    1. sudo:        sudo -k && sudo true     (tap the sensor when it asks)
    2. lock screen: Super+L, then tap the sensor to unlock
    3. reboot:      fingerprint login at GDM
    4. health:      bash $(cd "$(dirname "$0")" && pwd)/verify.sh

    Your password always remains a fallback (fingerprint gets 1 try, 10s timeout).
    GNOME Settings → Users now shows fingerprint management too.
EOF