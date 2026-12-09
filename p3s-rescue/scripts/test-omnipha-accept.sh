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
mkdir -p "${BL_DIR}/panel0-backlight"
printf '128\n' > "${BL_DIR}/panel0-backlight/brightness"
printf '255\n' > "${BL_DIR}/panel0-backlight/max_brightness"
printf '0\n' > "${BL_DIR}/panel0-backlight/bl_power"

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
SHOT_TMP_GLOB=""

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
cat > "${STUB_BIN}/wlr-randr" <<'EOF'
#!/bin/sh
name="${MOCK_OUT_NAME:-Unknown-1}"
phys="${MOCK_PHYS_MM:-71x158 mm}"
enabled="${MOCK_ENABLED:-yes}"
cat <<OUT
${name} "Unknown"
  Physical size: ${phys}
  Enabled: ${enabled}
  Modes:
    1440x3200 px, 60.000000 Hz (preferred, current)
OUT
EOF
cat > "${STUB_BIN}/p3s-touch-accept" <<'EOF'
#!/bin/sh
if [ "${MOCK_TOUCH_FAIL:-0}" = "1" ]; then
	echo "FAIL: [touch-irq-delta] irq delta=0"
	echo "SUMMARY: pass=3 fail=1 RESULT=FAIL"
	exit 1
fi
echo "PASS: [SYNTHETIC-UINPUT] uinput sequence observed"
echo "SUMMARY: pass=4 fail=0 RESULT=PASS"
EOF
cat > "${STUB_BIN}/busctl" <<EOF
#!/bin/sh
case " \$* " in
	*" GetNameOwner s sm.puri.OSK0 "*)
		echo "GET_NAME_OWNER" >> "${EVENTS_LOG}"
		echo 's ":1.232"'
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
echo "GRIM_SHOT:\$1" >> "${EVENTS_LOG}"
if [ "\${MOCK_GRIM_FAIL:-0}" = "1" ]; then
	echo "grim failed to capture" >&2
	exit 1
fi
printf '\211PNG\r\n\032\nMOCK_OMNIPHA_OSK_PNG' > "\$1"
EOF
cat > "${STUB_BIN}/journalctl" <<'EOF'
#!/bin/sh
echo "Dec 09 19:00:10 mb011 systemd[1]: Started greetd.service - Greeter daemon."
if [ "${MOCK_GREETD_RESTARTS:-0}" -gt 0 ]; then
	echo "Dec 09 19:00:25 mb011 systemd[1]: greetd.service: Scheduled restart job, restart counter is at 1."
	echo "Dec 09 19:00:26 mb011 systemd[1]: Started greetd.service - Greeter daemon."
fi
echo "Dec 09 19:10:00 mb011 systemd[1]: Started greetd.service - Greeter daemon."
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
	P3S_SSH_CMD="${FAKE_SSH}" \
	P3S_RUNTIME_DIR="${RT_DIR}" \
	P3S_SYS_BACKLIGHT_DIR="${BL_DIR}" \
	P3S_OSK_GRIM_WAIT=0 \
	P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/usr/bin/keel" \
	P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/usr/libexec/deck" \
	P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/usr/bin/rudder" \
	P3S_TOUCH_ACCEPT_CMD="${STUB_BIN}/p3s-touch-accept" \
	"$@"
}

# 2. Positive fake-SSH test with Unknown-1 output
OUT_UNK="${TMPDIR_ROOT}/out-unknown1"
POS_UNK=$(P3S_PROC_DIR="${PROC_OK}" MOCK_OUT_NAME="Unknown-1" \
	run_case "${TARGET}" rescue@10.0.0.2 --out-dir "${OUT_UNK}")
[ "$(wc -l < "${SSH_CALLS_LOG}")" -eq 1 ] || fail "expected single SSH command invocation, got $(wc -l < "${SSH_CALLS_LOG}")"
grep -q 'BatchMode=yes' "${SSH_ARGS_LOG}" || fail "missing BatchMode=yes in SSH opts"
grep -q 'StrictHostKeyChecking=yes' "${SSH_ARGS_LOG}" || fail "SSH must preserve host-key verification"
LAST_LINE=$(tail -n1 <<< "${POS_UNK}")
grep -qE '^OMNIPHA_ACCEPT_PASS .*output=Unknown-1 .*phys='\''71x158 mm'\'' .*enabled=yes .*keel=0.59.0-1omnipha6 .*greetd_restarts=0 ' <<< "${LAST_LINE}" \
	|| fail "unexpected positive summary line: ${LAST_LINE}"
