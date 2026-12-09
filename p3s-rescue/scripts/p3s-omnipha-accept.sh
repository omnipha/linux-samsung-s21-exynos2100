#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-omnipha-accept.sh — Single-command host-driven post-deploy acceptance for
# Omnipha /usr stack (keel/deck/rudder) on mb011 over SSH (#70).
#
# Measurements collected in one SSH invocation (read-only except transient
# sm.puri.OSK0 SetVisible true->false toggle and /tmp grim PNG cleaned up):
#   1. /proc/<pid>/exe for keel (/usr/bin/keel), deck (/usr/libexec/deck --unlocked),
#      and rudder (/usr/bin/rudder)
#   2. dpkg versions for keel, deck, deck-common, deck-mobile-tweaks,
#      deck-plugins, rudder, rudder-common
#   3. wlr-randr output name (Unknown-1 or connector e.g. DSI-1), Physical size
#      (71x158 mm), and Enabled state + /sys/class/backlight/* state
#   4. p3s-touch-accept.sh result
#   5. OSK SetVisible via busctl (sm.puri.OSK0) -> grim screenshot copied to
#      --out-dir -> SetVisible reset back to false
#   6. greetd restart count from systemd journal
#   7. Single-line PASS/FAIL summary with non-zero exit on FAIL
#
# Usage:
#   p3s-rescue/scripts/p3s-omnipha-accept.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --host [USER@]HOST     Target SSH host (can also be passed positionally)
#   --user USER            SSH user if TARGET omits USER@ (default: rescue)
#   --port PORT            SSH port (default: 22)
#   --identity KEY         SSH private key path
#   --known-hosts PATH     Custom known_hosts file for SSH verification
#   --out-dir DIR          Output directory for report.txt and osk-visible.png
#   --max-greetd-restarts N  Maximum allowed greetd restarts in boot journal (default: 0)
#   --touch-skip-uinput    Pass --skip-uinput to device p3s-touch-accept
#   -h, --help             Show this help

set -euo pipefail

TARGET_ARG="${P3S_SSH_HOST:-}"
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
OUT_DIR="${P3S_OMNIPHA_ACCEPT_OUT_DIR:-}"
MAX_GREETD_RESTARTS="${P3S_MAX_GREETD_RESTARTS:-0}"
TOUCH_SKIP_UINPUT=0
SSH_CMD="${P3S_SSH_CMD:-ssh}"

usage() {
	sed -n '2,35p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--host)                require_arg $# "$1"; TARGET_ARG="$2"; shift 2 ;;
	--user)                require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)                require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)            require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts)         require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--out-dir|--out)       require_arg $# "$1"; OUT_DIR="$2"; shift 2 ;;
	--max-greetd-restarts) require_arg $# "$1"; MAX_GREETD_RESTARTS="$2"; shift 2 ;;
	--touch-skip-uinput)   TOUCH_SKIP_UINPUT=1; shift ;;
	-h|--help)             usage; exit 0 ;;
	--)                    shift; break ;;
	-*)                    echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	*)
		if [ -n "${TARGET_ARG}" ] && [ "${TARGET_ARG}" != "${P3S_SSH_HOST:-}" ]; then
			echo "ERROR: unexpected extra positional argument: $1" >&2
			exit 2
		fi
		TARGET_ARG="$1"
		shift
		;;
	esac
done

if [ $# -gt 0 ]; then
	if [ "$#" -gt 1 ]; then
		echo "ERROR: unexpected extra positional arguments: $*" >&2
		exit 2
	fi
	TARGET_ARG="$1"
fi

case "${SSH_PORT}" in
	''|*[!0-9]*) echo "ERROR: invalid --port='${SSH_PORT}'" >&2; exit 2 ;;
esac
case "${MAX_GREETD_RESTARTS}" in
	''|*[!0-9]*) echo "ERROR: invalid --max-greetd-restarts='${MAX_GREETD_RESTARTS}'" >&2; exit 2 ;;
esac

if [ -z "${TARGET_ARG}" ]; then
	usage >&2
	exit 2
fi

if [[ "${TARGET_ARG}" == *@* ]]; then
	SSH_TARGET="${TARGET_ARG}"
else
	SSH_TARGET="${SSH_USER}@${TARGET_ARG}"
