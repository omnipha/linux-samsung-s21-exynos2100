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

# 3. Direct unit tests of real p3s_bt_classify_facts & p3s_bt_extract_sink_mac_us
P3S_BT_SOURCE_ONLY=1 source "${TARGET}"

# 3a. Connected non-audio peer without sink -> NO_HW non_audio_peer_only
OUT=$(p3s_bt_classify_facts 1 0 "hci0" 1 "" "11:22:33:44:55:66" 1 1 "")
grep -q '^BT_AUDIO_RESULT=NO_HW reason=non_audio_peer_only ' <<< "${OUT}" || fail "unit non-audio peer wrong: ${OUT}"

# 3b. Stale sink but disconnected peer -> NO_HW stale_sink_no_connected_peer
OUT=$(p3s_bt_classify_facts 1 0 "hci0" 1 "" "" 1 1 "bluez_output.AA_BB_CC_DD_EE_FF.1")
grep -q '^BT_AUDIO_RESULT=NO_HW reason=stale_sink_no_connected_peer ' <<< "${OUT}" || fail "unit stale sink wrong: ${OUT}"

# 3c. Connected A2DP sink without PipeWire/SPA -> FAIL audio_stack_unavailable
OUT=$(p3s_bt_classify_facts 1 0 "hci0" 1 "AA:BB:CC:DD:EE:FF" "" 1 0 "")
grep -q '^BT_AUDIO_RESULT=FAIL stage=pipewire reason=audio_stack_unavailable ' <<< "${OUT}" || fail "unit no-PW wrong: ${OUT}"
OUT=$(p3s_bt_classify_facts 1 0 "hci0" 1 "AA:BB:CC:DD:EE:FF" "" 0 1 "")
grep -q '^BT_AUDIO_RESULT=FAIL stage=pipewire reason=audio_stack_unavailable ' <<< "${OUT}" || fail "unit no-SPA wrong: ${OUT}"

# 3d. Connected matching A2DP sink and node (lowercase MAC, bluez_sink variant) -> READY
OUT=$(p3s_bt_classify_facts 1 0 "hci0" 1 "aa:bb:cc:dd:ee:ff" "" 1 1 "bluez_sink.AA_BB_CC_DD_EE_FF.a2dp_sink")
grep -q '^BT_AUDIO_RESULT=READY reason=connected_a2dp_sink_matched hci=hci0 matched=AA:BB:CC:DD:EE:FF=bluez_sink.AA_BB_CC_DD_EE_FF.a2dp_sink$' <<< "${OUT}" || fail "unit matched wrong: ${OUT}"

# 3e. Mismatched identities or name-only node -> FAIL sink_identity_mismatch
OUT=$(p3s_bt_classify_facts 1 0 "hci0" 1 "AA:BB:CC:DD:EE:FF" "" 1 1 "bluez_output.11_22_33_44_55_66.1")
grep -q '^BT_AUDIO_RESULT=FAIL stage=pipewire reason=sink_identity_mismatch ' <<< "${OUT}" || fail "unit mismatch wrong: ${OUT}"
OUT=$(p3s_bt_classify_facts 1 0 "hci0" 1 "AA:BB:CC:DD:EE:FF" "" 1 1 "bluez_output.TestSpeakerName")
grep -q '^BT_AUDIO_RESULT=FAIL stage=pipewire reason=sink_identity_mismatch ' <<< "${OUT}" || fail "unit non-mac node wrong: ${OUT}"

# 3f. No controller -> NO_HW no_controller
OUT=$(p3s_bt_classify_facts 1 0 "" 1 "" "" 1 1 "")
grep -q '^BT_AUDIO_RESULT=NO_HW reason=no_controller ' <<< "${OUT}" || fail "unit no-ctrl wrong: ${OUT}"

