#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only fake-SSH regression tests for p3s-rescue/scripts/p3s-omnipha-accept.sh (#70).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-omnipha-accept.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-omnipha-accept.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok()   { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static safety & CLI argument guards
[ -x "${TARGET}" ] || fail "p3s-omnipha-accept.sh is not executable"
bash -n "${TARGET}"
if grep -Eq '^[^#]*\bpgrep\b' "${TARGET}"; then
	fail "p3s-omnipha-accept.sh must not use pgrep"
fi
if P3S_SSH_HOST="" "${TARGET}" >/dev/null 2>&1; then
	fail "expected missing host target to exit non-zero"
fi
if "${TARGET}" --unknown-flag 10.0.0.2 >/dev/null 2>&1; then
	fail "expected unknown flag to exit 2"
fi
if "${TARGET}" --after-cursor 's=1;rm -rf' 10.0.0.2 >/dev/null 2>&1; then
	fail "expected unsafe --after-cursor to exit 2"
fi
if "${TARGET}" --session-after-cursor 'bad$cur' 10.0.0.2 >/dev/null 2>&1; then
	fail "expected unsafe --session-after-cursor to exit 2"
fi
if "${TARGET}" --since '123;id' 10.0.0.2 >/dev/null 2>&1; then
	fail "expected invalid --since to exit 2"
fi
ok "executable, syntax, no pgrep, and CLI guards pass"

# Setup fake /proc, /sys/class/backlight, runtime socket dir, and remote stubs
FAKE_BINS="${TMPDIR_ROOT}/fake-usr"
mkdir -p "${FAKE_BINS}/usr/bin" "${FAKE_BINS}/usr/libexec" "${FAKE_BINS}/opt/omnipha/bin" "${FAKE_BINS}/opt/omnipha/libexec"
for b in "${FAKE_BINS}/usr/bin/keel" "${FAKE_BINS}/usr/libexec/deck" "${FAKE_BINS}/usr/bin/rudder" \
         "${FAKE_BINS}/opt/omnipha/bin/keel" "${FAKE_BINS}/opt/omnipha/libexec/deck" "${FAKE_BINS}/opt/omnipha/bin/rudder"; do
	printf '#!/bin/sh\nexit 0\n' > "${b}"
	chmod +x "${b}"
done

PROC_OK="${TMPDIR_ROOT}/proc-ok"
mkdir -p "${PROC_OK}/101" "${PROC_OK}/102" "${PROC_OK}/103"
ln -s "${FAKE_BINS}/usr/bin/keel" "${PROC_OK}/101/exe"
ln -s "${FAKE_BINS}/usr/libexec/deck" "${PROC_OK}/102/exe"
printf '/usr/libexec/deck\0--unlocked\0' > "${PROC_OK}/102/cmdline"
ln -s "${FAKE_BINS}/usr/bin/rudder" "${PROC_OK}/103/exe"

PROC_OPT="${TMPDIR_ROOT}/proc-opt"
mkdir -p "${PROC_OPT}/201" "${PROC_OPT}/202" "${PROC_OPT}/203"
ln -s "${FAKE_BINS}/opt/omnipha/bin/keel" "${PROC_OPT}/201/exe"
ln -s "${FAKE_BINS}/opt/omnipha/libexec/deck" "${PROC_OPT}/202/exe"
printf '/opt/omnipha/libexec/deck\0--unlocked\0' > "${PROC_OPT}/202/cmdline"
ln -s "${FAKE_BINS}/opt/omnipha/bin/rudder" "${PROC_OPT}/203/exe"

BL_DIR="${TMPDIR_ROOT}/sys-backlight"
mkdir -p "${BL_DIR}/s6e3had-backlight"
printf '466\n' > "${BL_DIR}/s6e3had-backlight/brightness"
printf '2047\n' > "${BL_DIR}/s6e3had-backlight/max_brightness"
printf '0\n' > "${BL_DIR}/s6e3had-backlight/bl_power"