fi

if [ -z "${OUT_DIR}" ]; then
	OUT_DIR="/tmp/p3s-omnipha-accept-$(date -u +%Y%m%dT%H%M%SZ)"
fi
mkdir -p "${OUT_DIR}"
RAW_REPORT="${OUT_DIR}/raw-capture.txt"
FINAL_REPORT="${OUT_DIR}/report.txt"
SHOT_PATH="${OUT_DIR}/osk-visible.png"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes -p "${SSH_PORT}")
if [ -n "${SSH_IDENTITY}" ]; then
	SSH_OPTS+=(-i "${SSH_IDENTITY}")
fi
if [ -n "${KNOWN_HOSTS}" ]; then
	SSH_OPTS+=(-o UserKnownHostsFile="${KNOWN_HOSTS}")
fi

REMOTE_ENV="P3S_PROC_DIR='${P3S_PROC_DIR:-/proc}'"
REMOTE_ENV="${REMOTE_ENV} P3S_SYS_BACKLIGHT_DIR='${P3S_SYS_BACKLIGHT_DIR:-/sys/class/backlight}'"
REMOTE_ENV="${REMOTE_ENV} P3S_RUNTIME_DIR='${P3S_RUNTIME_DIR:-}'"
REMOTE_ENV="${REMOTE_ENV} P3S_TOUCH_SKIP_UINPUT='${TOUCH_SKIP_UINPUT}' P3S_TOUCH_ACCEPT_CMD='${P3S_TOUCH_ACCEPT_CMD:-}'"
REMOTE_ENV="${REMOTE_ENV} P3S_OSK_GRIM_WAIT='${P3S_OSK_GRIM_WAIT:-0.5}'"
REMOTE_ENV="${REMOTE_ENV} P3S_EXPECTED_KEEL_EXE='${P3S_EXPECTED_KEEL_EXE:-/usr/bin/keel}'"
REMOTE_ENV="${REMOTE_ENV} P3S_EXPECTED_DECK_EXE='${P3S_EXPECTED_DECK_EXE:-/usr/libexec/deck}'"
REMOTE_ENV="${REMOTE_ENV} P3S_EXPECTED_RUDDER_EXE='${P3S_EXPECTED_RUDDER_EXE:-/usr/bin/rudder}'"

SSH_RC=0
"${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "${REMOTE_ENV} bash -s" > "${RAW_REPORT}" <<'REMOTE_EOF' || SSH_RC=$?
set -u

PROC_DIR="${P3S_PROC_DIR:-/proc}"
BL_DIR="${P3S_SYS_BACKLIGHT_DIR:-/sys/class/backlight}"
EXPECTED_KEEL="${P3S_EXPECTED_KEEL_EXE:-/usr/bin/keel}"
EXPECTED_DECK="${P3S_EXPECTED_DECK_EXE:-/usr/libexec/deck}"
EXPECTED_RUDDER="${P3S_EXPECTED_RUDDER_EXE:-/usr/bin/rudder}"
OSK_WAIT="${P3S_OSK_GRIM_WAIT:-0.5}"

