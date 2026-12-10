#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-bt-audio-status.sh (#60).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-bt-audio-status.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-bt-audio-status.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & invalid CLI usage guards
[ -x "${TARGET}" ] || fail "p3s-bt-audio-status.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" --unknown-flag >/dev/null 2>&1; then
	fail "expected unknown flag to exit 2"
fi
if "${TARGET}" --port xyz >/dev/null 2>&1; then
	fail "expected non-numeric port to exit 2"
fi
ok "executable, bash -n, and CLI guards pass"

# 2. Default --dry-run does not invoke SSH or create logs
SSH_CALLED="${TMPDIR_ROOT}/ssh_called"
FAKE_SSH="${TMPDIR_ROOT}/fake-ssh"
cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
touch "${SSH_CALLED}"
exit 99
EOF
chmod +x "${FAKE_SSH}"

DRY_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --log "${TMPDIR_ROOT}/dry.log" rescue@10.0.0.2)
[ ! -e "${SSH_CALLED}" ] || fail "dry-run unexpectedly invoked SSH"
[ ! -e "${TMPDIR_ROOT}/dry.log" ] || fail "dry-run must not write a log"
grep -q '^DRY_RUN_OK ' <<< "${DRY_OUT}" || fail "missing DRY_RUN_OK: ${DRY_OUT}"
ok "default --dry-run prints plan without invoking SSH"