RT_DIR="${TMPDIR_ROOT}/run-user-1000"
mkdir -p "${RT_DIR}"
python3 - "${RT_DIR}/bus" "${RT_DIR}/wayland-0" <<'PYEOF'
import socket, sys
for p in sys.argv[1:]:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(p)
PYEOF

STUB_BIN="${TMPDIR_ROOT}/stubs"
mkdir -p "${STUB_BIN}"
EVENTS_LOG="${TMPDIR_ROOT}/events.log"
SSH_ARGS_LOG="${TMPDIR_ROOT}/ssh-args.log"
SSH_CALLS_LOG="${TMPDIR_ROOT}/ssh-calls.log"
BLANK_STATE_FILE="${TMPDIR_ROOT}/display-blanked"

cat > "${STUB_BIN}/id" <<'EOF'
#!/bin/sh
echo "1000"
EOF
cat > "${STUB_BIN}/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "${STUB_BIN}/sudo" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-n" ]; then shift; fi
exec "$@"
EOF
cat > "${STUB_BIN}/dpkg-query" <<'EOF'
#!/bin/sh
if [ "${MOCK_DPKG_MISSING_KEEL:-0}" = "1" ]; then
	cat <<'OUT'
deck	0.59.0-1omnipha3	ii 
deck-common	0.59.0-1omnipha3	ii 
deck-mobile-tweaks	0.59.0-1omnipha3	ii 
deck-plugins	0.59.0-1omnipha3	ii 
rudder	0.59.0-1omnipha2	ii 
rudder-common	0.59.0-1omnipha2	ii 
OUT
	exit 1
fi
cat <<'OUT'
keel	0.59.0-1omnipha6	ii 
deck	0.59.0-1omnipha3	ii 
deck-common	0.59.0-1omnipha3	ii 
deck-mobile-tweaks	0.59.0-1omnipha3	ii 
deck-plugins	0.59.0-1omnipha3	ii 
rudder	0.59.0-1omnipha2	ii 
rudder-common	0.59.0-1omnipha2	ii 
OUT
EOF
cat > "${STUB_BIN}/wlr-randr" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--output" ] && [ "\${3:-}" = "--on" ]; then
	echo "WLR_WAKE_ON:\$2" >> "${EVENTS_LOG}"
	if [ "\${MOCK_STAY_BLANKED:-0}" != "1" ]; then
		echo "0" > "${BLANK_STATE_FILE}"
		printf '0\n' > "${BL_DIR}/s6e3had-backlight/bl_power"
	fi
	exit 0
fi
name="\${MOCK_OUT_NAME:-Unknown-1}"
phys="\${MOCK_PHYS_MM:-71x158 mm}"
enabled="\${MOCK_ENABLED:-yes}"
if [ -r "${BLANK_STATE_FILE}" ] && [ "\$(cat "${BLANK_STATE_FILE}")" = "1" ]; then
	enabled="no"
fi
cat <<OUT
\${name} "Unknown"
  Physical size: \${phys}
  Enabled: \${enabled}
  Modes:
    1440x3200 px, 60.000000 Hz (preferred, current)
OUT
EOF
cat > "${STUB_BIN}/wake-tap" <<EOF
#!/bin/sh
echo "UINPUT_WAKE:\${1:-}" >> "${EVENTS_LOG}"
if [ "\${MOCK_STAY_BLANKED:-0}" != "1" ]; then
	echo "0" > "${BLANK_STATE_FILE}"
	printf '0\n' > "${BL_DIR}/s6e3had-backlight/bl_power"
fi
exit 0
EOF
cat > "${STUB_BIN}/p3s-touch-accept" <<'EOF'
#!/bin/sh
if [ "${MOCK_TOUCH_FAIL:-0}" = "1" ]; then
	echo "FAIL: [touch-irq-delta] irq delta=0"
	echo "SUMMARY: pass=3 fail=1 RESULT=FAIL"
	exit 1