uid_num=$(id -u 2>/dev/null || echo 1000)
rt_dir="${P3S_RUNTIME_DIR:-/run/user/${uid_num}}"
wl_sock=$(find "${rt_dir}" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
if [ -z "${wl_sock}" ] && [ -z "${P3S_RUNTIME_DIR:-}" ]; then
	wl_sock=$(find /run/user -maxdepth 2 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
	if [ -n "${wl_sock}" ]; then
		rt_dir=$(dirname "${wl_sock}")
	fi
fi
wl_disp=""
[ -n "${wl_sock}" ] && wl_disp=$(basename "${wl_sock}")

TMP_SHOT="/tmp/p3s-omnipha-accept-$$.png"
OSK_TOGGLED=0
cleanup() {
	if [ "${OSK_TOGGLED}" -eq 1 ] && [ -n "${rt_dir}" ] && command -v busctl >/dev/null 2>&1; then
		XDG_RUNTIME_DIR="${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=${rt_dir}/bus" \
			busctl --user call sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 SetVisible b false >/dev/null 2>&1 || true
	fi
	rm -f "${TMP_SHOT}"
}
trap cleanup EXIT

echo "===PROC_EXES==="
scan_exe() {
	local expected="$1" req_arg="${2:-}" proc_exe exe pid cmdline_ok
	for proc_exe in "${PROC_DIR}"/[0-9]*/exe; do
		[ -e "${proc_exe}" ] || continue
		exe=$(readlink -f "${proc_exe}" 2>/dev/null || sudo -n readlink -f "${proc_exe}" 2>/dev/null || true)
		if [ "${exe}" = "${expected}" ]; then
			pid=${proc_exe#"${PROC_DIR}/"}
			pid=${pid%/exe}
			cmdline_ok=1
			if [ -n "${req_arg}" ]; then
				if [ ! -r "${PROC_DIR}/${pid}/cmdline" ] \
				   || ! tr '\0' '\n' < "${PROC_DIR}/${pid}/cmdline" 2>/dev/null | grep -qxF -- "${req_arg}"; then
					cmdline_ok=0
				fi
			fi
			printf 'EXE_MATCH expected=%s pid=%s exe=%s cmdline_ok=%s\n' "${expected}" "${pid}" "${exe}" "${cmdline_ok}"
			return 0
		fi
	done
	printf 'EXE_MISSING expected=%s\n' "${expected}"
	return 1
}
scan_exe "${EXPECTED_KEEL}" || true
scan_exe "${EXPECTED_DECK}" "--unlocked" || true
scan_exe "${EXPECTED_RUDDER}" || true
for proc_exe in "${PROC_DIR}"/[0-9]*/exe; do
	[ -e "${proc_exe}" ] || continue
	exe=$(readlink -f "${proc_exe}" 2>/dev/null || true)
	case "${exe}" in
		*keel*|*deck*|*rudder*|*phoc*|*phosh*|*squeekboard*)
			printf 'ALL_PROC_EXE %s\n' "${exe}"
			;;
	esac
done | sort -u

echo "===DPKG_VERSIONS==="
dpkg-query -W -f='${Package}\t${Version}\t${db:Status-Abbrev}\n' \
	keel deck deck-common deck-mobile-tweaks deck-plugins rudder rudder-common 2>&1 || true

echo "===WLR_RANDR==="
if [ -n "${wl_disp}" ] && command -v wlr-randr >/dev/null 2>&1; then
	XDG_RUNTIME_DIR="${rt_dir}" WAYLAND_DISPLAY="${wl_disp}" wlr-randr 2>&1 || true
else
	echo "WLR_RANDR_UNAVAILABLE rt_dir=${rt_dir} wl_disp=${wl_disp:-none}"
fi

echo "===BACKLIGHT==="
bl_found=0
if [ -d "${BL_DIR}" ]; then
	for dev in "${BL_DIR}"/*; do
		[ -e "${dev}" ] || continue
		bl_found=1
		b_name=$(basename "${dev}")
		b_val=$(cat "${dev}/brightness" 2>/dev/null || echo "unreadable")
		b_max=$(cat "${dev}/max_brightness" 2>/dev/null || echo "unreadable")
		b_pwr=$(cat "${dev}/bl_power" 2>/dev/null || echo "none")
		printf 'BACKLIGHT dev=%s brightness=%s max=%s bl_power=%s\n' "${b_name}" "${b_val}" "${b_max}" "${b_pwr}"
	done
fi
[ "${bl_found}" -eq 0 ] && echo "BACKLIGHT_NONE"

echo "===TOUCH_ACCEPT==="
TOUCH_BIN="${P3S_TOUCH_ACCEPT_CMD:-}"
if [ -z "${TOUCH_BIN}" ]; then
	if command -v p3s-touch-accept >/dev/null 2>&1; then
		TOUCH_BIN=$(command -v p3s-touch-accept)
	elif [ -x /usr/sbin/p3s-touch-accept ]; then
		TOUCH_BIN=/usr/sbin/p3s-touch-accept
	fi
fi
if [ -n "${TOUCH_BIN}" ]; then
	touch_args=()
	[ "${P3S_TOUCH_SKIP_UINPUT:-0}" = "1" ] && touch_args+=(--skip-uinput)
	touch_rc=0
	if [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
		touch_out=$("${TOUCH_BIN}" ${touch_args[@]+"${touch_args[@]}"} 2>&1) || touch_rc=$?
	elif sudo -n true 2>/dev/null; then
		touch_out=$(sudo -n "${TOUCH_BIN}" ${touch_args[@]+"${touch_args[@]}"} 2>&1) || touch_rc=$?
	else
		touch_out=$("${TOUCH_BIN}" ${touch_args[@]+"${touch_args[@]}"} 2>&1) || touch_rc=$?
	fi
	printf 'TOUCH_RC=%s\n%s\n' "${touch_rc}" "${touch_out}"
else
	echo "TOUCH_RC=127"
	echo "TOUCH_MISSING"
fi

echo "===OSK_SCREENSHOT==="
osk_owner=""
set_true_rc=1
set_false_rc=1
grim_rc=1
if [ -n "${wl_disp}" ] && command -v busctl >/dev/null 2>&1; then
	owner_raw=$(XDG_RUNTIME_DIR="${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=${rt_dir}/bus" \
		busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s sm.puri.OSK0 2>&1 || true)
	printf 'OSK_OWNER_RAW=%s\n' "${owner_raw}"
	if [[ "${owner_raw}" =~ ^s[[:space:]]+\"([^\"]+)\"$ ]]; then
		osk_owner="${BASH_REMATCH[1]}"
	fi
	if [ -n "${osk_owner}" ]; then
		set_true_rc=0
		XDG_RUNTIME_DIR="${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=${rt_dir}/bus" \
			busctl --user call sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 SetVisible b true 2>&1 || set_true_rc=$?
		if [ "${set_true_rc}" -eq 0 ]; then
			OSK_TOGGLED=1
			sleep "${OSK_WAIT}"
			if command -v grim >/dev/null 2>&1; then
				grim_rc=0
				XDG_RUNTIME_DIR="${rt_dir}" WAYLAND_DISPLAY="${wl_disp}" grim "${TMP_SHOT}" 2>&1 || grim_rc=$?
			else
				grim_rc=127
				echo "GRIM_MISSING"
			fi
			set_false_rc=0
			XDG_RUNTIME_DIR="${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=${rt_dir}/bus" \
				busctl --user call sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 SetVisible b false 2>&1 || set_false_rc=$?
			OSK_TOGGLED=0
		fi
	fi
else
	echo "OSK_WAYLAND_OR_BUSCTL_UNAVAILABLE wl_disp=${wl_disp:-none}"
fi
printf 'OSK_TOGGLE true_rc=%s grim_rc=%s false_rc=%s\n' "${set_true_rc}" "${grim_rc}" "${set_false_rc}"
if [ "${grim_rc}" -eq 0 ] && [ -s "${TMP_SHOT}" ]; then
	echo "===SCREENSHOT_B64_START==="
	base64 "${TMP_SHOT}"
	echo "===SCREENSHOT_B64_END==="
fi

echo "===GREETD_JOURNAL==="
if j_out=$(sudo -n journalctl -b -u greetd.service --no-pager 2>/dev/null || journalctl -b -u greetd.service --no-pager 2>/dev/null); then
	printf '%s\n' "${j_out}"
else
	echo "GREETD_JOURNAL_UNREADABLE"
fi
REMOTE_EOF

if [ "${SSH_RC}" -ne 0 ]; then
	echo "OMNIPHA_ACCEPT_FAIL target=${SSH_TARGET} reason=ssh_failed rc=${SSH_RC} report=${RAW_REPORT}" | tee "${FINAL_REPORT}"
	exit 1
fi

python3 - "${RAW_REPORT}" "${SHOT_PATH}" "${FINAL_REPORT}" "${SSH_TARGET}" "${MAX_GREETD_RESTARTS}" \
    "${P3S_EXPECTED_KEEL_EXE:-/usr/bin/keel}" "${P3S_EXPECTED_DECK_EXE:-/usr/libexec/deck}" "${P3S_EXPECTED_RUDDER_EXE:-/usr/bin/rudder}" <<'PYEOF'
import base64
import hashlib
import pathlib
import re
import sys

raw_path = pathlib.Path(sys.argv[1])
shot_path = pathlib.Path(sys.argv[2])
report_path = pathlib.Path(sys.argv[3])
target = sys.argv[4]
max_restarts = int(sys.argv[5])
exp_keel, exp_deck, exp_rudder = sys.argv[6:9]

text = raw_path.read_text(errors="replace")
sections = {}
cur = "_HEADER"
sections[cur] = []
sec_re = re.compile(r"^===([A-Z0-9_-]+)===$")
for ln in text.splitlines():
    m = sec_re.match(ln.strip())
    if m:
        cur = m.group(1)
        sections.setdefault(cur, [])
    else:
        sections.setdefault(cur, []).append(ln)

passes = []
fails = []
notes = []

def rec_pass(k, detail):
    passes.append((k, detail))
    notes.append(f"PASS: [{k}] {detail}")

def rec_fail(k, detail):
    fails.append((k, detail))
    notes.append(f"FAIL: [{k}] {detail}")

# 1. /proc/<pid>/exe of keel/deck/rudder under /usr (+ --unlocked on deck)
proc_lines = sections.get("PROC_EXES", [])
exe_hits = {}
for ln in proc_lines:
    m = re.match(r"^EXE_MATCH expected=(\S+) pid=(\S+) exe=(\S+) cmdline_ok=(\S+)$", ln.strip())
    if m:
        exe_hits[m.group(1)] = (m.group(2), m.group(3), m.group(4))

missing_procs = []
for name, exp, req_cmd in (("keel", exp_keel, False), ("deck", exp_deck, True), ("rudder", exp_rudder, False)):
    hit = exe_hits.get(exp)
    if not hit:
        missing_procs.append(f"{name}!={exp}")
    elif req_cmd and hit[2] != "1":
        missing_procs.append(f"{name}:missing_--unlocked")
if not missing_procs:
    rec_pass("usr_procs", f"keel={exe_hits[exp_keel][0]}({exp_keel}) deck={exe_hits[exp_deck][0]}({exp_deck}) rudder={exe_hits[exp_rudder][0]}({exp_rudder})")
else:
    rec_fail("usr_procs", f"{', '.join(missing_procs)}")

# 2. dpkg versions (7 Omnipha packages)
required_pkgs = ["keel", "deck", "deck-common", "deck-mobile-tweaks", "deck-plugins", "rudder", "rudder-common"]
pkg_versions = {}
for ln in sections.get("DPKG_VERSIONS", []):
    parts = ln.split("\t")
    if len(parts) >= 3 and parts[2].strip() == "ii":
        pkg_versions[parts[0].strip()] = parts[1].strip()
missing_pkgs = [p for p in required_pkgs if p not in pkg_versions]
if not missing_pkgs:
    ver_str = ", ".join(f"{p}={pkg_versions[p]}" for p in required_pkgs)
    rec_pass("dpkg_versions", ver_str)
else:
    rec_fail("dpkg_versions", f"missing or non-ii packages: {', '.join(missing_pkgs)}")

# 3. wlr-randr physical size, output name, and Enabled state + backlight
wlr_lines = sections.get("WLR_RANDR", [])
output_name = ""
enabled_val = ""
phys_val = ""
for ln in wlr_lines:
    if not ln.startswith((" ", "\t")) and ln.strip() and "WLR_RANDR_UNAVAILABLE" not in ln:
        m = re.match(r"^([A-Za-z0-9._-]+)\b", ln.strip())
        if m and not output_name:
            output_name = m.group(1)
    m_en = re.search(r"Enabled:\s*(\S+)", ln, re.IGNORECASE)
    if m_en and not enabled_val:
        enabled_val = m_en.group(1).lower()
    m_ph = re.search(r"Physical size:\s*([0-9]+\s*x\s*[0-9]+\s*mm)", ln, re.IGNORECASE)
    if m_ph and not phys_val:
        phys_val = re.sub(r"\s+", "", m_ph.group(1)).replace("mm", " mm")

if output_name:
    rec_pass("output_name", output_name)
else:
    rec_fail("output_name", "no wlr-randr output name found")

if phys_val == "71x158 mm":
    rec_pass("wlr_randr_mm", phys_val)
else:
    rec_fail("wlr_randr_mm", f"expected '71x158 mm', got '{phys_val or 'missing'}'")

bl_lines = [l.strip() for l in sections.get("BACKLIGHT", []) if l.strip()]
bl_desc = "; ".join(bl_lines) if bl_lines else "none"
if enabled_val == "yes":
    rec_pass("display_enabled_backlight", f"Enabled={enabled_val}; backlight={bl_desc}")
else:
    rec_fail("display_enabled_backlight", f"Enabled={enabled_val or 'missing'}; backlight={bl_desc}")

# 4. p3s-touch-accept.sh result
touch_lines = sections.get("TOUCH_ACCEPT", [])
touch_rc = None
for ln in touch_lines:
    m = re.match(r"^TOUCH_RC=(\d+)$", ln.strip())
    if m:
        touch_rc = int(m.group(1))
        break
touch_summary = next((l.strip() for l in reversed(touch_lines) if l.strip().startswith("SUMMARY:")), "")
if touch_rc == 0 and "RESULT=PASS" in "\n".join(touch_lines):
    rec_pass("touch_accept", touch_summary or "RESULT=PASS")
else:
    rec_fail("touch_accept", f"rc={touch_rc} {touch_summary or '; '.join(touch_lines[:3])}")

# 5. OSK SetVisible true->grim->false + PNG copied to output dir
osk_lines = sections.get("OSK_SCREENSHOT", [])
osk_toggle_line = next((l.strip() for l in osk_lines if l.startswith("OSK_TOGGLE ")), "")
m_tog = re.match(r"^OSK_TOGGLE true_rc=(\d+) grim_rc=(\d+) false_rc=(\d+)$", osk_toggle_line)
b64_lines = sections.get("SCREENSHOT_B64_START", [])
# Everything between SCREENSHOT_B64_START and SCREENSHOT_B64_END was split as sections; check cleanly:
png_ok = False
png_info = "missing"
if b64_lines:
    try:
        raw_png = base64.b64decode("".join(l.strip() for l in b64_lines), validate=True)
        if raw_png.startswith(b"\x89PNG\r\n\x1a\n"):
            shot_path.write_bytes(raw_png)
            sha = hashlib.sha256(raw_png).hexdigest()[:12]
            png_ok = True
            png_info = f"{shot_path} ({len(raw_png)}B, sha256={sha})"
        else:
            png_info = "decoded bytes lack PNG header"
    except Exception as exc:
        png_info = f"base64 decode error: {exc}"

if m_tog and m_tog.groups() == ("0", "0", "0") and png_ok:
    rec_pass("osk_screenshot", f"SetVisible(true->false) OK; {png_info}")
else:
    rec_fail("osk_screenshot", f"{osk_toggle_line or 'missing'}; screenshot={png_info}")

# 6. greetd restart count in journal (count automatic Scheduled restart job crash-loop restarts)
j_lines = [l for l in sections.get("GREETD_JOURNAL", []) if l.strip()]
if not j_lines or any(l.strip() == "GREETD_JOURNAL_UNREADABLE" for l in j_lines):
    rec_fail("greetd_restarts", "greetd journal missing or unreadable")
else:
    restarts = sum(1 for l in j_lines if "Scheduled restart job" in l or "restart counter is at" in l)
    started = sum(1 for l in j_lines if "Started greetd.service" in l)
    if restarts <= max_restarts and started >= 1:
        rec_pass("greetd_restarts", f"restarts={restarts} (started={started}, max={max_restarts})")
    else:
        rec_fail("greetd_restarts", f"restarts={restarts} (started={started}, max={max_restarts})")

status = "PASS" if not fails else "FAIL"
ver_short = f"keel={pkg_versions.get('keel', '?')} deck={pkg_versions.get('deck', '?')} rudder={pkg_versions.get('rudder', '?')}"
summary_line = (
    f"OMNIPHA_ACCEPT_{status} target={target} passed={len(passes)} failed={len(fails)} "
    f"output={output_name or '?'} phys='{phys_val or '?'}' enabled={enabled_val or '?'} "
    f"{ver_short} greetd_restarts={restarts if 'restarts' in locals() else '?'} "
    f"screenshot={shot_path if png_ok else 'none'} report={report_path}"
)
report_body = "\n".join(notes) + "\n" + summary_line + "\n"
report_path.write_text(report_body)
print(report_body, end="")
sys.exit(0 if not fails else 1)
PYEOF
