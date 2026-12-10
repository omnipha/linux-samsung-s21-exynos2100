#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-usb-audio-status.sh (#60).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-usb-audio-status.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-usb-audio-status.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & invalid CLI usage guards
[ -x "${TARGET}" ] || fail "p3s-usb-audio-status.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" --unknown-flag >/dev/null 2>&1; then
	fail "expected unknown flag to exit 2"
fi
if "${TARGET}" --port abc >/dev/null 2>&1; then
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

# 3. Direct unit tests of shared p3s_usb_classify_facts
P3S_USB_SOURCE_ONLY=1 source "${TARGET}"

OUT=$(p3s_usb_classify_facts "yes" "y" "card0" "" "1-1:1.0" "alsa_output.usb")
grep -q '^USB_AUDIO_RESULT=READY reason=usb_alsa_card_matched evidence=proc_asound_cards+sysfs_snd_usb_audio_driver usb_cards=card0 ' <<< "${OUT}" || fail "unit usb READY wrong: ${OUT}"

OUT=$(p3s_usb_classify_facts "yes" "y" "" "card0:snd_dummy" "" "none")
grep -q '^USB_AUDIO_RESULT=NO_HW reason=non_usb_card_only ' <<< "${OUT}" || fail "unit non-usb card wrong: ${OUT}"

OUT=$(p3s_usb_classify_facts "yes" "y" "" "" "1-1:1.0" "none")
grep -q '^USB_AUDIO_RESULT=FAIL stage=alsa_cards reason=usb_audio_device_without_card ' <<< "${OUT}" || fail "unit usb-dev-no-card wrong: ${OUT}"

OUT=$(p3s_usb_classify_facts "yes" "y" "" "" "" "auto_null")
grep -q '^USB_AUDIO_RESULT=NO_HW reason=no_usb_audio_device ' <<< "${OUT}" || fail "unit no-hw wrong: ${OUT}"

OUT=$(p3s_usb_classify_facts "no" "unset" "" "" "" "none")
grep -q '^USB_AUDIO_RESULT=FAIL stage=snd_usb_audio reason=snd_usb_audio_unsupported ' <<< "${OUT}" || fail "unit unsupported wrong: ${OUT}"
ok "direct unit tests on shared p3s_usb_classify_facts cover all state rules"