fi
echo "PASS: [SYNTHETIC-UINPUT] uinput sequence observed"
echo "SUMMARY: pass=6 fail=0 RESULT=PASS"
EOF
cat > "${STUB_BIN}/gnome-text-editor" <<EOF
#!/bin/sh
echo "EDITOR_START:\${1:-}" >> "${EVENTS_LOG}"
trap 'echo "EDITOR_STOP" >> "${EVENTS_LOG}"; exit 0' TERM INT
while :; do :; done
EOF
cat > "${STUB_BIN}/busctl" <<EOF
#!/bin/sh
case " \$* " in
	*" GetNameOwner s sm.puri.OSK0 "*)
		echo "GET_NAME_OWNER" >> "${EVENTS_LOG}"
		echo 's ":1.232"'
		exit 0
		;;
	*" get-property sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 Visible "*)
		echo "OSK_GET_VISIBLE" >> "${EVENTS_LOG}"
		if [ "\${MOCK_OSK_AUTO_VISIBLE:-0}" = "1" ]; then
			echo "b true"
		else
			echo "b false"
		fi
		exit 0
		;;
	*" SetVisible b true "*)
		echo "OSK_SET_TRUE" >> "${EVENTS_LOG}"
		exit 0
		;;
	*" SetVisible b false "*)
		echo "OSK_SET_FALSE" >> "${EVENTS_LOG}"
		exit 0
		;;
esac
exit 1
EOF
cat > "${STUB_BIN}/grim" <<EOF
#!/bin/sh
out="\$1"
case "\${out}" in
	*-base-*.png)
		echo "GRIM_BASE:\${out}" >> "${EVENTS_LOG}"
		mode="baseline"
		;;
	*)
		echo "GRIM_SHOT:\${out}" >> "${EVENTS_LOG}"
		if [ "\${MOCK_GRIM_FAIL:-0}" = "1" ]; then
			echo "grim failed to capture" >&2
			exit 1
		fi
		if [ "\${MOCK_OSK_SAME_PIXELS:-0}" = "1" ]; then
			mode="baseline"
		elif [ "\${MOCK_OSK_BLANK_BOTTOM:-0}" = "1" ]; then
			mode="blank_editor"
		else
			mode="osk_visible"
		fi
		;;
esac
python3 - "\${out}" "\${mode}" <<'PYEOF'
import struct, sys, zlib
path, mode = sys.argv[1], sys.argv[2]
w, h = 80, 100
rows = []
y_cut = int(h * 0.65)
for y in range(h):
    row = bytearray([0])
    for x in range(w):
        if mode == "baseline":
            r, g, b = 20, 24, 32
        elif mode == "blank_editor":
            r, g, b = 36, 36, 36
        else:
            if y < y_cut:
                r, g, b = 36, 36, 36
            else:
                # Simulated rounded key caps & glyph contrasts in bottom 35%
                key_band = ((y - y_cut) % 8) in (2, 3, 4, 5)
                key_cell = (x % 10) not in (0, 9)
                if key_band and key_cell:
                    if (x % 10) in (4, 5) and ((y - y_cut) % 8) in (3, 4):
                        r, g, b = 20, 20, 20
                    else:
                        r, g, b = 220, 224, 230
                else:
                    r, g, b = 18, 20, 24
        row.extend((r, g, b))
    rows.append(bytes(row))
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
idat = zlib.compress(b"".join(rows))
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
open(path, "wb").write(png)
PYEOF
EOF
cat > "${STUB_BIN}/journalctl" <<'EOF'
#!/bin/sh
cursor=""
since=""
mode=""
prev=""
for arg in "$@"; do
	if [ "${prev}" = "--after-cursor" ]; then
		cursor="${arg}"; prev=""; continue
	elif [ "${prev}" = "--since" ]; then
		since="${arg}"; prev=""; continue
	fi
	case "${arg}" in
		--after-cursor) prev="--after-cursor" ;;
		--after-cursor=*) cursor="${arg#--after-cursor=}" ;;
		--since) prev="--since" ;;
		--since=*) since="${arg#--since=}" ;;
		greetd.service) mode="greetd" ;;
		systemd-coredump) mode="coredump" ;;
		_UID=*|--user) [ -z "${mode}" ] && mode="user" ;;
	esac