# 3g. Blocked rfkill -> FAIL stage=rfkill
OUT=$(p3s_bt_classify_facts 1 1 "hci0" 1 "AA:BB:CC:DD:EE:FF" "" 1 1 "bluez_output.AA_BB_CC_DD_EE_FF.1")
grep -q '^BT_AUDIO_RESULT=FAIL stage=rfkill ' <<< "${OUT}" || fail "unit rfkill wrong: ${OUT}"
ok "direct unit tests on shared p3s_bt_classify_facts cover all state rules"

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
	echo "Device aa:bb:cc:dd:ee:ff Test-A2DP-Speaker"
	;;
"info AA:BB:CC:DD:EE:FF"|"info aa:bb:cc:dd:ee:ff")
	echo "Device AA:BB:CC:DD:EE:FF (public)"
	echo "	Name: Test-A2DP-Speaker"
	echo "	Paired: yes"
	echo "	Trusted: yes"
	echo "	Connected: yes"
	echo "	UUID: Audio Sink                (0000110b-0000-1000-8000-00805f9b34fb)"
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

# 4. E2E connected matching A2DP sink + node -> BT_AUDIO_READY, preserves known_hosts
R1=$(setup_fake_remote "ready")
make_rewriting_ssh "${R1}" "${R1}/ssh.args"
KH_FILE="${TMPDIR_ROOT}/known_hosts"
printf '10.0.0.2 ssh-ed25519 AAAATESTKEY\n' > "${KH_FILE}"

OUT1=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --known-hosts "${KH_FILE}" --log "${TMPDIR_ROOT}/ready.log" rescue@10.0.0.2)
grep -q '^BT_AUDIO_READY reason=connected_a2dp_sink_matched ' <<< "${OUT1}" || fail "expected BT_AUDIO_READY: ${OUT1}"
grep -q 'CONFIG_BT=y' "${TMPDIR_ROOT}/ready.log" || fail "missing CONFIG_BT=y in log"
grep -q 'StrictHostKeyChecking=accept-new' "${R1}/ssh.args" || fail "missing accept-new option"
grep -q 'AAAATESTKEY' "${KH_FILE}" || fail "known_hosts modified"
ok "e2e connected A2DP sink + MAC-matched PipeWire sink returns BT_AUDIO_READY"

# 5. E2E connected non-audio peer without sink (even with "Audio Sink" spoofed Name:) -> BT_AUDIO_NO_HW
R_HID=$(setup_fake_remote "nonaudio-peer")
cat > "${R_HID}/bin/bluetoothctl" <<'EOF'
#!/bin/bash
case "${1:-} ${2:-}" in
"show ")
	echo "Controller 43:89:00:00:1F:AC (public)"
	echo "	Powered: yes"
	;;
"devices Paired"|"devices Connected")
	echo "Device 11:22:33:44:55:66 BT-Keyboard"
	;;
"info 11:22:33:44:55:66")
	echo "Device 11:22:33:44:55:66 (public)"
	echo "	Name: Fake Audio Sink Keyboard"
	echo "	Paired: yes"
	echo "	Connected: yes"
	echo "	UUID: Human Interface Device... (00001124-0000-1000-8000-00805f9b34fb)"
	;;
esac
EOF
cat > "${R_HID}/bin/wpctl" <<'EOF'
#!/bin/bash
case "${1:-}" in
inspect)
	echo '  * node.name = "auto_null"'
	echo '    node.description = "Dummy Output"'
	;;
status) echo "Audio" ;;
*) exit 1 ;;
esac
EOF
cat > "${R_HID}/bin/pw-cli" <<'EOF'
#!/bin/bash
echo '  * node.name = "auto_null"'
EOF
chmod +x "${R_HID}/bin/bluetoothctl" "${R_HID}/bin/wpctl" "${R_HID}/bin/pw-cli"
make_rewriting_ssh "${R_HID}" "${R_HID}/ssh.args"

