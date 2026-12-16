# ThinkPad T480 fingerprint fix (Ubuntu 24.04)

Fingerprint reader support for the Synaptics **`06cb:009a` "Metallica MIS"** sensor
found in the ThinkPad T480 — and other ThinkPads with the same chip.

**The problem:** stock `libfprint`/`fprintd` (what Ubuntu ships) has **no driver** for
`06cb:009a`. The sensor enumerates on USB, but `fprintd` reports
`NoSuchDevice: No devices available`, enrollment is impossible, and the fingerprint
option never appears in Settings. This is listed on
[libfprint's Unsupported Devices wiki](https://gitlab.freedesktop.org/libfprint/wiki/-/wikis/Unsupported-Devices)
and is a distro-wide issue, not an Ubuntu bug
(e.g. [omarchy#13754](https://github.com/omacom/omarchy/issues/13754) on Arch).

**The fix:** install the [python-validity](https://github.com/uunicorn/python-validity)
driver + [open-fprintd](https://github.com/uunicorn/open-fprintd) daemon from the
`ppa:uunicorn/open-fprintd` PPA. `open-fprintd` is a drop-in replacement for the
`fprintd` D-Bus service, so `pam_fprintd`, GNOME, and the standard `fprintd-*`
tools all work unchanged. This repo automates the whole setup **plus the known
issues** (suspend/resume breakage, dirty sensor state, PAM wiring) with an
idempotent script, a health checker, and a clean uninstaller.

## Quick start

![fprintd-verify reporting verify-match on a ThinkPad T480](screenshot.png)

```bash
git clone https://github.com/clipsXD/t480-fingerprint-fix.git
cd t480-fingerprint-fix
bash fix.sh          # asks for your sudo password once, then walks you through enrollment
bash verify.sh       # health check — run this any time fingerprint auth acts up
```

During enrollment you'll be asked to place your finger on the sensor repeatedly
(press firmly, hold ~1 s, lift, re-place — it is a **tap** sensor, not a swipe
sensor; the LED stripe lights up when it's ready). Enroll **two fingers** if you
can — it measurably improves match reliability.

## Supported hardware

| USB ID | Sensor | Known laptops |
|---|---|---|
| `06cb:009a` | Synaptics "Metallica MIS" / Prometheus | ThinkPad T480, T480s, X280, X1 Carbon Gen 6, P52s |
| `138a:0090` / `138a:0097` / `138a:009d` | Validity VFS75xx | various |

Ubuntu 24.04 (noble) is what this is tested against; the PPA also publishes
builds for 22.04 (jammy) and others. `fix.sh` checks and warns if your
codename differs.

## What you get once it works

- **Fingerprint login at GDM** (reboot and try it)
- **Fingerprint for `sudo`** and polkit prompts
- **Fingerprint to unlock the screen** after suspend/lock (`Super+L`)
- GNOME **Settings → Users** shows the fingerprint option once the daemon reports a device

## ⚠️ This is NOT web MFA / passkeys

The fingerprint sensor here is a **local biometric for PAM only**. It does **not**
expose a WebAuthn/FIDO2 interface, so browsers will never offer it as a passkey or
"security key" second factor on Linux — screens that say *"Additional verification
required: your account is protected with a passkey or security key"* (AWS, GitHub,
Google, etc.) **cannot** be satisfied with this sensor. For those you need one of:

- a **hardware security key** (YubiKey etc. — USB on the T480),
- an **authenticator/TOTP app** on your phone,
- a **phone-based passkey** (Chrome's cross-device flow: the site shows a QR code,
  your phone scans it and approves with the *phone's* fingerprint/face lock).

If someone told you "Windows Hello works for both" — on Windows the OS bridges
Hello into WebAuthn platform-authenticator APIs. Linux has no equivalent bridge
for this sensor; that's a platform limitation, not something this repo can fix.

## Known issues & fixes

| Symptom | Cause | Fix |
|---|---|---|
| Fingerprint stops working **after suspend/resume** | Sensor re-enumerates on resume; the driver keeps its old USB handle → every read fails `errno 19` ("No such device"). The package's `open-fprintd-resume` unit dies on that same stale handle | `fix.sh` installs a `system-sleep` hook (`50-python-validity`) that stops the driver before sleep and restarts it after resume. If it still happens (unexpected re-enumeration): `sudo systemctl restart python3-validity`. `verify.sh` detects this exact state. |
| `fprintd-enroll` fails: *"device busy"*, daemon won't start, or sensor was previously used with **Windows Hello** / a broken setup | Stale pairing/DB state on the sensor chip | `bash fix.sh --factory-reset` — wipes the chip's enrollment DB and re-provisions, then re-enroll. **Deletes all fingerprints stored on the sensor.** |
| Enrollment keeps failing mid-swipe | Single template, fast/partial presses | Enroll 2+ fingers, press firmly and slowly, fully covering the sensor, keep it clean/dry. |
| No fingerprint option in Settings → Users | Daemon isn't reporting a device yet | Run `verify.sh`; if the device count is 0, see the factory-reset row above, or reboot (power-cycles the sensor). |
| `sudo` still asks for password | PAM profile not applied | `sudo pam-auth-update` → space-bar **Fingerprint authentication** → OK. `fix.sh` does this for you; `verify.sh` checks it. |

### Sensor will not initialize (`0401` / `c1aa` / crash-loop)

The `06cb:009a` chip comes up with an **empty flash** (no firmware, no
enrollments). On first start `python3-validity` notices, uploads the QMatcher
firmware extension, and formats the flash. If that sequence is interrupted —
the firmware file isn't staged yet, or the driver is holding the USB device —
the chip can be left latched:

- `FileNotFoundError … 6_07f_lenovo_mis_qm.xpfwext` — the firmware wasn't in
  `/var/run/python-validity/` yet (that's **tmpfs — wiped on every reboot**)
- `Failed: c1aa` in `get_flash_info` — the chip refuses commands until it is
  power-cycled
- `Failed: 0401` on factory reset — the driver was holding the device (the udev
  rule `60-python3-validity.rules` restarts it on any USB event), or the chip is
  simply empty (harmless — the driver formats it on first good start)
- service refuses to start ("more than 10 times per minute") — crash-backoff file

**Recovery, in order:**

```bash
sudo systemctl mask python3-validity            # stop the udev rule restarting the driver
sudo rm -f /var/run/python-validity/backoff     # clear the crash backoff
# now do a FULL shutdown (not a reboot), wait ~10 s, power on — this power-cycles the chip
sudo mkdir -p /var/run/python-validity
sudo cp /var/lib/python-validity-fw/6_07f_lenovo_mis_qm.xpfwext /var/run/python-validity/ \
  || sudo validity-sensors-firmware             # re-stage firmware (tmpfs was wiped)
sudo python3 /usr/share/python-validity/playground/factory-reset.py  # 0401 here = fine on an empty chip
sudo systemctl unmask python3-validity
sudo systemctl start python3-validity
sleep 5 && fprintd-list $USER                   # should report 1 device
```

`fix.sh` automates all of this: it stages the firmware (keeping a persistent
copy in `/var/lib/python-validity-fw/`), masks the driver during the factory
reset, clears the backoff file, and treats a `0401` reset failure as expected
instead of fatal.

**If the sensor still won't initialize after a full power cycle**, the chip may
carry state from a previous **Windows Hello** enrollment that this stack cannot
clear. Confirmed workaround
([python-validity#233](https://github.com/uunicorn/python-validity/issues/233)):
boot a Windows installer USB, enroll one fingerprint in Windows, delete it with
Lenovo's Windows fingerprint utility, then enroll on Linux — the chip accepts
Linux enrollment after that. Another community route is the native
`libfprint-2-tod1-synaptics009a` TOD driver, which flashes the QM firmware
itself (see the [fprint device hub](https://fprint.jedbillyb.com/devices/06cb-009a/)
and the [Arch wiki](https://wiki.archlinux.org/title/Lenovo_ThinkPad_T480#Fingerprint_reader)).

### Windows Hello interop (dual-boot)

The pairing key derives from the machine's DMI identity, so a sensor previously
enrolled in Windows Hello can be reused from Linux. Map your Linux username to the
Windows SID in `/etc/python-validity/dbus-service.yaml`:

```yaml
user_to_sid:
    "user": "S-1-5-21-xxxxxxxxx-xxxxxxxxx-xxxxx-1000"
```

Get the SID from Windows with `wmic useraccount get name,sid`. If you'd rather
start fresh, use `--factory-reset` instead.

## Uninstall

```bash
bash uninstall.sh
```

Removes the stack, restores stock `fprintd`, cleans PAM. Fingerprints enrolled via
python-validity live **on the sensor chip** and are invisible to stock `fprintd`;
wipe the chip with a factory reset if you want it pristine for another OS/tool.

## Alternative

[bisand/validity-fprintd](https://github.com/bisand/validity-fprintd) is a newer
Rust driver + `fprintd`-compatible daemon for the same sensor family (verified on
an X1 Carbon Gen 6 with `06cb:009a`). Very young project (v0.1.x); this repo's
python-validity path is the mature, battle-tested option and is what's scripted here.

## Repo layout

```
fix.sh          # idempotent installer + enrollment (sudo prompted once)
verify.sh       # read-only health check (no sudo needed)
uninstall.sh    # clean revert to stock fprintd
hooks/
  50-python-validity   # system-sleep hook: restart the driver on resume
                       # (fix.sh installs it; also usable manually — see file header)
```

## Credits

- [uunicorn/python-validity](https://github.com/uunicorn/python-validity) — the driver that made this sensor usable on Linux (MIT)
- [uunicorn/open-fprintd](https://github.com/uunicorn/open-fprintd) — drop-in fprintd D-Bus replacement
- [fprint project](https://fprint.freedesktop.org) — `libfprint`, `fprintd`, PAM module
- [bisand/validity-fprintd](https://github.com/bisand/validity-fprintd) — independent Rust reimplementation (alternative)

## License

MIT — see [LICENSE](LICENSE). Adjust the copyright line to your name/handle before publishing.