done

entry_visible() {
	python3 - "${cursor}" "${since}" "$1" "$2" <<'PY'
import re, sys
cur, s, ev_idx, ev_ts = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
if cur:
    m = re.search(r"(?:^|;)i=(\d+)(?:;|$)", cur)
    cur_idx = int(m.group(1)) if m else 0
    sys.exit(0 if ev_idx > cur_idx else 1)
if s:
    sv = float(s[1:]) if s.startswith("@") else 0.0
    sys.exit(0 if ev_ts >= sv else 1)
sys.exit(0)
PY
}

if [ "${mode}" = "coredump" ]; then
	if [ "${MOCK_SESSION_CRASH:-}" = "core" ] && entry_visible 35 1796858010.0; then
		echo "Dec 09 23:15:10 mb011 systemd-coredump[999]: Process 555 (keel) of user 1000 dumped core."
	fi
	exit 0
fi

if [ "${mode}" = "user" ]; then
	if [ "${MOCK_SESSION_JOURNAL_UNREADABLE:-0}" = "1" ]; then
		exit 1
	fi
	if [ "${MOCK_SESSION_CRASH:-}" = "pre_restart_only" ] && entry_visible 21 1796858000.1 && ! entry_visible 25 1796858000.5; then
		echo "Dec 09 23:15:01 mb011 rudder[400]: Error flushing display: Broken pipe"
	fi
	if entry_visible 28 1796858005.0; then
		echo "Dec 09 23:15:05 mb011 systemd[1000]: deck.service: Main process exited, code=exited, status=0/SUCCESS"
		case "${MOCK_SESSION_CRASH:-}" in
			exit1)
				echo "Dec 09 23:15:08 mb011 systemd[1000]: deck.service: Main process exited, code=exited, status=1/FAILURE"
				echo "Dec 09 23:15:08 mb011 systemd[1000]: deck.service: Failed with result 'exit-code'."
				;;
			broken_pipe)
				echo "Dec 09 23:15:09 mb011 rudder[501]: Error flushing display: Broken pipe"
				;;
		esac
	fi
	exit 0
fi

# Default: greetd.service matching real mb011 boot sequence
if entry_visible 1 1796837763.0; then
	echo "Dec 09 17:36:03 mb011 systemd[1]: Started greetd.service - Greeter daemon."
fi
if entry_visible 4 1796840067.0; then
	echo "Dec 09 18:14:27 mb011 systemd[1]: Stopping greetd.service - Greeter daemon..."
	echo "Dec 09 18:14:27 mb011 systemd[1]: Stopped greetd.service - Greeter daemon."
	echo "Dec 09 18:14:27 mb011 systemd[1]: Started greetd.service - Greeter daemon."
fi
if [ "${MOCK_GREETD_RESTARTS:-0}" -gt 0 ] && entry_visible 12 1796846184.0; then
	echo "Dec 09 19:56:23 mb011 greetd[4663]: error: check_children: greeter exited without creating a session"
	echo "Dec 09 19:56:24 mb011 systemd[1]: greetd.service: Scheduled restart job, restart counter is at 1."
	echo "Dec 09 19:56:24 mb011 systemd[1]: Started greetd.service - Greeter daemon."
fi
# Optional event right before deploy --since boundary (index 19, ts 1796857999.9)
if [ "${MOCK_PRE_SINCE_SCHED:-0}" -gt 0 ] && entry_visible 19 1796857999.9; then
	echo "Dec 09 23:15:00 mb011 systemd[1]: greetd.service: Scheduled restart job, restart counter is at 1."
	echo "Dec 09 23:15:00 mb011 systemd[1]: Started greetd.service - Greeter daemon."
fi
# Deliberate deploy systemctl restart greetd.service (index 21..23, ts 1796858000.0)
if entry_visible 21 1796858000.0; then
	echo "Dec 09 23:15:01 mb011 systemd[1]: Stopping greetd.service - Greeter daemon..."
	echo "Dec 09 23:15:01 mb011 systemd[1]: greetd.service: Deactivated successfully."
	echo "Dec 09 23:15:01 mb011 systemd[1]: Stopped greetd.service - Greeter daemon."
	echo "Dec 09 23:15:01 mb011 systemd[1]: Started greetd.service - Greeter daemon."
