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
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --local              Run locally on mb011 instead of over SSH
#   --log FILE           Write captured output to FILE
#   --bt-pair MAC        Scan, pair (NoInputNoOutput), trust, and connect BT A2DP device
#   --bt-test [MAC]      Configure A2DP sink profile + WP default sink and prove playback over SSH
#   --usb-test           Verify USB-C audio readiness and prove playback if USB DAC is attached
#   --require-usb        Fail if no physical USB soundcard is currently attached
#   --codec PROFILE      Preferred BlueZ PipeWire sink profile (default: auto: sbc/aptx/a2dp-sink)
#   -h, --help           Show this help
#
# Exit codes:
#   0  = PASS (all requested playback/pair checks succeeded with verified proof)
#   1  = FAIL (playback verification failed, --require-usb missing USB DAC or
#        non-USB card only, SSH/transport error, or remote execution failure)
#   2  = invalid CLI usage
#   3  = MARKER_ERROR (missing, truncated, malformed, or duplicate
#        BT_A2DP_STATUS= / USB_AUDIO_STATUS= result marker)
#   10 = PENDING_HARDWARE (stacks healthy, no connected A2DP sink or no
#        attached USB DAC when --require-usb is not set)

set -euo pipefail

# Pure marker validator shared between SSH / --local evaluation and host unit
# tests (`P3S_AUDIO_ACCEPT_SOURCE_ONLY=1`).
p3s_audio_accept_eval_markers() {
	local do_bt="${1:-0}"
	local do_usb="${2:-0}"
	local out_text="${3:-}"
	local remote_rc="${4:-0}"

	if [ "${remote_rc}" -ne 0 ]; then
		local err_stage
		err_stage=$(sed -n 's/^AUDIO_ACCEPT_ERR stage=\([^ ]*\).*/\1/p' <<< "${out_text}" | tail -n 1 || true)
		echo "AUDIO_ACCEPT_FAIL stage=${err_stage:-remote_exec} rc=${remote_rc}" >&2
		return 1
	fi

	local bt_kind="" usb_kind=""
	if [ "${do_bt}" -eq 1 ]; then
		local bt_count bt_line
		bt_count=$(grep -c '^BT_A2DP_STATUS=' <<< "${out_text}" || true)
		if [ "${bt_count}" -eq 0 ]; then
			echo "AUDIO_ACCEPT_FAIL stage=result_marker path=bt reason=missing_marker" >&2
			return 3
		fi
		if [ "${bt_count}" -gt 1 ]; then
			echo "AUDIO_ACCEPT_FAIL stage=result_marker path=bt reason=duplicate_marker count=${bt_count}" >&2
			return 3
		fi
		bt_line=$(grep '^BT_A2DP_STATUS=' <<< "${out_text}")
		if ! [[ "${bt_line}" =~ ^BT_A2DP_STATUS=(PASS|PENDING_HARDWARE|FAIL)([[:space:]].*)?$ ]]; then
			echo "AUDIO_ACCEPT_FAIL stage=result_marker path=bt reason=malformed_marker line=${bt_line}" >&2
			return 3
		fi
		bt_kind="${BASH_REMATCH[1]}"
	fi

	if [ "${do_usb}" -eq 1 ]; then
		local usb_count usb_line
		usb_count=$(grep -c '^USB_AUDIO_STATUS=' <<< "${out_text}" || true)
		if [ "${usb_count}" -eq 0 ]; then
			echo "AUDIO_ACCEPT_FAIL stage=result_marker path=usb reason=missing_marker" >&2
			return 3
		fi
		if [ "${usb_count}" -gt 1 ]; then
			echo "AUDIO_ACCEPT_FAIL stage=result_marker path=usb reason=duplicate_marker count=${usb_count}" >&2
			return 3
		fi
		usb_line=$(grep '^USB_AUDIO_STATUS=' <<< "${out_text}")
		if ! [[ "${usb_line}" =~ ^USB_AUDIO_STATUS=(PASS|PENDING_HARDWARE|FAIL)([[:space:]].*)?$ ]]; then
			echo "AUDIO_ACCEPT_FAIL stage=result_marker path=usb reason=malformed_marker line=${usb_line}" >&2
			return 3
		fi
		usb_kind="${BASH_REMATCH[1]}"
	fi

	if [ "${bt_kind}" = "FAIL" ] || [ "${usb_kind}" = "FAIL" ]; then
		return 1
	fi
	if [ "${bt_kind}" = "PENDING_HARDWARE" ] || [ "${usb_kind}" = "PENDING_HARDWARE" ]; then
		return 10
	fi
	return 0
}

