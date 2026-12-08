#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-audio-accept.sh — Userspace-only interim audio pairing, WirePlumber
# default sink configuration, and SSH-measurable playback proof for BT-A2DP
# and USB-C audio on v68+ (Issue #60).
#
# Usage:
#   p3s-rescue/scripts/p3s-audio-accept.sh [options]
#
# Options:
#   --host ADDR          Target SSH host (default: 172.16.42.2; use WLAN IP when USB-C DAC is attached)
#   --user USER          SSH user (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --local              Run locally on mb011 instead of over SSH
#   --bt-pair MAC        Scan, pair (NoInputNoOutput), trust, and connect BT A2DP device
#   --bt-test [MAC]      Configure A2DP sink profile + WP default sink and prove playback over SSH
#   --usb-test           Verify USB-C audio readiness and prove playback if USB DAC is attached
#   --require-usb        Fail if no physical USB soundcard is currently attached
#   --codec PROFILE      Preferred BlueZ PipeWire sink profile (default: auto: sbc/aptx/a2dp-sink)
#   -h, --help           Show this help

set -euo pipefail

TARGET_HOST="${P3S_SSH_HOST:-172.16.42.2}"
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
LOCAL_MODE=0
BT_PAIR_MAC=""
DO_BT_TEST=0
BT_TEST_MAC=""
DO_USB_TEST=0
REQUIRE_USB=0
PREF_PROFILE="${P3S_BT_PROFILE:-}"

usage() {
	sed -n '2,25p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--host|--ip)   require_arg $# "$1"; TARGET_HOST="$2"; shift 2 ;;
	--user)        require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)        require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)    require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--local)       LOCAL_MODE=1; shift ;;
	--bt-pair)     require_arg $# "$1"; BT_PAIR_MAC="$2"; shift 2 ;;
	--bt-test)
		DO_BT_TEST=1
		if [ $# -ge 2 ] && [[ "$2" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]; then
			BT_TEST_MAC="$2"
			shift 2
		else
			shift
		fi
		;;
	--usb-test)    DO_USB_TEST=1; shift ;;
	--require-usb) DO_USB_TEST=1; REQUIRE_USB=1; shift ;;
	--codec)       require_arg $# "$1"; PREF_PROFILE="$2"; shift 2 ;;
	-h|--help)     usage; exit 0 ;;
	*)             echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

if [ -z "${BT_PAIR_MAC}" ] && [ "${DO_BT_TEST}" -eq 0 ] && [ "${DO_USB_TEST}" -eq 0 ]; then
	DO_BT_TEST=1
	DO_USB_TEST=1
fi

REMOTE_SCRIPT=$(cat <<'REMOTE_EOF'
set -euo pipefail

BT_PAIR_MAC="__BT_PAIR_MAC__"
DO_BT_TEST="__DO_BT_TEST__"
BT_TEST_MAC="__BT_TEST_MAC__"
DO_USB_TEST="__DO_USB_TEST__"
REQUIRE_USB="__REQUIRE_USB__"
PREF_PROFILE="__PREF_PROFILE__"

UID_NUM=$(id -u)
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${UID_NUM}}"

gen_test_wav() {
	local out_wav="$1"
	python3 - "${out_wav}" <<'PY'
import math, struct, sys, wave
out = sys.argv[1]
rate = 48000
dur = 2.5
with wave.open(out, "w") as w:
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(rate)
    frames = bytearray()
    for i in range(int(rate * dur)):
        s = int(16000 * math.sin(2.0 * math.pi * 440.0 * i / rate))
        frames += struct.pack("<hh", s, s)
    w.writeframes(frames)
PY
}