fi
# Post-checkpoint unexpected scheduled restart (index 30, ts 1796858015.0)
if [ "${MOCK_POST_CURSOR_RESTARTS:-0}" -gt 0 ] && entry_visible 30 1796858015.0; then
	echo "Dec 09 23:15:15 mb011 systemd[1]: greetd.service: Scheduled restart job, restart counter is at 1."
	echo "Dec 09 23:15:15 mb011 systemd[1]: Started greetd.service - Greeter daemon."
fi
EOF
chmod +x "${STUB_BIN}"/*

FAKE_SSH="${TMPDIR_ROOT}/fake-ssh"
cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
printf '%s\n' "\$*" > "${SSH_ARGS_LOG}"
echo "SSH_CALL" >> "${SSH_CALLS_LOG}"
if [ "\${MOCK_SSH_FAIL:-0}" = "1" ]; then
	cat >/dev/null
	exit 255
fi
cmd="\${@: -1}"
PATH="${STUB_BIN}:\${PATH}" eval "\${cmd%%bash -s}" bash -s <<< "\$(cat)"
EOF
chmod +x "${FAKE_SSH}"

run_case() {
	: > "${EVENTS_LOG}"
	: > "${SSH_CALLS_LOG}"
	if [ "${MOCK_START_BLANKED:-0}" = "1" ] || [ "${MOCK_STAY_BLANKED:-0}" = "1" ]; then
		echo "1" > "${BLANK_STATE_FILE}"
		printf '4\n' > "${BL_DIR}/s6e3had-backlight/bl_power"
	else
		echo "0" > "${BLANK_STATE_FILE}"
		printf '0\n' > "${BL_DIR}/s6e3had-backlight/bl_power"
	fi
	P3S_SSH_CMD="${FAKE_SSH}" \
	P3S_RUNTIME_DIR="${RT_DIR}" \
	P3S_SYS_BACKLIGHT_DIR="${BL_DIR}" \
	P3S_DISPLAY_WAKE_WAIT=0 \
	P3S_EDITOR_WAIT=0 \
	P3S_OSK_GRIM_WAIT=0 \
	P3S_WAKE_CMD="${STUB_BIN}/wake-tap" \
	P3S_EDITOR_CMD="${STUB_BIN}/gnome-text-editor" \
	P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/usr/bin/keel" \
	P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/usr/libexec/deck" \
	P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/usr/bin/rudder" \
	P3S_TOUCH_ACCEPT_CMD="${STUB_BIN}/p3s-touch-accept" \
	"$@"
}

# 2. Positive fake-SSH test starting idle-blanked (Enabled=no, bl_power=4) -> wake -> Unknown-1 + OSK_VISIBLE_PIXELS=yes
OUT_UNK="${TMPDIR_ROOT}/out-unknown1"
POS_UNK=$(P3S_PROC_DIR="${PROC_OK}" MOCK_OUT_NAME="Unknown-1" MOCK_START_BLANKED=1 \
	run_case "${TARGET}" rescue@10.0.0.2 --out-dir "${OUT_UNK}")
[ "$(wc -l < "${SSH_CALLS_LOG}")" -eq 1 ] || fail "expected single SSH command invocation, got $(wc -l < "${SSH_CALLS_LOG}")"
grep -q 'BatchMode=yes' "${SSH_ARGS_LOG}" || fail "missing BatchMode=yes in SSH opts"
grep -q 'StrictHostKeyChecking=yes' "${SSH_ARGS_LOG}" || fail "SSH must preserve host-key verification"
grep -q 'UINPUT_WAKE:Unknown-1' "${EVENTS_LOG}" || fail "expected wake trigger when starting blanked: $(cat "${EVENTS_LOG}")"
LAST_LINE=$(tail -n1 <<< "${POS_UNK}")
grep -qE '^OMNIPHA_ACCEPT_PASS .*output=Unknown-1 .*phys='\''71x158 mm'\'' .*enabled=yes OSK_VISIBLE_PIXELS=yes keel=0.59.0-1omnipha6 .*greetd_restarts=0 ' <<< "${LAST_LINE}" \
	|| fail "unexpected positive summary line: ${LAST_LINE}"
[ -s "${OUT_UNK}/baseline.png" ] && [ -s "${OUT_UNK}/osk-visible.png" ] || fail "expected both baseline.png and osk-visible.png in --out-dir"
EVENT_ORDER=$(sed -E 's/:.*//' "${EVENTS_LOG}" | paste -sd',')
[ "${EVENT_ORDER}" = "UINPUT_WAKE,GET_NAME_OWNER,OSK_SET_FALSE,GRIM_BASE,EDITOR_START,OSK_GET_VISIBLE,OSK_SET_TRUE,GRIM_SHOT,EDITOR_STOP,OSK_SET_FALSE" ] \
	|| fail "unexpected wake/editor/OSK order: ${EVENT_ORDER}"