setup_fake_remote() {
	local name="$1"
	local root="${TMPDIR_ROOT}/${name}"
	local bin="${root}/bin"
	mkdir -p "${bin}" \
		"${root}/sys/bus/usb/drivers/snd-usb-audio" \
		"${root}/sys/bus/usb/devices/1-1:1.0" \
		"${root}/sys/bus/i2c/devices/1-0066" \
		"${root}/sys/bus/i2c/drivers/max77705-typec" \
		"${root}/sys/class/typec/port0" \
		"${root}/sys/class/usb_role/10e00000.usb-role-switch" \
		"${root}/sys/class/sound/card0/device" \
		"${root}/proc/asound" \
		"${root}/run/user/1000"

	ln -sfn "${root}/sys/bus/i2c/drivers/max77705-typec" "${root}/sys/bus/i2c/devices/1-0066/driver"
	ln -sfn "${root}/sys/bus/usb/drivers/snd-usb-audio" "${root}/sys/class/sound/card0/device/driver"
	printf '01\n' > "${root}/sys/bus/usb/devices/1-1:1.0/bInterfaceClass"
	printf '[host]\n' > "${root}/sys/class/typec/port0/data_role"
	printf '[source]\n' > "${root}/sys/class/typec/port0/power_role"
	printf 'host\n' > "${root}/sys/class/usb_role/10e00000.usb-role-switch/role"
	printf 'CONFIG_SND_USB_AUDIO=y\n' | gzip -c > "${root}/proc/config.gz"
	printf ' 0 [DAC            ]: USB-Audio - USB-C Audio DAC\n                      USB-C Audio DAC at usb-xhci\n' > "${root}/proc/asound/cards"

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
	cat > "${bin}/readlink" <<EOF
#!/bin/bash
arg="\${@: -1}"
if [[ "\${arg}" == /sys/* ]]; then
	/bin/readlink -f "${root}\${arg}"
else
	/bin/readlink "\$@"
fi
EOF
	cat > "${bin}/cat" <<EOF
#!/bin/bash
case "\${1:-}" in
/proc/asound/*|/sys/*) /bin/cat "${root}\$1" ;;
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
	cat > "${bin}/lsusb" <<'EOF'
#!/bin/bash
echo "Bus 001 Device 002: ID 1234:5678 Example USB-C Audio DAC"
EOF
	cat > "${bin}/wpctl" <<'EOF'
#!/bin/bash
case "${1:-}" in
inspect)
	echo '  * node.name = "alsa_output.usb-Example_DAC-00.analog-stereo"'
	echo '    node.description = "USB-C Audio DAC Analog Stereo"'
	;;
status)
	echo "Audio"
	echo " ├─ Sinks:"
	echo " *   42. USB-C Audio DAC Analog Stereo [vol: 0.70]"
	echo " └─ Sources:"
	;;
*) exit 1 ;;
esac
EOF
	cat > "${bin}/sudo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-n" ]; then shift; fi
case "${1:-}" in
dmesg)
	echo "[    0.280293] usbcore: registered new interface driver snd-usb-audio"
	echo "[    1.100000] max77705-typec 1-0066: attached sink"
	;;
*) exit 1 ;;
esac
EOF
	chmod +x "${bin}/uname" "${bin}/id" "${bin}/readlink" "${bin}/cat" "${bin}/zcat" \
		"${bin}/lsusb" "${bin}/wpctl" "${bin}/sudo"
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
SCRIPT=\${SCRIPT//\/sys\/bus\/usb/${root}\/sys\/bus\/usb}
SCRIPT=\${SCRIPT//\/sys\/bus\/i2c/${root}\/sys\/bus\/i2c}
SCRIPT=\${SCRIPT//\/sys\/class\/typec/${root}\/sys\/class\/typec}
SCRIPT=\${SCRIPT//\/sys\/class\/usb_role/${root}\/sys\/class\/usb_role}
SCRIPT=\${SCRIPT//\/sys\/class\/sound/${root}\/sys\/class\/sound}
SCRIPT=\${SCRIPT//\/proc\/asound/${root}\/proc\/asound}
SCRIPT=\${SCRIPT//\/proc\/config.gz/${root}\/proc\/config.gz}
SCRIPT=\${SCRIPT//\/run\/user\/1000/${root}\/run\/user\/1000}
PATH="${minimal_path}" bash -s <<< "\${SCRIPT}"
EOF
	chmod +x "${FAKE_SSH}"
}

# 4. Positive case: USB DAC backed by snd-usb-audio -> USB_AUDIO_READY, preserves known_hosts
R1=$(setup_fake_remote "ready")
make_rewriting_ssh "${R1}" "${R1}/ssh.args"
KH_FILE="${TMPDIR_ROOT}/known_hosts"
printf '10.0.0.2 ssh-ed25519 AAAATESTKEY\n' > "${KH_FILE}"

OUT1=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --known-hosts "${KH_FILE}" --log "${TMPDIR_ROOT}/ready.log" rescue@10.0.0.2)
grep -q '^USB_AUDIO_READY reason=usb_alsa_card_matched ' <<< "${OUT1}" || fail "expected USB_AUDIO_READY: ${OUT1}"
grep -q 'ASOUND_USB_EVIDENCE: usb_cards=card0 ' "${TMPDIR_ROOT}/ready.log" || fail "missing usb_cards evidence in log"
grep -q 'StrictHostKeyChecking=accept-new' "${R1}/ssh.args" || fail "missing accept-new option"
grep -q 'AAAATESTKEY' "${KH_FILE}" || fail "known_hosts modified"
ok "positive USB DAC backed by snd-usb-audio returns USB_AUDIO_READY"

# 5. Non-USB ALSA card in /proc/asound/cards -> NOT READY (USB_AUDIO_NO_HW reason=non_usb_card_only)
R_NONUSB=$(setup_fake_remote "non-usb-card")
rm -rf "${R_NONUSB}/sys/bus/usb/devices/1-1:1.0"
mkdir -p "${R_NONUSB}/sys/bus/platform/drivers/snd_dummy"
ln -sfn "${R_NONUSB}/sys/bus/platform/drivers/snd_dummy" "${R_NONUSB}/sys/class/sound/card0/device/driver"
printf ' 0 [Dummy          ]: Dummy - Dummy\n                      Dummy 1\n' > "${R_NONUSB}/proc/asound/cards"
make_rewriting_ssh "${R_NONUSB}" "${R_NONUSB}/ssh.args"

OUT_NONUSB=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nonusb.log" rescue@10.0.0.2)
grep -q '^USB_AUDIO_NO_HW reason=non_usb_card_only ' <<< "${OUT_NONUSB}" || fail "non-USB card must not imply READY: ${OUT_NONUSB}"
ok "non-USB ALSA card reports USB_AUDIO_NO_HW (not READY)"

# 6. No USB device attached -> USB_AUDIO_NO_HW (exit 0)
R2=$(setup_fake_remote "no-hw")
rm -rf "${R2}/sys/bus/usb/devices/1-1:1.0" "${R2}/sys/class/sound/card0"
printf '[device]\n' > "${R2}/sys/class/typec/port0/data_role"
printf '[sink]\n' > "${R2}/sys/class/typec/port0/power_role"
printf 'device\n' > "${R2}/sys/class/usb_role/10e00000.usb-role-switch/role"
printf '%s\n' '--- no soundcards ---' > "${R2}/proc/asound/cards"
rm -f "${R2}/bin/lsusb"
make_rewriting_ssh "${R2}" "${R2}/ssh.args"

OUT2=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nohw.log" rescue@10.0.0.2)
grep -q '^USB_AUDIO_NO_HW reason=no_usb_audio_device ' <<< "${OUT2}" || fail "expected USB_AUDIO_NO_HW: ${OUT2}"
ok "no attached USB audio device exits 0 with USB_AUDIO_NO_HW"

# 7. USB Audio Class (01) device attached on bus but no ALSA card -> USB_AUDIO_FAIL stage=alsa_cards
R_NOCARD=$(setup_fake_remote "usb-dev-no-card")
rm -rf "${R_NOCARD}/sys/class/sound/card0"
printf '%s\n' '--- no soundcards ---' > "${R_NOCARD}/proc/asound/cards"
make_rewriting_ssh "${R_NOCARD}" "${R_NOCARD}/ssh.args"

ERR_NOCARD=""
if ERR_NOCARD=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/usbdevnocard.log" rescue@10.0.0.2 2>&1); then
	fail "expected USB audio device without usable card to fail non-zero"
fi
grep -q 'USB_AUDIO_FAIL stage=alsa_cards reason=usb_audio_device_without_card ' <<< "${ERR_NOCARD}" || fail "missing usb_audio_device_without_card fail: ${ERR_NOCARD}"
ok "attached USB audio device without ALSA card fails with USB_AUDIO_FAIL stage=alsa_cards"

# 8. No PipeWire/WirePlumber socket (tolerate absence when snd-usb-audio card present -> READY)
R3=$(setup_fake_remote "no-pw")
rm -f "${R3}/run/user/1000/pipewire-0" "${R3}/bin/wpctl"
make_rewriting_ssh "${R3}" "${R3}/ssh.args"

OUT3=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nopw.log" rescue@10.0.0.2)
grep -q '^USB_AUDIO_READY ' <<< "${OUT3}" || fail "missing PipeWire should still pass USB ALSA card READY: ${OUT3}"
grep -q 'PW_DEFAULT_SINK: absent' "${TMPDIR_ROOT}/nopw.log" || fail "expected PW_DEFAULT_SINK: absent in log"
ok "missing PipeWire/WirePlumber tolerated cleanly without starting services"

# 9. Failing stage (dmesg failure) & missing snd-usb-audio driver/config & SSH failure -> USB_AUDIO_FAIL
R4=$(setup_fake_remote "dmesg-fail")
cat > "${R4}/bin/sudo" <<'EOF'
#!/bin/bash
echo "dmesg: Operation not permitted" >&2
exit 1
EOF
chmod +x "${R4}/bin/sudo"
make_rewriting_ssh "${R4}" "${R4}/ssh.args"

ERR4=""
if ERR4=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/dmesgfail.log" rescue@10.0.0.2 2>&1); then
	fail "expected failing dmesg stage to exit 1"
fi
grep -q 'USB_AUDIO_ERR stage=snd_usb_audio' "${TMPDIR_ROOT}/dmesgfail.log" || fail "missing stage error in log"
grep -q 'USB_AUDIO_FAIL stage=snd_usb_audio' <<< "${ERR4}" || fail "missing USB_AUDIO_FAIL stage on stderr"

R5=$(setup_fake_remote "no-drv")
rm -rf "${R5}/sys/bus/usb/drivers/snd-usb-audio"
printf '# CONFIG_SND_USB_AUDIO is not set\n' | gzip -c > "${R5}/proc/config.gz"
make_rewriting_ssh "${R5}" "${R5}/ssh.args"

ERR5=""
if ERR5=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nodrv.log" rescue@10.0.0.2 2>&1); then
	fail "expected missing snd-usb-audio to fail"
fi
grep -q 'USB_AUDIO_FAIL stage=snd_usb_audio reason=snd_usb_audio_unsupported ' <<< "${ERR5}" || fail "missing unsupported fail: ${ERR5}"

cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
echo "ssh: connect to host 10.0.0.2 port 22: Connection timed out" >&2
exit 255
EOF
chmod +x "${FAKE_SSH}"
ERR_SSH=""
if ERR_SSH=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/sshfail.log" rescue@10.0.0.2 2>&1); then
	fail "expected SSH rc=255 failure to exit 1"
fi
grep -q 'USB_AUDIO_FAIL stage=remote_exec rc=255 ' <<< "${ERR_SSH}" || fail "missing SSH rc=255 fail: ${ERR_SSH}"
ok "failing remote stage, missing snd-usb-audio, and SSH failure all exit 1 cleanly"

# 10. Missing, malformed, and duplicate remote terminal markers -> USB_AUDIO_FAIL stage=result_marker
for kind in missing malformed duplicate; do
	cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
cat >/dev/null
case "${kind}" in
missing)
	echo "META: kernel=7.3.0-p3s-rescue"
	;;
malformed)
	echo "USB_AUDIO_RESULT=BOGUS_STATE"
	;;
duplicate)
	echo "USB_AUDIO_RESULT=NO_HW reason=no_usb_audio_device"
	echo "USB_AUDIO_RESULT=READY reason=usb_alsa_card_matched evidence=proc_asound_cards+sysfs_snd_usb_audio_driver usb_cards=card0"
	;;
esac
EOF
	chmod +x "${FAKE_SSH}"
	ERR_MK=""
	if ERR_MK=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/mk-${kind}.log" rescue@10.0.0.2 2>&1); then
		fail "expected ${kind} remote marker to fail non-zero"
	fi
	grep -q 'USB_AUDIO_FAIL stage=result_marker ' <<< "${ERR_MK}" || fail "expected stage=result_marker for ${kind}: ${ERR_MK}"
done
ok "missing, malformed, and duplicate remote result markers fail closed (USB_AUDIO_FAIL)"

echo "ALL_TESTS_PASSED (${PASS})"