if [ "${P3S_AUDIO_ACCEPT_SOURCE_ONLY:-0}" = "1" ]; then
	return 0 2>/dev/null || exit 0
fi

TARGET_HOST="${P3S_SSH_HOST:-172.16.42.2}"
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
LOCAL_MODE=0
LOG_FILE=""
BT_PAIR_MAC=""
DO_BT_TEST=0
BT_TEST_MAC=""
DO_USB_TEST=0
REQUIRE_USB=0
PREF_PROFILE="${P3S_BT_PROFILE:-}"

usage() {
	sed -n '2,35p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "missing value for $2" >&2
		exit 2
	fi
}

valid_mac() {
	[[ "$1" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]
}

while [ $# -gt 0 ]; do
	case "$1" in
	--host|--ip)   require_arg $# "$1"; TARGET_HOST="$2"; shift 2 ;;
	--user)        require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)        require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)    require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts) require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--local)       LOCAL_MODE=1; shift ;;
	--log)         require_arg $# "$1"; LOG_FILE="$2"; shift 2 ;;
	--bt-pair)     require_arg $# "$1"; BT_PAIR_MAC="$2"; shift 2 ;;
	--bt-test)
		DO_BT_TEST=1
		if [ $# -ge 2 ] && valid_mac "$2"; then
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

case "${SSH_PORT}" in
''|*[!0-9]*)
	echo "ERROR: invalid --port: ${SSH_PORT}" >&2
	exit 2
	;;
esac

if [ -n "${BT_PAIR_MAC}" ] && ! valid_mac "${BT_PAIR_MAC}"; then
	echo "ERROR: invalid --bt-pair MAC: ${BT_PAIR_MAC}" >&2
	exit 2
fi
if [ -n "${BT_TEST_MAC}" ] && ! valid_mac "${BT_TEST_MAC}"; then
	echo "ERROR: invalid --bt-test MAC: ${BT_TEST_MAC}" >&2
	exit 2
fi

if [ -z "${BT_PAIR_MAC}" ] && [ "${DO_BT_TEST}" -eq 0 ] && [ "${DO_USB_TEST}" -eq 0 ]; then
	DO_BT_TEST=1
	DO_USB_TEST=1
fi

REMOTE_SCRIPT=$(
	printf 'set -euo pipefail\n'
	printf 'BT_PAIR_MAC=%q\n' "${BT_PAIR_MAC}"
	printf 'DO_BT_TEST=%q\n' "${DO_BT_TEST}"
	printf 'BT_TEST_MAC=%q\n' "${BT_TEST_MAC}"
	printf 'DO_USB_TEST=%q\n' "${DO_USB_TEST}"
	printf 'REQUIRE_USB=%q\n' "${REQUIRE_USB}"
	printf 'PREF_PROFILE=%q\n' "${PREF_PROFILE}"
	cat <<'REMOTE_EOF'
export PATH="${PATH}:/sbin:/usr/sbin"
STAGE="init"
ACTIVE_PLAY_PID=""
ACTIVE_TMP_WAV=""

cleanup_remote() {
	if [ -n "${ACTIVE_PLAY_PID}" ]; then
		kill "${ACTIVE_PLAY_PID}" 2>/dev/null || true
		wait "${ACTIVE_PLAY_PID}" 2>/dev/null || true
		ACTIVE_PLAY_PID=""
	fi
	if [ -n "${ACTIVE_TMP_WAV}" ]; then
		rm -f "${ACTIVE_TMP_WAV}" 2>/dev/null || true
		ACTIVE_TMP_WAV=""
	fi
}

on_err() {
	local rc=$?
	cleanup_remote
	echo "AUDIO_ACCEPT_ERR stage=${STAGE} rc=${rc}"
}
trap on_err ERR
trap cleanup_remote EXIT

UID_NUM=$(id -u)
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${UID_NUM}}"
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "${XDG_RUNTIME_DIR}/bus" ]; then
	export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
fi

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
	STAGE="bt_pair"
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

bt_info_is_a2dp_sink() {
	local info_text="$1"
	grep -qiE 'UUID:.*(Audio Sink|0000110b)' <<< "${info_text}"
}