REMOTE_SHOTS=$(awk -F: '/^GRIM_/ {print $2}' "${EVENTS_LOG}")
for rp in ${REMOTE_SHOTS}; do
	[ ! -e "${rp}" ] || fail "remote /tmp PNG not cleaned up: ${rp}"
done
ok "idle-blanked display wakes up, focuses gnome-text-editor, compares bottom-35% PNG pixels, keeps both PNGs, and cleans up"

# 3. Positive test when editor focus auto-shows OSK (Visible=b true) + real DSI-1 output name
OUT_DSI="${TMPDIR_ROOT}/out-dsi1"
POS_DSI=$(P3S_PROC_DIR="${PROC_OK}" MOCK_OUT_NAME="DSI-1" MOCK_OSK_AUTO_VISIBLE=1 \
	run_case "${TARGET}" 10.0.0.2 --out-dir "${OUT_DSI}")
tail -n1 <<< "${POS_DSI}" | grep -qE '^OMNIPHA_ACCEPT_PASS .*output=DSI-1 .*OSK_VISIBLE_PIXELS=yes ' \
	|| fail "expected DSI-1 auto-visible positive pass: ${POS_DSI}"
AUTO_ORDER=$(sed -E 's/:.*//' "${EVENTS_LOG}" | paste -sd',')
[ "${AUTO_ORDER}" = "GET_NAME_OWNER,OSK_SET_FALSE,GRIM_BASE,EDITOR_START,OSK_GET_VISIBLE,GRIM_SHOT,EDITOR_STOP,OSK_SET_FALSE" ] \
	|| fail "expected auto-shown OSK path without redundant SetVisible true: ${AUTO_ORDER}"
ok "auto-shown OSK on editor focus + DSI-1 connector name accepted cleanly"

# 4. Negative controls (all must exit non-zero and end with OMNIPHA_ACCEPT_FAIL)
expect_fail() {
	local name="$1" needle="$2" out_dir="${TMPDIR_ROOT}/neg-$1"
	shift 2
	local out=""
	if out=$("$@" --out-dir "${out_dir}" 2>&1); then
		fail "negative case ${name} unexpectedly succeeded"
	fi
	if grep -q 'OMNIPHA_ACCEPT_PASS' <<< "${out}"; then
		fail "negative case ${name} printed OMNIPHA_ACCEPT_PASS"
	fi
	tail -n1 <<< "${out}" | grep -qE '^OMNIPHA_ACCEPT_FAIL ' \
		|| fail "negative case ${name} missing single-line OMNIPHA_ACCEPT_FAIL summary: ${out}"
	grep -qE "${needle}" <<< "${out}" || fail "negative case ${name} missing '${needle}': ${out}"
}