setup_fake_remote() {
	local name="$1"
	local root="${TMPDIR_ROOT}/${name}"
	local bin="${root}/bin"
	mkdir -p "${bin}" \
		"${root}/sys/module/bluetooth" \
		"${root}/sys/module/hci_uart" \
		"${root}/sys/class/bluetooth/hci0" \
		"${root}/sys/class/rfkill/rfkill0" \
		"${root}/proc" \
		"${root}/run/user/1000" \
		"${root}/usr/lib/aarch64-linux-gnu/spa-0.2/bluez5"

	printf 'CONFIG_BT=y\nCONFIG_BT_HCIUART=y\nCONFIG_BT_HCIUART_BCM=y\n' | gzip -c > "${root}/proc/config.gz"
	: > "${root}/proc/modules"
	printf 'bluetooth\n' > "${root}/sys/class/rfkill/rfkill0/type"
	printf 'hci0\n' > "${root}/sys/class/rfkill/rfkill0/name"
	printf '0\n' > "${root}/sys/class/rfkill/rfkill0/soft"
	printf '0\n' > "${root}/sys/class/rfkill/rfkill0/hard"
	: > "${root}/usr/lib/aarch64-linux-gnu/spa-0.2/bluez5/libspa-bluez5.so"

	python3 -c "import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()" \
		"${root}/run/user/1000/pipewire-0" 2>/dev/null || true

	cat > "${bin}/uname" <<'EOF'
#!/bin/bash
echo "7.3.0-p3s-rescue"
EOF
	cat > "${bin}/id" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-u" ]; then echo "1000"; else /usr/bin/id "$@"; fi
EOF
	cat > "${bin}/cat" <<EOF
#!/bin/bash
case "\${1:-}" in
/proc/sys/kernel/random/boot_id) /bin/cat "\$1" ;;
/proc/*|/sys/*) /bin/cat "${root}\$1" ;;
*) /bin/cat "\$@" ;;
esac
EOF
	cat > "${bin}/zcat" <<EOF
#!/bin/bash
if [ "\${1:-}" = "/proc/config.gz" ]; then
	/bin/zcat "${root}/proc/config.gz"
else
	/bin/zcat "\$@"
fi
EOF
	cat > "${bin}/rfkill" <<EOF
#!/bin/bash
SOFT=\$(/bin/cat "${root}/sys/class/rfkill/rfkill0/soft")
HARD=\$(/bin/cat "${root}/sys/class/rfkill/rfkill0/hard")
echo "0: hci0: Bluetooth"
if [ "\${SOFT}" = "1" ]; then echo "	Soft blocked: yes"; else echo "	Soft blocked: no"; fi
if [ "\${HARD}" = "1" ]; then echo "	Hard blocked: yes"; else echo "	Hard blocked: no"; fi
EOF
	cat > "${bin}/pgrep" <<'EOF'
#!/bin/bash
echo "454"
EOF
	cat > "${bin}/systemctl" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "show" ]; then
	echo "LoadState=loaded"
	echo "ActiveState=active"
	echo "SubState=running"
	exit 0
fi
exit 1
EOF
	cat > "${bin}/bluetoothctl" <<'EOF'
#!/bin/bash
case "${1:-} ${2:-}" in
"show ")
	echo "Controller 43:89:00:00:1F:AC (public)"
	echo "	Powered: yes"
	;;
"devices Paired"|"devices Connected")
	echo "Device AA:BB:CC:DD:EE:FF Test-A2DP-Speaker"
	;;
"info AA:BB:CC:DD:EE:FF")
	echo "Device AA:BB:CC:DD:EE:FF (public)"
	echo "	Name: Test-A2DP-Speaker"
	echo "	Paired: yes"
	echo "	Trusted: yes"
	echo "	Connected: yes"
	echo "	UUID: Audio Sink (0000110b-0000-1000-8000-00805f9b34fb)"
	;;
esac
EOF
	cat > "${bin}/wpctl" <<'EOF'
#!/bin/bash
case "${1:-}" in
inspect)
	echo '  * node.name = "bluez_output.AA_BB_CC_DD_EE_FF.1"'
	echo '    node.description = "Test-A2DP-Speaker"'
	;;
status)
	echo "Audio"
	echo " ├─ Sinks:"
	echo " *   48. Test-A2DP-Speaker [vol: 0.75]"
	echo " └─ Sources:"
	;;
*) exit 1 ;;
esac
EOF
	cat > "${bin}/pw-cli" <<'EOF'
#!/bin/bash
echo '  * node.name = "bluez_output.AA_BB_CC_DD_EE_FF.1"'
EOF
	chmod +x "${bin}/uname" "${bin}/id" "${bin}/cat" "${bin}/zcat" \
		"${bin}/rfkill" "${bin}/pgrep" "${bin}/systemctl" "${bin}/bluetoothctl" \
		"${bin}/wpctl" "${bin}/pw-cli"
	echo "${root}"
}

make_rewriting_ssh() {
	local root="$1"
	local ssh_log="$2"
	local minimal_path="${root}/bin:/bin:/usr/bin"
	cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
printf 'ARGS: %s\n' "\$*" >> "${ssh_log}"
while [ \$# -gt 0 ]; do
	case "\$1" in
	-p|-i|-o) shift 2 ;;
	*) shift ;;
	esac
done
SCRIPT=\$(cat)
SCRIPT=\${SCRIPT//\/sys\/module/${root}\/sys\/module}
SCRIPT=\${SCRIPT//\/sys\/class\/bluetooth/${root}\/sys\/class\/bluetooth}
SCRIPT=\${SCRIPT//\/sys\/class\/rfkill/${root}\/sys\/class\/rfkill}
SCRIPT=\${SCRIPT//\/proc\/config.gz/${root}\/proc\/config.gz}
SCRIPT=\${SCRIPT//\/proc\/modules/${root}\/proc\/modules}
SCRIPT=\${SCRIPT//\/run\/user\/1000/${root}\/run\/user\/1000}
SCRIPT=\${SCRIPT//\/usr\/lib\/aarch64-linux-gnu\/spa-0.2/${root}\/usr\/lib\/aarch64-linux-gnu\/spa-0.2}
PATH="${minimal_path}" bash -s <<< "\${SCRIPT}"
EOF
	chmod +x "${FAKE_SSH}"
}

# 3. Positive case: BT controller + bluetoothd + connected peer + bluez_output sink -> BT_AUDIO_READY
R1=$(setup_fake_remote "ready")
make_rewriting_ssh "${R1}" "${R1}/ssh.args"
KH_FILE="${TMPDIR_ROOT}/known_hosts"
printf '10.0.0.2 ssh-ed25519 AAAATESTKEY\n' > "${KH_FILE}"

OUT1=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --known-hosts "${KH_FILE}" --log "${TMPDIR_ROOT}/ready.log" rescue@10.0.0.2)
grep -q '^BT_AUDIO_READY ' <<< "${OUT1}" || fail "expected BT_AUDIO_READY: ${OUT1}"
grep -q 'CONFIG_BT=y' "${TMPDIR_ROOT}/ready.log" || fail "missing CONFIG_BT=y in log"
grep -q 'BT_CONTROLLERS: hci0' "${TMPDIR_ROOT}/ready.log" || fail "missing hci0 in log"
grep -q 'bluez_output.AA_BB_CC_DD_EE_FF.1' "${TMPDIR_ROOT}/ready.log" || fail "missing bluez_output sink in log"
grep -q 'StrictHostKeyChecking=accept-new' "${R1}/ssh.args" || fail "missing accept-new option"
grep -q 'AAAATESTKEY' "${KH_FILE}" || fail "known_hosts modified"
ok "positive connected BT A2DP run returns BT_AUDIO_READY and preserves known_hosts"

# 4. No controller -> tolerates bluetoothctl "No default controller available" and returns BT_AUDIO_NO_HW
R2=$(setup_fake_remote "no-ctrl")
rm -rf "${R2}/sys/class/bluetooth/hci0" "${R2}/sys/class/rfkill/rfkill0"
cat > "${R2}/bin/bluetoothctl" <<'EOF'
#!/bin/bash
echo "No default controller available"
exit 1
EOF
chmod +x "${R2}/bin/bluetoothctl"
make_rewriting_ssh "${R2}" "${R2}/ssh.args"

OUT2=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/noctrl.log" rescue@10.0.0.2)
grep -q '^BT_AUDIO_NO_HW ' <<< "${OUT2}" || fail "expected BT_AUDIO_NO_HW for missing controller: ${OUT2}"
grep -q 'BTCTL_CONTROLLER: absent' "${TMPDIR_ROOT}/noctrl.log" || fail "expected BTCTL_CONTROLLER: absent in log"
ok "missing BT controller handled gracefully as BT_AUDIO_NO_HW"

# 5. No PipeWire socket/wpctl -> tolerated cleanly without starting services
R3=$(setup_fake_remote "no-pw")
rm -f "${R3}/run/user/1000/pipewire-0"
make_rewriting_ssh "${R3}" "${R3}/ssh.args"

OUT3=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nopw.log" rescue@10.0.0.2)
grep -q '^BT_AUDIO_READY ' <<< "${OUT3}" || fail "missing PipeWire should still report BT_AUDIO_READY when connected: ${OUT3}"
grep -q 'pipewire=absent' "${TMPDIR_ROOT}/nopw.log" || fail "expected pipewire=absent in log"
ok "missing PipeWire/WirePlumber tolerated cleanly without starting services"

# 6. Blocked rfkill -> fail-closed BT_AUDIO_FAIL stage=rfkill
R4=$(setup_fake_remote "rfkill-blocked")
printf '1\n' > "${R4}/sys/class/rfkill/rfkill0/soft"
make_rewriting_ssh "${R4}" "${R4}/ssh.args"

ERR4=""
if ERR4=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/rfkill.log" rescue@10.0.0.2 2>&1); then
	fail "expected rfkill soft-block to fail"
fi
grep -q 'BT_AUDIO_ERR stage=rfkill' "${TMPDIR_ROOT}/rfkill.log" || fail "missing BT_AUDIO_ERR stage=rfkill in log"
grep -q 'BT_AUDIO_FAIL stage=rfkill' <<< "${ERR4}" || fail "missing BT_AUDIO_FAIL stage=rfkill on stderr"
ok "blocked rfkill fails closed with BT_AUDIO_FAIL stage=rfkill"

# 7. Failing stage (systemctl failure) surfaces stderr and BT_AUDIO_FAIL stage=bluetoothd
R5=$(setup_fake_remote "fail-stage")
cat > "${R5}/bin/systemctl" <<'EOF'
#!/bin/bash
echo "Failed to connect to bus: Operation not permitted" >&2
exit 1
EOF
chmod +x "${R5}/bin/systemctl"
make_rewriting_ssh "${R5}" "${R5}/ssh.args"

ERR5=""
if ERR5=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/failstage.log" rescue@10.0.0.2 2>&1); then
	fail "expected failing systemctl stage to fail"
fi
grep -q 'BT_AUDIO_ERR stage=bluetoothd' "${TMPDIR_ROOT}/failstage.log" || fail "missing BT_AUDIO_ERR stage=bluetoothd in log"
grep -q 'Operation not permitted' "${TMPDIR_ROOT}/failstage.log" || fail "missing stderr in log"
grep -q 'BT_AUDIO_FAIL stage=bluetoothd' <<< "${ERR5}" || fail "missing BT_AUDIO_FAIL stage=bluetoothd on stderr"
ok "failing remote stage surfaces stderr and BT_AUDIO_FAIL stage name"

echo "ALL_TESTS_PASSED (${PASS})"
