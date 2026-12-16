#!/usr/bin/env bash
#
# verify.sh — health check for the T480 fingerprint setup.
# Read-only: no sudo, changes nothing. Run it any time fingerprint auth
# acts up; it tells you exactly which link in the chain is broken.
#
# Usage: bash verify.sh

set -uo pipefail

GOOD=0 FAIL=0; WARN=0
ok()   { printf '  \033[32mPASS\033[0m  %s\n' "$*"; GOOD=$((GOOD+1)); }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$*"; WARN=$((WARN+1)); }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAIL=$((FAIL+1)); }

echo "T480 fingerprint health check"
echo "============================="
echo

# 1. sensor visible on USB
if lsusb 2>/dev/null | grep -qiE '06cb:009a|138a:00(90|97|9d)'; then
  ok "sensor present on USB"
else
  fail "sensor not on USB — check BIOS: Security → I/O Port Access → Fingerprint Reader = Enabled"
fi

# 2. which stack is installed
if dpkg -s python3-validity >/dev/null 2>&1 && dpkg -s open-fprintd >/dev/null 2>&1; then
  ok "python-validity + open-fprintd installed (working stack)"
  dpkg -s fprintd >/dev/null 2>&1 && warn "stock fprintd also installed — harmless, but open-fprintd replaces it"
elif dpkg -s fprintd >/dev/null 2>&1; then
  fail "only stock fprintd installed — it has NO driver for this sensor; run: bash fix.sh"
else
  fail "no fingerprint stack installed — run: bash fix.sh"
fi

# 3. driver service state (informational: udev/dbus-activated, idle-inactive is normal)
if systemctl is-active --quiet python3-validity.service 2>/dev/null; then
  ok "python3-validity driver service running"
else
  st=$(systemctl is-active python3-validity.service 2>/dev/null || true); st=${st:-unknown}
  warn "python3-validity not running (state: $st) — it starts on demand; if enrollment fails check 'systemctl status python3-validity'"
fi

# 3b. stale-USB-handle detector: the driver can be "running" yet unreachable
#     after a resume — the sensor re-enumerates, the driver keeps its old
#     handle, and every read fails with errno 19. THE "broke after sleep" mode.
if systemctl is-active --quiet python3-validity.service 2>/dev/null \
   && command -v fprintd-list >/dev/null 2>&1; then
  st_rc=0; st_out=$(timeout 10 fprintd-list "$USER" 2>&1) || st_rc=$?
  if [ "$st_rc" -eq 0 ] && ! printf '%s' "$st_out" | grep -qE 'No such device|USBError'; then
    ok "driver can reach the sensor (no stale USB handle)"
  else
    fail "driver holds a STALE USB HANDLE — sensor unreachable after resume (errno 19). Fix: sudo systemctl restart python3-validity"
  fi
fi

# 4. driver actually sees the device (the classic failure point)
n=$(busctl --system call net.reactivated.Fprint \
      /net/reactivated/Fprint/Manager net.reactivated.Fprint.Manager GetDevices 2>/dev/null \
      | awk '{print $2}' || echo 0)
if [ "${n:-0}" -ge 1 ] 2>/dev/null; then
  ok "fprintd API reports $n device(s)"
else
  fail "fprintd API reports NO devices — run: bash fix.sh (add --factory-reset if the sensor was used with Windows Hello before)"
fi

# 4b. sensor firmware staged + no crash backoff (both live under /var/run = tmpfs)
if [ -f /var/run/python-validity/6_07f_lenovo_mis_qm.xpfwext ]; then
  ok "sensor firmware staged in /var/run/python-validity"
else
  warn "sensor firmware NOT staged (/var/run is tmpfs — wiped on reboot); run: sudo validity-sensors-firmware"
fi
if [ -f /var/run/python-validity/backoff ]; then
  warn "crash-backoff file present — the driver refused to restart; run: sudo rm -f /var/run/python-validity/backoff"
fi

# 5. PAM wiring (sudo / lock screen / GDM)
if grep -q pam_fprintd /etc/pam.d/common-auth 2>/dev/null; then
  if [ -f /lib/x86_64-linux-gnu/security/pam_fprintd.so ] || [ -f /usr/lib/x86_64-linux-gnu/security/pam_fprintd.so ]; then
    ok "pam_fprintd enabled in common-auth (sudo / lock screen / GDM login)"
  else
    fail "common-auth references pam_fprintd but the module file is missing — PAM auth is BROKEN; run: sudo pam-auth-update --force"
  fi
else
  fail "fingerprint not enabled in PAM — run: sudo pam-auth-update (space-bar 'Fingerprint authentication', OK)"
fi

# 6. suspend/resume hooks (the 'works then breaks after sleep' fix)
for u in open-fprintd-resume open-fprintd-suspend; do
  if systemctl is-enabled --quiet "$u.service" 2>/dev/null; then
    ok "$u.service enabled (fingerprint survives suspend/resume)"
  else
    fail "$u.service not enabled — this is the classic 'breaks after sleep' bug; run: sudo systemctl enable $u.service"
  fi
done

# 7. PPA source present (informational)
if grep -rqs uunicorn /etc/apt/sources.list.d/ /etc/apt/sources.list 2>/dev/null; then
  ok "ppa:uunicorn/open-fprintd present"
else
  warn "PPA not in sources (fine if packages are already installed from cache)"
fi

# 8. enrolled fingers (informational)
echo
if command -v fprintd-list >/dev/null 2>&1 && [ "${n:-0}" -ge 1 ] 2>/dev/null; then
  echo "  Enrolled fingerprints for $USER:"
  out=$(fprintd-list "$USER" 2>&1) && echo "$out" | sed 's/^/    /' || echo "    (could not list: $out)"
else
  echo "  (no device/daemon to list enrollments from)"
fi

echo
echo "Summary: $GOOD pass, $WARN warn, $FAIL fail"
if [ "$FAIL" -gt 0 ]; then
  echo "Broken link(s) above — see README.md 'Known issues & fixes'."
  exit 1
fi
exit 0