P3S_PROC_DIR="${PROC_OPT}" expect_fail "opt-procs" 'FAIL: \[usr_procs\]' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_DPKG_MISSING_KEEL=1 expect_fail "missing-keel-pkg" 'FAIL: \[dpkg_versions\]' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_PHYS_MM="381x846 mm" expect_fail "wrong-phys-mm" 'FAIL: \[wlr_randr_mm\]' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_STAY_BLANKED=1 expect_fail "stays-blanked" 'FAIL: \[display_enabled_backlight\].*remained off/blanked after wake' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_OSK_SAME_PIXELS=1 expect_fail "osk-unchanged-pixels" 'FAIL: \[osk_screenshot\] OSK_VISIBLE_PIXELS=no' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_OSK_BLANK_BOTTOM=1 expect_fail "osk-blank-editor-bottom" 'FAIL: \[osk_screenshot\] OSK_VISIBLE_PIXELS=no' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_TOUCH_FAIL=1 expect_fail "touch-fail" 'FAIL: \[touch_accept\]' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_GREETD_RESTARTS=1 expect_fail "greetd-restarts-standalone" 'FAIL: \[greetd_restarts\] restarts=1 .*scope=boot' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_GREETD_RESTARTS=1 MOCK_POST_CURSOR_RESTARTS=1 expect_fail "post-cursor-restart" 'FAIL: \[greetd_restarts\] restarts=1 .*scope=cursor=s=testboot;i=20' \
	run_case "${TARGET}" 10.0.0.2 --after-cursor 's=testboot;i=20' --session-after-cursor 's=testboot;i=24'
P3S_PROC_DIR="${PROC_OK}" MOCK_GREETD_RESTARTS=1 MOCK_POST_CURSOR_RESTARTS=1 expect_fail "post-since-restart" 'FAIL: \[greetd_restarts\] restarts=1 .*scope=since=@1796858000\.000000' \
	run_case "${TARGET}" 10.0.0.2 --since @1796858000.000000 --session-since @1796858000.500000
P3S_PROC_DIR="${PROC_OK}" MOCK_SESSION_CRASH=exit1 expect_fail "session-crash-exit1" 'FAIL: \[session_crashes\] crashes=2.*deck\.service' \
	run_case "${TARGET}" 10.0.0.2 --after-cursor 's=testboot;i=20' --session-after-cursor 's=testboot;i=24'
P3S_PROC_DIR="${PROC_OK}" MOCK_SESSION_CRASH=broken_pipe expect_fail "session-crash-broken-pipe" 'FAIL: \[session_crashes\] crashes=1.*Broken pipe' \
	run_case "${TARGET}" 10.0.0.2 --after-cursor 's=testboot;i=20' --session-after-cursor 's=testboot;i=24'
P3S_PROC_DIR="${PROC_OK}" MOCK_SESSION_CRASH=core expect_fail "session-crash-coredump" 'FAIL: \[session_crashes\] crashes=1.*dumped core' \
	run_case "${TARGET}" 10.0.0.2 --after-cursor 's=testboot;i=20' --session-after-cursor 's=testboot;i=24'
P3S_PROC_DIR="${PROC_OK}" MOCK_SESSION_JOURNAL_UNREADABLE=1 expect_fail "session-journal-unreadable" 'FAIL: \[session_crashes\] user session journal missing or unreadable' \
	run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_SSH_FAIL=1 expect_fail "ssh-fail" 'reason=ssh_failed' run_case "${TARGET}" 10.0.0.2

# 5. Pre-checkpoint scheduled restart ignored + deliberate systemctl restart alone -> PASS; timestamp fallback boundary -> PASS
OUT_DEP_CUR="${TMPDIR_ROOT}/out-deploy-cursor"
DEP_CUR=$(P3S_PROC_DIR="${PROC_OK}" MOCK_GREETD_RESTARTS=1 MOCK_SESSION_CRASH=pre_restart_only \
	run_case "${TARGET}" 10.0.0.2 --after-cursor 's=testboot;i=20' --session-after-cursor 's=testboot;i=24' --out-dir "${OUT_DEP_CUR}")
grep -qE '^PASS: \[greetd_restarts\] restarts=0 \(started=1, max=0, scope=cursor=s=testboot;i=20\)' <<< "${DEP_CUR}" \
	|| fail "cursor checkpoint did not isolate deliberate restart cleanly: ${DEP_CUR}"