bt_parse_hci_tx() {
	local hci_out="$1"
	local tx_bytes tx_err
	tx_bytes=$(printf '%s\n' "${hci_out}" | sed -n 's/.*TX bytes:\([0-9][0-9]*\).*/\1/p' | awk 'found==0{print; found=1}')
	tx_err=$(printf '%s\n' "${hci_out}" | grep 'TX bytes:' | sed -n 's/.*errors:\([0-9][0-9]*\).*/\1/p' | awk 'found==0{print; found=1}')
	echo "${tx_bytes:-invalid} ${tx_err:-0}"
}

bt_test_playback() {
	local mac="$1"
	STAGE="bt_prereq"
	echo "=== BT-A2DP Readiness & Playback Proof ==="

	local hci_info
	hci_info=$(hciconfig -a hci0 2>&1 || true)
	printf '%s\n' "${hci_info}" | grep -E "BD Address|UP RUNNING|HCI Version" || true
	if ! grep -q "UP RUNNING" <<< "${hci_info}"; then
		echo "BT_A2DP_STATUS=FAIL stage=bt_prereq reason=hci0_not_running"
		return 0
	fi

	local bt_active pw_active
	bt_active=$(systemctl is-active bluetooth 2>/dev/null || echo "inactive")
	echo "bluetooth.service=${bt_active}"
	if [ "${bt_active}" != "active" ]; then
		echo "BT_A2DP_STATUS=FAIL stage=bt_prereq reason=bluetooth_service_inactive state=${bt_active}"
		return 0
	fi

	if ! pw_active=$(systemctl --user is-active pipewire pipewire-pulse wireplumber 2>&1); then
		echo "pipewire user services: ${pw_active}"
		echo "BT_A2DP_STATUS=FAIL stage=bt_prereq reason=pipewire_inactive"
		return 0
	fi

	STAGE="bt_target"
	local target_connected=0
	if [ -z "${mac}" ]; then
		local cand cand_info
		while read -r cand; do
			[ -n "${cand}" ] || continue
			cand_info=$(bluetoothctl info "${cand}" 2>/dev/null || true)
			if grep -q "Connected: yes" <<< "${cand_info}" && bt_info_is_a2dp_sink "${cand_info}"; then
				mac="${cand}"
				target_connected=1
				break
			fi
		done < <({ bluetoothctl devices Connected 2>/dev/null || true; } | awk '/^Device / {print $2}')

		if [ -z "${mac}" ]; then
			while read -r cand; do
				[ -n "${cand}" ] || continue
				cand_info=$(bluetoothctl info "${cand}" 2>/dev/null || true)
				if bt_info_is_a2dp_sink "${cand_info}"; then
					mac="${cand}"
					break
				fi
			done < <({ bluetoothctl devices Paired 2>/dev/null || true; } | awk '/^Device / {print $2}')
		fi
	fi

	if [ -z "${mac}" ]; then
		echo "BT_A2DP_STATUS=PENDING_HARDWARE reason=no_connected_a2dp_sink"
		return 0
	fi

	mac=$(echo "${mac}" | tr '[:lower:]' '[:upper:]')
	echo "Target BT device: ${mac}"

	local dev_info
	dev_info=$(bluetoothctl info "${mac}" 2>/dev/null || true)
	if ! grep -q "Connected: yes" <<< "${dev_info}"; then
		bluetoothctl connect "${mac}" >/dev/null 2>&1 || true
		sleep 2
		dev_info=$(bluetoothctl info "${mac}" 2>/dev/null || true)
	fi

	if ! grep -q "Connected: yes" <<< "${dev_info}"; then
		echo "BT_A2DP_STATUS=PENDING_HARDWARE reason=a2dp_sink_not_connected mac=${mac}"
		return 0
	fi
	if ! bt_info_is_a2dp_sink "${dev_info}"; then
		echo "BT_A2DP_STATUS=PENDING_HARDWARE reason=non_audio_peer mac=${mac}"
		return 0
	fi

	printf '%s\n' "${dev_info}" | grep -E "Name:|Paired:|Bonded:|Trusted:|Connected:" || true

	local mac_us="${mac//:/_}"
	local card_name="bluez_card.${mac_us}"
	local sink_prefix="bluez_output.${mac_us}."

	STAGE="bt_profile"
	local prof_info
	prof_info=$({ pw-dump 2>/dev/null || true; } | python3 -c '
import json, sys
card_name, pref = sys.argv[1], sys.argv[2]
try:
    dump = json.load(sys.stdin)
except Exception:
    sys.exit(0)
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
        print(obj["id"], cur or "none", chosen["index"] if chosen else "none", chosen["name"] if chosen else "none")
        break
' "${card_name}" "${PREF_PROFILE}")
	if [ -z "${prof_info}" ]; then
		echo "ERROR: PipeWire device ${card_name} not found" >&2
		echo "BT_A2DP_STATUS=FAIL stage=bt_profile reason=bluez_card_missing mac=${mac}"
		return 0
	fi
	local card_id cur_prof target_idx target_prof
	read -r card_id cur_prof target_idx target_prof <<<"${prof_info}"
	echo "BlueZ card id=${card_id} current_profile=${cur_prof} target_profile=${target_prof}(${target_idx})"
	if [[ "${cur_prof}" != a2dp-sink* ]]; then
		if [ "${target_idx}" = "none" ] || [ -z "${target_idx}" ]; then
			echo "ERROR: no available a2dp-sink profile" >&2
			echo "BT_A2DP_STATUS=FAIL stage=bt_profile reason=no_a2dp_sink_profile mac=${mac}"
			return 0
		fi
		if ! wpctl set-profile "${card_id}" "${target_idx}"; then
			echo "BT_A2DP_STATUS=FAIL stage=bt_profile reason=set_profile_failed mac=${mac}"
			return 0
		fi
		sleep 1.5
	fi

	STAGE="bt_sink"
	local sink_info
	sink_info=$({ pw-dump 2>/dev/null || true; } | python3 -c '
import json, sys
prefix = sys.argv[1]
try:
    dump = json.load(sys.stdin)
except Exception:
    sys.exit(0)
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
		echo "BT_A2DP_STATUS=FAIL stage=bt_sink reason=bluez_sink_missing mac=${mac}"
		return 0
	fi
	local sink_id sink_name sink_codec
	read -r sink_id sink_name sink_codec <<<"${sink_info}"
	if ! wpctl set-default "${sink_id}"; then
		echo "BT_A2DP_STATUS=FAIL stage=bt_sink reason=set_default_failed sink=${sink_name}"
		return 0
	fi
	sleep 0.5
	echo "WirePlumber default sink set: id=${sink_id} name=${sink_name} codec=${sink_codec}"
	{ wpctl status 2>/dev/null || true; } | grep -A 15 "^Audio" || true
	{ wpctl status 2>/dev/null || true; } | grep -A 5 "^Settings" || true

	STAGE="bt_playback"
	local tp_path
	tp_path=$({ busctl tree org.bluez 2>/dev/null || true; } | sed -n "s#.*\\(/org/bluez/hci[0-9]*/dev_${mac_us}/sep[0-9]*/fd[0-9]*\\).*#\\1#p" | awk 'found==0{print; found=1}')

	local wav="/tmp/p3s-audio-test.wav"
	ACTIVE_TMP_WAV="${wav}"
	gen_test_wav "${wav}"

	local hci_before hci_after tx_before err_before tx_after err_after
	hci_before=$(hciconfig hci0 2>/dev/null || true)
	read -r tx_before err_before <<<"$(bt_parse_hci_tx "${hci_before}")"
	if [ "${tx_before}" = "invalid" ]; then
		rm -f "${wav}"
		ACTIVE_TMP_WAV=""
		echo "BT_A2DP_STATUS=FAIL stage=bt_playback reason=hci0_tx_stats_missing mac=${mac}"
		return 0
	fi

	pw-play "${wav}" &
	ACTIVE_PLAY_PID=$!
	sleep 0.9

	echo "--- Live BT Playback Snapshot ---"
	local tp_active=0 tp_props="" tp_state=""
	if [ -n "${tp_path}" ]; then
		tp_state=$(busctl get-property org.bluez "${tp_path}" org.bluez.MediaTransport1 State 2>/dev/null || true)
		tp_props=$(busctl get-property org.bluez "${tp_path}" org.bluez.MediaTransport1 State Codec Delay Volume 2>/dev/null | tr '\n' ' ' || true)
		echo "MediaTransport1 (${tp_path}): ${tp_props}"
		if grep -q '"active"' <<< "${tp_state}"; then
			tp_active=1
		fi
	else
		echo "MediaTransport1: (none)"
	fi
	{ pw-top -b -n 2 2>/dev/null || true; } | tail -n 10 || true
	{ wpctl status 2>/dev/null || true; } | grep -A 6 "Streams:" || true

	local play_rc=0
	wait "${ACTIVE_PLAY_PID}" || play_rc=$?
	ACTIVE_PLAY_PID=""
	rm -f "${wav}"
	ACTIVE_TMP_WAV=""

	hci_after=$(hciconfig hci0 2>/dev/null || true)
	read -r tx_after err_after <<<"$(bt_parse_hci_tx "${hci_after}")"
	if [ "${tx_after}" = "invalid" ]; then
		echo "BT_A2DP_STATUS=FAIL stage=bt_playback reason=hci0_tx_stats_missing mac=${mac}"
		return 0
	fi
	local tx_delta=$((tx_after - tx_before))
	echo "BT playback rc=${play_rc} tp_active=${tp_active} tx_bytes_delta=${tx_delta} hci_tx_errors=${err_after}"
	if [ "${play_rc}" -ne 0 ] || [ "${tp_active}" -ne 1 ] || [ "${tx_delta}" -le 0 ] || [ "${err_after}" -gt "${err_before}" ]; then
		echo "BT_A2DP_STATUS=FAIL stage=bt_playback reason=playback_unproven mac=${mac} rc=${play_rc} tp_active=${tp_active} tx_bytes_delta=${tx_delta}"
		return 0
	fi
	echo "BT_A2DP_STATUS=PASS mac=${mac} codec=${sink_codec} tp_active=1 tx_bytes_delta=${tx_delta}"
}

read_pcm_snapshot() {
	local card_num="$1"
	local sub_dir="" d=""
	for d in /proc/asound/card"${card_num}"/pcm*p/sub0; do
		if [ -d "${d}" ]; then
			sub_dir="${d}"
			break
		fi
	done
	if [ -z "${sub_dir}" ] || [ ! -r "${sub_dir}/status" ]; then
		echo "absent unknown 0 0 absent"
		return 0
	fi

	local hwp_text="absent"
	if [ -r "${sub_dir}/hw_params" ]; then
		hwp_text=$(cat "${sub_dir}/hw_params" 2>/dev/null || echo "absent")
	fi
	local hwp_open="no"
	if [ -n "${hwp_text}" ] && ! grep -qx 'closed' <<< "${hwp_text}" && [ "${hwp_text}" != "absent" ]; then
		hwp_open="yes"
	fi

	local st_text
	st_text=$(cat "${sub_dir}/status" 2>/dev/null || true)
	local pcm_state hw_ptr appl_ptr
	pcm_state=$(printf '%s\n' "${st_text}" | sed -n 's/^[[:space:]]*state:[[:space:]]*\([^[:space:]]*\).*/\1/p' | awk 'found==0{print; found=1}')
	hw_ptr=$(printf '%s\n' "${st_text}" | sed -n 's/^[[:space:]]*hw_ptr[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | awk 'found==0{print; found=1}')
	appl_ptr=$(printf '%s\n' "${st_text}" | sed -n 's/^[[:space:]]*appl_ptr[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | awk 'found==0{print; found=1}')
	echo "${hwp_open} ${pcm_state:-unknown} ${hw_ptr:-0} ${appl_ptr:-0} ${sub_dir}"
}

usb_test_playback() {
	STAGE="usb_prereq"
	echo "=== USB-C Audio Readiness & Playback Proof ==="
	if [ -r /proc/config.gz ]; then
		{ zcat /proc/config.gz 2>/dev/null || true; } | grep -E "^CONFIG_SND_USB_AUDIO=" || true
	fi
	{ dmesg 2>/dev/null || true; } | grep "snd-usb-audio" || true
	ls -l /usr/lib/aarch64-linux-gnu/spa-0.2/alsa/libspa-alsa.so 2>/dev/null || echo "spa-alsa: absent"
	echo "Type-C data_role: $({ cat /sys/class/typec/port0/data_role 2>/dev/null || echo n/a; } | tr -d '\n')"
	echo "USB role:         $({ cat /sys/class/usb_role/10e00000.usb-role-switch/role 2>/dev/null || echo n/a; } | tr -d '\n')"

	local cards_out=""
	if [ -r /proc/asound/cards ]; then
		cards_out=$(cat /proc/asound/cards 2>/dev/null || true)
		printf '%s\n' "${cards_out}"
	else
		echo "(no /proc/asound/cards)"
	fi

	STAGE="usb_card"
	local usb_card="" non_usb_cards="" cnum drv_path card_drv
	local active_cards
	active_cards=$(printf '%s\n' "${cards_out}" | awk '/^[[:space:]]*[0-9]+[[:space:]]+\[/{print $1}' | awk '!seen[$0]++')
	for cnum in ${active_cards}; do
		card_drv="unknown"
		if [ -L "/sys/class/sound/card${cnum}/device/driver" ]; then
			drv_path=$(readlink -f "/sys/class/sound/card${cnum}/device/driver" 2>/dev/null || true)
			if [ -n "${drv_path}" ]; then
				card_drv=$(basename "${drv_path}")
			fi
		fi
		if [ "${card_drv}" = "snd-usb-audio" ] || [ -r "/proc/asound/card${cnum}/usbid" ]; then
			if [ -z "${usb_card}" ]; then
				usb_card="${cnum}"
			fi
		else
			non_usb_cards="${non_usb_cards} card${cnum}:${card_drv}"
		fi
	done
	non_usb_cards="${non_usb_cards# }"

	local usb_audio_ifaces="" cls cls_val
	for cls in /sys/bus/usb/devices/*/bInterfaceClass; do
		if [ -r "${cls}" ]; then
			cls_val=$({ cat "${cls}" 2>/dev/null || true; } | tr -d '[:space:]')
			if [ "${cls_val}" = "01" ]; then
				usb_audio_ifaces="${usb_audio_ifaces} $(basename "$(dirname "${cls}")")"
			fi
		fi
	done
	usb_audio_ifaces="${usb_audio_ifaces# }"

	echo "USB card scan: usb_card=${usb_card:-none} non_usb_cards=${non_usb_cards:-none} usb_ifaces=${usb_audio_ifaces:-none}"

	if [ -z "${usb_card}" ]; then
		if [ -n "${usb_audio_ifaces}" ]; then
			echo "USB_AUDIO_STATUS=FAIL stage=usb_card reason=usb_audio_iface_without_alsa_card ifaces=${usb_audio_ifaces// /,}"
			return 0
		fi
		if [ -n "${non_usb_cards}" ]; then
			if [ "${REQUIRE_USB}" -eq 1 ]; then
				echo "USB_AUDIO_STATUS=FAIL stage=usb_card reason=non_usb_card_only non_usb_cards=${non_usb_cards// /,}"
			else
				echo "USB_AUDIO_STATUS=PENDING_HARDWARE reason=non_usb_card_only non_usb_cards=${non_usb_cards// /,}"
			fi
			return 0
		fi
		if [ "${REQUIRE_USB}" -eq 1 ]; then
			echo "USB_AUDIO_STATUS=FAIL stage=usb_card reason=no_usb_dac_attached"
		else
			echo "USB_AUDIO_STATUS=PENDING_HARDWARE reason=no_usb_dac_attached"
		fi
		return 0
	fi

	STAGE="usb_sink"
	local sink_info
	sink_info=$({ pw-dump 2>/dev/null || true; } | python3 -c '
import json, sys
want_card = sys.argv[1]
try:
    dump = json.load(sys.stdin)
except Exception:
    sys.exit(0)
fallback = None
for obj in dump:
    props = obj.get("info", {}).get("props", {})
    if obj.get("type") == "PipeWire:Interface:Node" and props.get("media.class") == "Audio/Sink":
        name = props.get("node.name", "")
        if name.startswith("alsa_output.usb-"):
            alsa_card = str(props.get("alsa.card", ""))
            if alsa_card == want_card:
                print(obj["id"], name)
                sys.exit(0)
            if not alsa_card and fallback is None:
                fallback = (obj["id"], name)
if fallback is not None:
    print(fallback[0], fallback[1])
' "${usb_card}")
	if [ -z "${sink_info}" ]; then
		echo "ERROR: USB ALSA card ${usb_card} present but no matching PipeWire alsa_output.usb-* sink found" >&2
		echo "USB_AUDIO_STATUS=FAIL stage=usb_sink reason=pipewire_usb_sink_missing card=${usb_card}"
		return 0
	fi
	local sink_id sink_name
	read -r sink_id sink_name <<<"${sink_info}"
	if ! wpctl set-default "${sink_id}"; then
		echo "USB_AUDIO_STATUS=FAIL stage=usb_sink reason=set_default_failed card=${usb_card} sink=${sink_name}"
		return 0
	fi
	sleep 0.5
	echo "WirePlumber default sink set: id=${sink_id} name=${sink_name}"
	{ wpctl status 2>/dev/null || true; } | grep -A 15 "^Audio" || true
	{ wpctl status 2>/dev/null || true; } | grep -A 5 "^Settings" || true

	STAGE="usb_playback"
	local wav="/tmp/p3s-usb-test.wav"
	ACTIVE_TMP_WAV="${wav}"
	gen_test_wav "${wav}"
	pw-play "${wav}" &
	ACTIVE_PLAY_PID=$!
	sleep 0.6

	local hwp1 st1 hw1 appl1 sub1
	read -r hwp1 st1 hw1 appl1 sub1 <<<"$(read_pcm_snapshot "${usb_card}")"
	sleep 0.5
	local hwp2 st2 hw2 appl2 sub2
	read -r hwp2 st2 hw2 appl2 sub2 <<<"$(read_pcm_snapshot "${usb_card}")"

	echo "--- Live USB-C Playback Snapshot ---"
	{ pw-top -b -n 2 2>/dev/null || true; } | tail -n 10 || true
	{ wpctl status 2>/dev/null || true; } | grep -A 6 "Streams:" || true
	if [ "${sub2}" != "absent" ]; then
		head -n 30 "${sub2}/hw_params" "${sub2}/status" 2>/dev/null || true
	fi

	local play_rc=0
	wait "${ACTIVE_PLAY_PID}" || play_rc=$?
	ACTIVE_PLAY_PID=""
	rm -f "${wav}"
	ACTIVE_TMP_WAV=""

	local hw_delta=$((hw2 - hw1))
	local appl_delta=$((appl2 - appl1))
	local pcm_moved=0
	if { [ "${hwp1}" = "yes" ] || [ "${hwp2}" = "yes" ]; } &&
		{ [ "${st1}" = "RUNNING" ] || [ "${st2}" = "RUNNING" ]; } &&
		{ [ "${hw_delta}" -gt 0 ] || [ "${appl_delta}" -gt 0 ]; }; then
		pcm_moved=1
	fi

	echo "USB playback rc=${play_rc} card=${usb_card} pcm_state=${st1}->${st2} hwp_open=${hwp1}/${hwp2} hw_ptr=${hw1}->${hw2} appl_ptr=${appl1}->${appl2}"
	if [ "${play_rc}" -ne 0 ] || [ "${pcm_moved}" -ne 1 ]; then
		echo "USB_AUDIO_STATUS=FAIL stage=usb_playback reason=pcm_movement_unproven card=${usb_card} rc=${play_rc} pcm_state=${st2} hw_delta=${hw_delta} appl_delta=${appl_delta}"
		return 0
	fi
	echo "USB_AUDIO_STATUS=PASS card=${usb_card} sink=${sink_name} hw_ptr_delta=${hw_delta} appl_ptr_delta=${appl_delta}"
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

run_target() {
	if [ "${LOCAL_MODE}" -eq 1 ]; then
		bash -s <<<"${REMOTE_SCRIPT}" 2>&1
		return $?
	fi

	local ssh_opts=(
		-o BatchMode=yes
		-o ConnectTimeout=8
		-o StrictHostKeyChecking=accept-new
		-p "${SSH_PORT}"
	)
	if [ -n "${SSH_IDENTITY}" ]; then
		ssh_opts+=(-i "${SSH_IDENTITY}" -o IdentitiesOnly=yes)
	fi
	if [ -n "${KNOWN_HOSTS}" ]; then
		ssh_opts+=(-o "UserKnownHostsFile=${KNOWN_HOSTS}")
	fi

	"${SSH_CMD}" "${ssh_opts[@]}" "${SSH_USER}@${TARGET_HOST}" "bash -s" <<<"${REMOTE_SCRIPT}" 2>&1
}

set +e
ACCEPT_OUT=$(run_target)
REMOTE_RC=$?
set -e

if [ -n "${LOG_FILE}" ]; then
	mkdir -p "$(dirname -- "${LOG_FILE}")"
	{
		echo "### p3s-audio-accept run ($(date -u +%Y-%m-%dT%H%M%SZ))"
		printf '%s\n' "${ACCEPT_OUT}"
	} > "${LOG_FILE}"
fi

printf '%s\n' "${ACCEPT_OUT}"
p3s_audio_accept_eval_markers "${DO_BT_TEST}" "${DO_USB_TEST}" "${ACCEPT_OUT}" "${REMOTE_RC}"
