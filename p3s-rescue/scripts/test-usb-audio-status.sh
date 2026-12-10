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

setup_fake_remote() {
	local name="$1"
	local root="${TMPDIR_ROOT}/${name}"
	local bin="${root}/bin"
	mkdir -p "${bin}" \
		"${root}/sys/bus/usb/drivers/snd-usb-audio" \
		"${root}/sys/bus/i2c/devices/1-0066" \
		"${root}/sys/bus/i2c/drivers/max77705-typec" \
		"${root}/sys/class/typec/port0" \
		"${root}/sys/class/usb_role/10e00000.usb-role-switch" \
		"${root}/proc/asound" \
		"${root}/run/user/1000"

	ln -sfn "${root}/sys/bus/i2c/drivers/max77705-typec" "${root}/sys/bus/i2c/devices/1-0066/driver"
	printf '[host]\n' > "${root}/sys/class/typec/port0/data_role"
	printf '[source]\n' > "${root}/sys/class/typec/port0/power_role"
	printf 'host\n' > "${root}/sys/class/usb_role/10e00000.usb-role-switch/role"
	printf 'CONFIG_SND_USB_AUDIO=y\n' | gzip -c > "${root}/proc/config.gz"
	printf ' 0 [DAC            ]: USB-Audio - USB-C Audio DAC\n                      USB-C Audio DAC at usb-xhci\n' > "${root}/proc/asound/cards"

	# Create a unix domain socket path for PipeWire detection via python3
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
SCRIPT=\${SCRIPT//\/proc\/asound/${root}\/proc\/asound}
SCRIPT=\${SCRIPT//\/proc\/config.gz/${root}\/proc\/config.gz}
SCRIPT=\${SCRIPT//\/run\/user\/1000/${root}\/run\/user\/1000}
PATH="${minimal_path}" bash -s <<< "\${SCRIPT}"
EOF
	chmod +x "${FAKE_SSH}"
}

# 3. Positive case: USB DAC present -> USB_AUDIO_READY, preserves known_hosts
R1=$(setup_fake_remote "ready")
make_rewriting_ssh "${R1}" "${R1}/ssh.args"
KH_FILE="${TMPDIR_ROOT}/known_hosts"
printf '10.0.0.2 ssh-ed25519 AAAATESTKEY\n' > "${KH_FILE}"

OUT1=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --known-hosts "${KH_FILE}" --log "${TMPDIR_ROOT}/ready.log" rescue@10.0.0.2)
grep -q '^USB_AUDIO_READY ' <<< "${OUT1}" || fail "expected USB_AUDIO_READY: ${OUT1}"
grep -q 'SND_USB_AUDIO: driver=yes config=y' "${TMPDIR_ROOT}/ready.log" || fail "missing driver/config in log"
grep -q 'TYPEC: drv=max77705-typec data_role=\[host\] power_role=\[source\] usb_role=host' "${TMPDIR_ROOT}/ready.log" || fail "missing Type-C role in log"
grep -q 'alsa_output.usb-Example_DAC-00.analog-stereo' "${TMPDIR_ROOT}/ready.log" || fail "missing default PipeWire sink in log"
grep -q 'StrictHostKeyChecking=accept-new' "${R1}/ssh.args" || fail "missing accept-new option"
grep -q 'AAAATESTKEY' "${KH_FILE}" || fail "known_hosts modified"
ok "positive USB DAC run returns USB_AUDIO_READY and preserves known_hosts"

# 4. No USB device attached -> USB_AUDIO_NO_HW (exit 0)
R2=$(setup_fake_remote "no-hw")
printf '[device]\n' > "${R2}/sys/class/typec/port0/data_role"
printf '[sink]\n' > "${R2}/sys/class/typec/port0/power_role"
printf 'device\n' > "${R2}/sys/class/usb_role/10e00000.usb-role-switch/role"
printf '%s\n' '--- no soundcards ---' > "${R2}/proc/asound/cards"
rm -f "${R2}/bin/lsusb"
: > "${R2}/bin/lsusb" && rm -f "${R2}/bin/lsusb"
make_rewriting_ssh "${R2}" "${R2}/ssh.args"

OUT2=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nohw.log" rescue@10.0.0.2)
grep -q '^USB_AUDIO_NO_HW ' <<< "${OUT2}" || fail "expected USB_AUDIO_NO_HW: ${OUT2}"
grep -q 'data_role=\[device\] power_role=\[sink\] usb_role=device' "${TMPDIR_ROOT}/nohw.log" || fail "missing device/sink role in log"
ok "no attached USB audio device exits 0 with USB_AUDIO_NO_HW"

# 5. No PipeWire/WirePlumber socket (tolerate absence without starting services)
R3=$(setup_fake_remote "no-pw")
rm -f "${R3}/run/user/1000/pipewire-0" "${R3}/bin/wpctl"
make_rewriting_ssh "${R3}" "${R3}/ssh.args"

OUT3=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nopw.log" rescue@10.0.0.2)
grep -q '^USB_AUDIO_READY ' <<< "${OUT3}" || fail "missing PipeWire should not fail READY: ${OUT3}"
grep -q 'PW_DEFAULT_SINK: absent' "${TMPDIR_ROOT}/nopw.log" || fail "expected PW_DEFAULT_SINK: absent in log"
ok "missing PipeWire/WirePlumber tolerated cleanly without starting services"

# 6. Failing stage (dmesg failure) surfaces stderr and USB_AUDIO_FAIL stage=snd_usb_audio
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
grep -q 'Operation not permitted' "${TMPDIR_ROOT}/dmesgfail.log" || fail "missing stderr in log"
grep -q 'USB_AUDIO_FAIL stage=snd_usb_audio' <<< "${ERR4}" || fail "missing USB_AUDIO_FAIL stage on stderr"
ok "failing remote stage surfaces stderr and USB_AUDIO_FAIL stage name"

# 7. Missing snd-usb-audio driver & config exits 1 cleanly (USB_AUDIO_FAIL stage=verify)
R5=$(setup_fake_remote "no-drv")
rm -rf "${R5}/sys/bus/usb/drivers/snd-usb-audio"
printf '# CONFIG_SND_USB_AUDIO is not set\n' | gzip -c > "${R5}/proc/config.gz"
make_rewriting_ssh "${R5}" "${R5}/ssh.args"

ERR5=""
if ERR5=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nodrv.log" rescue@10.0.0.2 2>&1); then
	fail "expected missing snd-usb-audio to fail"
fi
grep -q 'USB_AUDIO_ERR stage=verify' "${TMPDIR_ROOT}/nodrv.log" || fail "missing verify error in log"
grep -q 'USB_AUDIO_FAIL stage=verify' <<< "${ERR5}" || fail "missing USB_AUDIO_FAIL stage=verify"
ok "missing snd-usb-audio driver/config fails closed with USB_AUDIO_FAIL stage=verify"

echo "ALL_TESTS_PASSED (${PASS})"