grep -qE '^PASS: \[session_crashes\] crashes=0 \(scope=cursor=s=testboot;i=24\)' <<< "${DEP_CUR}" \
	|| fail "session cursor did not exclude pre-restart teardown noise cleanly: ${DEP_CUR}"
tail -n1 <<< "${DEP_CUR}" | grep -qE '^OMNIPHA_ACCEPT_PASS .*greetd_restarts=0 session_crashes=0 ' \
	|| fail "cursor deploy-only summary unexpected: ${DEP_CUR}"

# Deliberate systemctl restart alone without checkpoint -> PASS even standalone
OUT_DELIB="${TMPDIR_ROOT}/out-deliberate-only"
DELIB_OUT=$(P3S_PROC_DIR="${PROC_OK}" MOCK_GREETD_RESTARTS=0 \
	run_case "${TARGET}" 10.0.0.2 --out-dir "${OUT_DELIB}")
grep -qE '^PASS: \[greetd_restarts\] restarts=0 \(started=3, max=0, scope=boot\)' <<< "${DELIB_OUT}" \
	|| fail "deliberate restart alone failed standalone: ${DELIB_OUT}"

# Fallback --since boundary check: 1796857999.9 < 1796858000.0 ignored, >= 1796858000.0 deliberate restart passes
OUT_SINCE="${TMPDIR_ROOT}/out-since-boundary"
SINCE_OUT=$(P3S_PROC_DIR="${PROC_OK}" MOCK_GREETD_RESTARTS=1 MOCK_PRE_SINCE_SCHED=1 MOCK_SESSION_CRASH=pre_restart_only \
	run_case "${TARGET}" 10.0.0.2 --since @1796858000.000000 --session-since @1796858000.500000 --out-dir "${OUT_SINCE}")
grep -qE '^PASS: \[greetd_restarts\] restarts=0 \(started=1, max=0, scope=since=@1796858000\.000000\)' <<< "${SINCE_OUT}" \
	|| fail "fallback --since boundary check failed: ${SINCE_OUT}"
ok "cursor checkpoints ignore pre-checkpoint scheduled restarts, accept deliberate restart alone, enforce strict standalone/post-checkpoint fails, and check --since boundary"

# Negative grim failure must still kill editor and restore SetVisible=false
OUT_GRIM_FAIL="${TMPDIR_ROOT}/neg-grim-fail"
if GRIM_FAIL_OUT=$(P3S_PROC_DIR="${PROC_OK}" MOCK_GRIM_FAIL=1 run_case "${TARGET}" 10.0.0.2 --out-dir "${OUT_GRIM_FAIL}" 2>&1); then
	fail "grim failure case unexpectedly succeeded"
fi
grep -q 'FAIL: \[osk_screenshot\]' <<< "${GRIM_FAIL_OUT}" || fail "missing osk_screenshot failure: ${GRIM_FAIL_OUT}"
[ -s "${OUT_GRIM_FAIL}/baseline.png" ] || fail "expected baseline.png retained on grim OSK failure"
[ ! -e "${OUT_GRIM_FAIL}/osk-visible.png" ] || fail "failed grim should not produce osk-visible.png"
GRIM_FAIL_ORDER=$(sed -E 's/:.*//' "${EVENTS_LOG}" | paste -sd',')
[ "${GRIM_FAIL_ORDER}" = "GET_NAME_OWNER,OSK_SET_FALSE,GRIM_BASE,EDITOR_START,OSK_GET_VISIBLE,OSK_SET_TRUE,GRIM_SHOT,EDITOR_STOP,OSK_SET_FALSE" ] \
	|| fail "grim failure did not stop editor / restore SetVisible=false: ${GRIM_FAIL_ORDER}"
ok "all 16 negative controls fail non-zero, detect restarts/session-crashes/missing OSK pixels, and clean up editor + OSK state"

echo "ALL_TESTS_PASSED (${PASS})"