bt_pair_device() {
	local mac="$1"
	echo "=== BT-A2DP Pair Procedure: ${mac} ==="
	python3 - "${mac}" <<'PY'
import os, pty, select, subprocess, sys, time

mac = sys.argv[1].upper()
master, slave = pty.openpty()
proc = subprocess.Popen(
    ["bluetoothctl", "--agent", "NoInputNoOutput"],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True
)
os.close(slave)

def read_until(target=None, secs=6.0):
    end = time.time() + secs
    buf = b""
    while time.time() < end:
        r, _, _ = select.select([master], [], [], 0.2)
        if r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            if b"(yes/no)" in chunk or b"Confirm passkey" in chunk:
                os.write(master, b"yes\n")
            if target and target.encode() in buf:
                break
    return buf.decode(errors="replace")

read_until(secs=1.5)
os.write(master, b"power on\n")
read_until(secs=1.0)
os.write(master, b"scan bredr\n")
scan_out = read_until(mac, secs=10.0)
os.write(master, b"scan off\n")
read_until(secs=1.0)
if mac not in scan_out:
    os.write(master, b"scan on\n")
    read_until(mac, secs=8.0)
    os.write(master, b"scan off\n")
    read_until(secs=1.0)

for cmd, wait in [
    (f"pair {mac}\n", 8.0),
    (f"trust {mac}\n", 2.0),
    (f"connect {mac}\n", 8.0),
]:
    os.write(master, cmd.encode())
    print(read_until(secs=wait), end="")

os.write(master, b"quit\n")
read_until(secs=1.0)
proc.terminate()
os.close(master)
PY
	bluetoothctl info "${mac}"
}