OUT_HID=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/hid.log" rescue@10.0.0.2)
grep -q '^BT_AUDIO_NO_HW reason=non_audio_peer_only ' <<< "${OUT_HID}" || fail "connected non-audio peer must report BT_AUDIO_NO_HW: ${OUT_HID}"
ok "e2e connected non-audio peer does not trigger READY (returns BT_AUDIO_NO_HW)"

# 6. E2E stale bluez_output sink with disconnected peer -> BT_AUDIO_NO_HW
R_STALE=$(setup_fake_remote "stale-sink")
cat > "${R_STALE}/bin/bluetoothctl" <<'EOF'
#!/bin/bash
case "${1:-} ${2:-}" in
"show ")
	echo "Controller 43:89:00:00:1F:AC (public)"
	echo "	Powered: yes"
	;;
"devices Paired")
	echo "Device AA:BB:CC:DD:EE:FF Stale-Speaker"
	;;
"devices Connected")
	;;
"info AA:BB:CC:DD:EE:FF")
	echo "Device AA:BB:CC:DD:EE:FF (public)"
	echo "	Name: Stale-Speaker"
	echo "	Paired: yes"
	echo "	Connected: no"
	echo "	UUID: Audio Sink                (0000110b-0000-1000-8000-00805f9b34fb)"
	;;
esac
EOF
chmod +x "${R_STALE}/bin/bluetoothctl"
make_rewriting_ssh "${R_STALE}" "${R_STALE}/ssh.args"

OUT_STALE=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/stale.log" rescue@10.0.0.2)
grep -q '^BT_AUDIO_NO_HW reason=stale_sink_no_connected_peer ' <<< "${OUT_STALE}" || fail "stale sink with disconnected peer must return NO_HW: ${OUT_STALE}"
ok "e2e stale bluez sink with disconnected peer does not trigger READY"

# 7. E2E connected A2DP sink without PipeWire/SPA -> BT_AUDIO_FAIL stage=pipewire reason=audio_stack_unavailable
R3=$(setup_fake_remote "no-pw")
rm -f "${R3}/run/user/1000/pipewire-0"
make_rewriting_ssh "${R3}" "${R3}/ssh.args"

ERR_PW=""
if ERR_PW=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nopw.log" rescue@10.0.0.2 2>&1); then
	fail "connected A2DP peer without PipeWire must fail non-zero, never READY"
fi
grep -q 'BT_AUDIO_FAIL stage=pipewire reason=audio_stack_unavailable ' <<< "${ERR_PW}" || fail "missing audio_stack_unavailable fail: ${ERR_PW}"
grep -q 'pipewire=absent' "${TMPDIR_ROOT}/nopw.log" || fail "expected pipewire=absent in log"
ok "e2e connected A2DP peer without PipeWire fails closed (audio_stack_unavailable)"

# 8. E2E connected A2DP sink with mismatched PipeWire bluez node MAC -> BT_AUDIO_FAIL stage=pipewire reason=sink_identity_mismatch
R_MIS=$(setup_fake_remote "mismatch")
cat > "${R_MIS}/bin/pw-cli" <<'EOF'
#!/bin/bash
echo '  * node.name = "bluez_output.11_22_33_44_55_66.1"'
EOF
cat > "${R_MIS}/bin/wpctl" <<'EOF'
#!/bin/bash
case "${1:-}" in
inspect)
	echo '  * node.name = "bluez_output.11_22_33_44_55_66.1"'
	echo '    node.description = "Test-A2DP-Speaker"'
	;;
status) echo "Audio" ;;
*) exit 1 ;;
esac
EOF
chmod +x "${R_MIS}/bin/pw-cli" "${R_MIS}/bin/wpctl"
make_rewriting_ssh "${R_MIS}" "${R_MIS}/ssh.args"

ERR_MIS=""
if ERR_MIS=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/mismatch.log" rescue@10.0.0.2 2>&1); then
	fail "mismatched peer vs bluez sink MAC must fail closed"