[ -s "${OUT_UNK}/osk-visible.png" ] || fail "missing copied osk-visible.png"
python3 - "${OUT_UNK}/osk-visible.png" <<'PYEOF'
import sys
data = open(sys.argv[1], "rb").read()
assert data.startswith(b"\x89PNG\r\n\x1a\n"), f"bad PNG magic: {data[:8]!r}"
PYEOF
EVENT_ORDER=$(sed -E 's/:.*//' "${EVENTS_LOG}" | paste -sd',')
[ "${EVENT_ORDER}" = "GET_NAME_OWNER,OSK_SET_TRUE,GRIM_SHOT,OSK_SET_FALSE" ] \
	|| fail "unexpected OSK/grim order: ${EVENT_ORDER}"
REMOTE_PNG=$(awk -F: '/^GRIM_SHOT:/ {print $2}' "${EVENTS_LOG}")
[ ! -e "${REMOTE_PNG}" ] || fail "remote /tmp PNG not cleaned up: ${REMOTE_PNG}"
ok "single-SSH positive run passes with Unknown-1, OSK SetVisible toggle, grim copy, and cleanup"

# 3. Positive fake-SSH test with DSI-1 connector name
OUT_DSI="${TMPDIR_ROOT}/out-dsi1"
POS_DSI=$(P3S_PROC_DIR="${PROC_OK}" MOCK_OUT_NAME="DSI-1" \
	run_case "${TARGET}" 10.0.0.2 --out-dir "${OUT_DSI}")
tail -n1 <<< "${POS_DSI}" | grep -qE '^OMNIPHA_ACCEPT_PASS .*output=DSI-1 ' \
	|| fail "expected DSI-1 positive pass: ${POS_DSI}"
ok "real connector output name (DSI-1) accepted cleanly"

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
P3S_PROC_DIR="${PROC_OK}" MOCK_ENABLED="no" expect_fail "disabled-output" 'FAIL: \[display_enabled_backlight\]' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_TOUCH_FAIL=1 expect_fail "touch-fail" 'FAIL: \[touch_accept\]' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_GREETD_RESTARTS=1 expect_fail "greetd-restarts" 'FAIL: \[greetd_restarts\]' run_case "${TARGET}" 10.0.0.2
P3S_PROC_DIR="${PROC_OK}" MOCK_SSH_FAIL=1 expect_fail "ssh-fail" 'reason=ssh_failed' run_case "${TARGET}" 10.0.0.2

# grim failure must fail screenshot check AND still reset OSK SetVisible back to false
OUT_GRIM_FAIL="${TMPDIR_ROOT}/neg-grim-fail"
if GRIM_FAIL_OUT=$(P3S_PROC_DIR="${PROC_OK}" MOCK_GRIM_FAIL=1 run_case "${TARGET}" 10.0.0.2 --out-dir "${OUT_GRIM_FAIL}" 2>&1); then
	fail "grim failure case unexpectedly succeeded"
fi
grep -q 'FAIL: \[osk_screenshot\]' <<< "${GRIM_FAIL_OUT}" || fail "missing osk_screenshot failure: ${GRIM_FAIL_OUT}"
[ ! -e "${OUT_GRIM_FAIL}/osk-visible.png" ] || fail "failed grim should not produce osk-visible.png"
GRIM_FAIL_ORDER=$(sed -E 's/:.*//' "${EVENTS_LOG}" | paste -sd',')
[ "${GRIM_FAIL_ORDER}" = "GET_NAME_OWNER,OSK_SET_TRUE,GRIM_SHOT,OSK_SET_FALSE" ] \
	|| fail "grim failure did not restore SetVisible=false: ${GRIM_FAIL_ORDER}"
ok "all 8 negative controls fail non-zero and restore SetVisible=false even on grim error"

echo "ALL_TESTS_PASSED (${PASS})"