bt_test_playback() {
	local mac="$1"
	echo "=== BT-A2DP Readiness & Playback Proof ==="
	hciconfig -a hci0 | grep -E "BD Address|UP RUNNING|HCI Version"
	systemctl is-active bluetooth
	systemctl --user is-active pipewire pipewire-pulse wireplumber

	if [ -z "${mac}" ]; then
		mac=$(bluetoothctl devices Connected | awk '/^Device / {print $2; exit}')
	fi
	if [ -z "${mac}" ]; then
		mac=$(bluetoothctl devices Paired | awk '/^Device / {print $2; exit}')
	fi
	if [ -z "${mac}" ]; then
		echo "BT_A2DP_STATUS=NO_PAIRED_DEVICE"
		return 1
	fi
	mac=$(echo "${mac}" | tr '[:lower:]' '[:upper:]')
	echo "Target BT device: ${mac}"

	if ! bluetoothctl info "${mac}" | grep -q "Connected: yes"; then
		bluetoothctl connect "${mac}"
		sleep 2
	fi
	bluetoothctl info "${mac}" | grep -E "Name:|Paired:|Bonded:|Trusted:|Connected:"

	local mac_us="${mac//:/_}"
	local card_name="bluez_card.${mac_us}"
	local sink_prefix="bluez_output.${mac_us}."

	# Ensure A2DP sink profile is active on the BlueZ card
	local prof_info
	prof_info=$(pw-dump | python3 -c '
import json, sys
card_name, pref = sys.argv[1], sys.argv[2]
dump = json.load(sys.stdin)
for obj in dump:
    props = obj.get("info", {}).get("props", {})
    if obj.get("type") == "PipeWire:Interface:Device" and props.get("device.name") == card_name:
        cur = props.get("bluez5.profile", "")
        profs = obj.get("info", {}).get("params", {}).get("EnumProfile", [])
        avail = [p for p in profs if p.get("available") == "yes" and p.get("name", "").startswith("a2dp-sink")]
        order = [pref] if pref else ["a2dp-sink-sbc", "a2dp-sink-sbc_xq", "a2dp-sink-aptx", "a2dp-sink"]
        chosen = None
        for want in order:
            for p in avail:
                if p.get("name") == want:
                    chosen = p
                    break
            if chosen:
                break
        if not chosen and avail:
            chosen = avail[0]
        print(obj["id"], cur, chosen["index"] if chosen else "", chosen["name"] if chosen else "")
        break
' "${card_name}" "${PREF_PROFILE}")
	if [ -z "${prof_info}" ]; then
		echo "ERROR: PipeWire device ${card_name} not found" >&2
		return 1
	fi
	read -r card_id cur_prof target_idx target_prof <<<"${prof_info}"
	echo "BlueZ card id=${card_id} current_profile=${cur_prof} target_profile=${target_prof}(${target_idx})"
	if [[ "${cur_prof}" != a2dp-sink* ]]; then
		[ -n "${target_idx}" ] || { echo "ERROR: no available a2dp-sink profile" >&2; return 1; }
		wpctl set-profile "${card_id}" "${target_idx}"
		sleep 1.5
	fi

	# Select bluez_output.* as WirePlumber default sink
	local sink_info
	sink_info=$(pw-dump | python3 -c '
import json, sys
prefix = sys.argv[1]
dump = json.load(sys.stdin)
for obj in dump:
    props = obj.get("info", {}).get("props", {})
    if obj.get("type") == "PipeWire:Interface:Node" and props.get("media.class") == "Audio/Sink":
        name = props.get("node.name", "")
        if name.startswith(prefix):
            print(obj["id"], name, props.get("api.bluez5.codec", "unknown"))
            break
' "${sink_prefix}")
	if [ -z "${sink_info}" ]; then
		echo "ERROR: PipeWire sink ${sink_prefix}* not found" >&2
		return 1
	fi
	read -r sink_id sink_name sink_codec <<<"${sink_info}"
	wpctl set-default "${sink_id}"
	sleep 0.5
	echo "WirePlumber default sink set: id=${sink_id} name=${sink_name} codec=${sink_codec}"
	wpctl status | grep -A 15 "^Audio"
	wpctl status | grep -A 5 "^Settings"

	local tp_path
	tp_path=$(busctl tree org.bluez 2>/dev/null | sed -n "s#.*\\(/org/bluez/hci0/dev_${mac_us}/sep[0-9]*/fd[0-9]*\\).*#\\1#p" | head -n 1 || true)

	local wav="/tmp/p3s-audio-test.wav"
	gen_test_wav "${wav}"

	local tx_before err_before
	tx_before=$(hciconfig hci0 | sed -n 's/.*TX bytes:\([0-9]*\).*/\1/p' | head -n 1)
	err_before=$(hciconfig hci0 | grep "TX bytes:" | sed -n 's/.*errors:\([0-9]*\).*/\1/p' | head -n 1)
	err_before="${err_before:-0}"

	pw-play "${wav}" &
	local play_pid=$!
	sleep 0.9

	echo "--- Live BT Playback Snapshot ---"
	if [ -n "${tp_path}" ]; then
		echo "MediaTransport1 (${tp_path}): $(busctl get-property org.bluez "${tp_path}" org.bluez.MediaTransport1 State Codec Delay Volume 2>/dev/null | tr '\n' ' ')"
	fi
	pw-top -b -n 2 | tail -n 10
	wpctl status | grep -A 6 "Streams:" || true

	wait "${play_pid}"
	local play_rc=$?
	rm -f "${wav}"

	local tx_after err_after tx_delta
	tx_after=$(hciconfig hci0 | sed -n 's/.*TX bytes:\([0-9]*\).*/\1/p' | head -n 1)
	err_after=$(hciconfig hci0 | grep "TX bytes:" | sed -n 's/.*errors:\([0-9]*\).*/\1/p' | head -n 1)
	err_after="${err_after:-0}"
	tx_delta=$((tx_after - tx_before))
	echo "BT playback rc=${play_rc} tx_bytes_delta=${tx_delta} hci_tx_errors=${err_after}"
	if [ "${play_rc}" -ne 0 ] || [ "${tx_delta}" -le 0 ] || [ "${err_after}" -gt "${err_before}" ]; then
		echo "BT_A2DP_STATUS=FAIL"
		return 1
	fi
	echo "BT_A2DP_STATUS=PASS"
}

usb_test_playback() {
	echo "=== USB-C Audio Readiness & Playback Proof ==="
	zgrep -E "CONFIG_SND_USB_AUDIO=" /proc/config.gz || true
	dmesg | grep "snd-usb-audio" || true
	ls -l /usr/lib/aarch64-linux-gnu/spa-0.2/alsa/libspa-alsa.so
	echo "Type-C data_role: $(cat /sys/class/typec/port0/data_role 2>/dev/null || echo n/a)"
	echo "USB role:         $(cat /sys/class/usb_role/10e00000.usb-role-switch/role 2>/dev/null || echo n/a)"
	cat /proc/asound/cards

	local usb_card
	usb_card=$(awk '/\[.*\]/{print $1; exit}' /proc/asound/cards || true)
	if [ -z "${usb_card}" ]; then
		echo "USB_AUDIO_STATUS=PENDING_HARDWARE (no USB DAC attached)"
		if [ "${REQUIRE_USB}" -eq 1 ]; then
			return 1
		fi
		return 0
	fi

	local sink_info
	sink_info=$(pw-dump | python3 -c '
import json, sys
dump = json.load(sys.stdin)
for obj in dump:
    props = obj.get("info", {}).get("props", {})
    if obj.get("type") == "PipeWire:Interface:Node" and props.get("media.class") == "Audio/Sink":
        name = props.get("node.name", "")
        if name.startswith("alsa_output.usb-"):
            print(obj["id"], name)
            break
')
	if [ -z "${sink_info}" ]; then
		echo "ERROR: USB ALSA card ${usb_card} present but no PipeWire alsa_output.usb-* sink found" >&2
		return 1
	fi
	read -r sink_id sink_name <<<"${sink_info}"
	wpctl set-default "${sink_id}"
	sleep 0.5
	echo "WirePlumber default sink set: id=${sink_id} name=${sink_name}"
	wpctl status | grep -A 15 "^Audio"
	wpctl status | grep -A 5 "^Settings"

	local wav="/tmp/p3s-usb-test.wav"
	gen_test_wav "${wav}"
	pw-play "${wav}" &
	local play_pid=$!
	sleep 0.9

	echo "--- Live USB-C Playback Snapshot ---"
	pw-top -b -n 2 | tail -n 10
	wpctl status | grep -A 6 "Streams:" || true
	head -n 30 /proc/asound/card"${usb_card}"/pcm*p/sub0/hw_params /proc/asound/card"${usb_card}"/pcm*p/sub0/status 2>/dev/null || true

	wait "${play_pid}"
	local play_rc=$?
	rm -f "${wav}"
	if [ "${play_rc}" -ne 0 ]; then
		echo "USB_AUDIO_STATUS=FAIL"
		return 1
	fi
	echo "USB_AUDIO_STATUS=PASS"
}

if [ -n "${BT_PAIR_MAC}" ]; then
	bt_pair_device "${BT_PAIR_MAC}"
fi
if [ "${DO_BT_TEST}" -eq 1 ]; then
	bt_test_playback "${BT_TEST_MAC}"
fi
if [ "${DO_USB_TEST}" -eq 1 ]; then
	usb_test_playback
fi
REMOTE_EOF
)

REMOTE_SCRIPT="${REMOTE_SCRIPT//__BT_PAIR_MAC__/${BT_PAIR_MAC}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__DO_BT_TEST__/${DO_BT_TEST}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__BT_TEST_MAC__/${BT_TEST_MAC}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__DO_USB_TEST__/${DO_USB_TEST}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__REQUIRE_USB__/${REQUIRE_USB}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__PREF_PROFILE__/${PREF_PROFILE}}"

if [ "${LOCAL_MODE}" -eq 1 ]; then
	bash -s <<<"${REMOTE_SCRIPT}"
	exit $?
fi

SSH_OPTS=(
	-o BatchMode=yes
	-o ConnectTimeout=8
	-o StrictHostKeyChecking=accept-new
	-p "${SSH_PORT}"
)
if [ -n "${SSH_IDENTITY}" ]; then
	SSH_OPTS+=(-i "${SSH_IDENTITY}")
fi

ssh "${SSH_OPTS[@]}" "${SSH_USER}@${TARGET_HOST}" "bash -s" <<<"${REMOTE_SCRIPT}"