fi
grep -q 'BT_AUDIO_FAIL stage=pipewire reason=sink_identity_mismatch ' <<< "${ERR_MIS}" || fail "missing sink_identity_mismatch fail: ${ERR_MIS}"
ok "e2e mismatched peer vs bluez node identity fails closed (never inferred from name)"

# 9. E2E no controller -> BT_AUDIO_NO_HW reason=no_controller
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
grep -q '^BT_AUDIO_NO_HW reason=no_controller ' <<< "${OUT2}" || fail "expected BT_AUDIO_NO_HW for missing controller: ${OUT2}"
grep -q 'BTCTL_CONTROLLER: absent' "${TMPDIR_ROOT}/noctrl.log" || fail "expected BTCTL_CONTROLLER: absent in log"
ok "e2e missing BT controller returns BT_AUDIO_NO_HW reason=no_controller"

# 10. E2E blocked rfkill -> BT_AUDIO_FAIL stage=rfkill
R4=$(setup_fake_remote "rfkill-blocked")
printf '1\n' > "${R4}/sys/class/rfkill/rfkill0/soft"
make_rewriting_ssh "${R4}" "${R4}/ssh.args"

ERR4=""
if ERR4=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/rfkill.log" rescue@10.0.0.2 2>&1); then
	fail "expected rfkill soft-block to fail"
fi
grep -q 'BT_AUDIO_FAIL stage=rfkill ' <<< "${ERR4}" || fail "missing BT_AUDIO_FAIL stage=rfkill: ${ERR4}"
ok "e2e blocked rfkill fails closed with BT_AUDIO_FAIL stage=rfkill"

# 11. Failing remote stage (systemctl error) + SSH failure (rc=255) -> BT_AUDIO_FAIL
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
grep -q 'BT_AUDIO_FAIL stage=bluetoothd' <<< "${ERR5}" || fail "missing BT_AUDIO_FAIL stage=bluetoothd: ${ERR5}"

cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
echo "ssh: connect to host 10.0.0.2 port 22: Connection timed out" >&2
exit 255
EOF
chmod +x "${FAKE_SSH}"
ERR_SSH=""
if ERR_SSH=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/sshfail.log" rescue@10.0.0.2 2>&1); then
	fail "expected SSH rc=255 failure to exit non-zero"
fi
grep -q 'BT_AUDIO_FAIL stage=remote_exec rc=255 ' <<< "${ERR_SSH}" || fail "missing SSH rc=255 fail: ${ERR_SSH}"
ok "failing remote stage and SSH failure exit non-zero with BT_AUDIO_FAIL"

# 12. Missing, malformed, and duplicate remote terminal result markers -> BT_AUDIO_FAIL stage=result_marker
for kind in missing malformed duplicate; do
	cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
cat >/dev/null
case "${kind}" in
missing)
	echo "META: kernel=7.3.0-p3s-rescue"
	;;
malformed)
	echo "BT_AUDIO_RESULT=MAYBE_SOMETHING"
	;;
duplicate)
	echo "BT_AUDIO_RESULT=NO_HW reason=no_controller"
	echo "BT_AUDIO_RESULT=READY reason=connected_a2dp_sink_matched matched=AA:BB:CC:DD:EE:FF=bluez_output.AA_BB_CC_DD_EE_FF.1"
	;;
esac
EOF
	chmod +x "${FAKE_SSH}"
	ERR_MK=""
	if ERR_MK=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/mk-${kind}.log" rescue@10.0.0.2 2>&1); then
		fail "expected ${kind} remote marker to exit non-zero"
	fi
	grep -q 'BT_AUDIO_FAIL stage=result_marker ' <<< "${ERR_MK}" || fail "expected stage=result_marker for ${kind}: ${ERR_MK}"
done
ok "missing, malformed, and duplicate remote result markers fail closed (BT_AUDIO_FAIL)"

echo "ALL_TESTS_PASSED (${PASS})"
