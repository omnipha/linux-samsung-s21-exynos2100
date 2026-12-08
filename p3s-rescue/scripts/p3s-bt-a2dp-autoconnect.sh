#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-bt-a2dp-autoconnect.sh — Boot-time BT A2DP autoconnect and WirePlumber
# default sink setup for p3s (Issue #60). Zero secrets or MACs in Git.
#
# Peer configuration (first match wins):
#   1. --peer <MAC>
#   2. P3S_BT_A2DP_PEER environment variable
#   3. Out-of-git config file:
#      $P3S_BT_A2DP_CONF, ~/.config/p3s/bt-a2dp.conf, or /etc/p3s/bt-a2dp.conf
#      Format:
#        P3S_BT_A2DP_PEER=XX:XX:XX:XX:XX:XX
#        P3S_BT_A2DP_PROFILE=a2dp-sink-sbc   (optional, default: a2dp-sink-sbc)
#        P3S_BT_A2DP_TIMEOUT=45              (optional, default: 45)
#
# Usage:
#   p3s-bt-a2dp-autoconnect.sh [options]
#
# Options:
#   --peer MAC           Target trusted Bluetooth peer MAC (overrides env/config)
#   --profile NAME       PipeWire BlueZ5 sink profile (default: a2dp-sink-sbc)
#   --timeout SEC        Max wait for bluetoothd/hci0/PipeWire (default: 45)
#   --dry-run            Read-only check; print planned actions without modifying state
#   --host ADDR          Execute remotely over SSH instead of locally
#   --user USER          SSH user (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   -h, --help           Show this help

set -euo pipefail

CLI_PEER="${P3S_BT_A2DP_PEER:-}"
CLI_PROFILE="${P3S_BT_A2DP_PROFILE:-}"
CLI_TIMEOUT="${P3S_BT_A2DP_TIMEOUT:-}"
DRY_RUN=0
SSH_HOST=""
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"

usage() {
	sed -n '2,29p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--peer)     require_arg $# "$1"; CLI_PEER="$2"; shift 2 ;;
	--profile)  require_arg $# "$1"; CLI_PROFILE="$2"; shift 2 ;;
	--timeout)  require_arg $# "$1"; CLI_TIMEOUT="$2"; shift 2 ;;
	--dry-run)  DRY_RUN=1; shift ;;
	--host)     require_arg $# "$1"; SSH_HOST="$2"; shift 2 ;;
	--user)     require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)     require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity) require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	-h|--help)  usage; exit 0 ;;
	*)          echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

REMOTE_BODY=$(cat <<'SCRIPT_EOF'
set -euo pipefail

PEER="__CLI_PEER__"
PROFILE="__CLI_PROFILE__"
TIMEOUT="__CLI_TIMEOUT__"
DRY_RUN="__DRY_RUN__"

UID_NUM=$(id -u)
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${UID_NUM}}"

load_conf_file() {
	local f="$1"
	[ -r "$f" ] || return 0
	while IFS= read -r line || [ -n "$line" ]; do
		line="${line%%#*}"
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%"${line##*[![:space:]]}"}"
		[ -n "$line" ] || continue
		case "$line" in
		P3S_BT_A2DP_PEER=*)
			[ -z "$PEER" ] && PEER="${line#P3S_BT_A2DP_PEER=}"
			;;
		P3S_BT_A2DP_PROFILE=*)
			[ -z "$PROFILE" ] && PROFILE="${line#P3S_BT_A2DP_PROFILE=}"
			;;
		P3S_BT_A2DP_TIMEOUT=*)
			[ -z "$TIMEOUT" ] && TIMEOUT="${line#P3S_BT_A2DP_TIMEOUT=}"
			;;
		esac
	done < "$f"
}

if [ -n "${P3S_BT_A2DP_CONF:-}" ]; then
	load_conf_file "${P3S_BT_A2DP_CONF}"
fi
load_conf_file "${XDG_CONFIG_HOME:-${HOME}/.config}/p3s/bt-a2dp.conf"
load_conf_file "/etc/p3s/bt-a2dp.conf"

PEER="${PEER%\"}"
PEER="${PEER#\"}"
PROFILE="${PROFILE%\"}"
PROFILE="${PROFILE#\"}"
PROFILE="${PROFILE:-a2dp-sink-sbc}"
TIMEOUT="${TIMEOUT:-45}"

is_ready() {
	systemctl is-active --quiet bluetooth || return 1
	hciconfig hci0 2>/dev/null | grep -q "UP RUNNING" || return 1
	bluetoothctl show 2>/dev/null | grep -q "Powered: yes" || return 1
	systemctl --user is-active --quiet pipewire || return 1
	systemctl --user is-active --quiet wireplumber || return 1
	return 0
}

if [ "${DRY_RUN}" -eq 1 ]; then
	echo "=== BT A2DP Autoconnect Dry-Run ==="
	echo "bluetooth.service:   $(systemctl is-active bluetooth 2>/dev/null || echo inactive)"
	echo "hci0 state:          $(hciconfig hci0 2>/dev/null | awk '/UP RUNNING/{$1=$1;print;exit}' || echo down)"
	echo "hci0 powered:        $(bluetoothctl show 2>/dev/null | sed -n 's/^[[:space:]]*Powered: //p' | head -n 1)"
	echo "pipewire.service:    $(systemctl --user is-active pipewire 2>/dev/null || echo inactive)"
	echo "wireplumber.service: $(systemctl --user is-active wireplumber 2>/dev/null || echo inactive)"

	if [ -z "${PEER}" ]; then
		PEER=$(bluetoothctl devices Trusted 2>/dev/null | awk '/^Device / {print $2; exit}' || true)
		if [ -n "${PEER}" ]; then
			echo "peer source:         auto-detected first Trusted device (${PEER})"
		else
			echo "peer source:         none configured (set P3S_BT_A2DP_PEER or ~/.config/p3s/bt-a2dp.conf)"
			echo "DRY_RUN_STATUS=NO_PEER_CONFIGURED"
			exit 0
		fi
	else
		echo "peer source:         explicit (${PEER})"
	fi

	PEER=$(echo "${PEER}" | tr '[:lower:]' '[:upper:]')
	[[ "${PEER}" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]] || { echo "ERROR: invalid MAC '${PEER}'" >&2; exit 2; }

	echo "--- Peer Info (${PEER}) ---"
	PEER_INFO=$(bluetoothctl info "${PEER}" 2>/dev/null || true)
	if [ -z "${PEER_INFO}" ]; then
		echo "peer info: not in BlueZ cache (pair & trust first)"
		echo "DRY_RUN_STATUS=PEER_NOT_PAIRED"
		exit 0
	fi
	echo "${PEER_INFO}" | grep -E "Name:|Paired:|Bonded:|Trusted:|Connected:" || true
	PAIRED=$(echo "${PEER_INFO}" | awk '/Paired:/{print $2}')
	TRUSTED=$(echo "${PEER_INFO}" | awk '/Trusted:/{print $2}')
	CONNECTED=$(echo "${PEER_INFO}" | awk '/Connected:/{print $2}')

	MAC_US="${PEER//:/_}"
	CARD_NAME="bluez_card.${MAC_US}"
	SINK_PREFIX="bluez_output.${MAC_US}."

	echo "--- PipeWire / WirePlumber Inspection ---"
	pw-dump 2>/dev/null | python3 -c '
import json, sys
card_name, sink_prefix, want_prof = sys.argv[1], sys.argv[2], sys.argv[3]
dump = json.load(sys.stdin)
card = None
sinks = []
default_sink = None
for obj in dump:
    props = obj.get("info", {}).get("props", {})
    otype = obj.get("type")
    if otype == "PipeWire:Interface:Device" and props.get("device.name") == card_name:
        card = obj
    elif otype == "PipeWire:Interface:Node" and props.get("media.class") == "Audio/Sink":
        if props.get("node.name", "").startswith(sink_prefix):
            sinks.append(obj)
    elif otype == "PipeWire:Interface:Metadata":
        for m in obj.get("metadata", []):
            if m.get("key") == "default.configured.audio.sink":
                default_sink = m.get("value")

if card:
    cprops = card["info"]["props"]
    profs = card["info"].get("params", {}).get("EnumProfile", [])
    avail = [p for p in profs if p.get("available") == "yes" and p.get("name", "").startswith("a2dp-sink")]
    chosen = next((p for p in avail if p.get("name") == want_prof), avail[0] if avail else None)
    cid = card["id"]
    cprof = cprops.get("bluez5.profile")
    tname = chosen.get("name") if chosen else "none"
    tidx = chosen.get("index") if chosen else "n/a"
    print(f"card: id={cid} name={card_name} current_profile={cprof}")
    print(f"target profile: {tname} (index={tidx})")
else:
    print(f"card: {card_name} not present (created upon BT connect)")

if sinks:
    for s in sinks:
        sp = s["info"]["props"]
        sid = s["id"]
        sname = sp.get("node.name")
        scodec = sp.get("api.bluez5.codec", "unknown")
        print(f"sink: id={sid} name={sname} codec={scodec}")
else:
    print(f"sink: {sink_prefix}* not present (created once a2dp-sink profile is active)")
print(f"configured default sink metadata: {default_sink}")
' "${CARD_NAME}" "${SINK_PREFIX}" "${PROFILE}"

	echo "--- Planned Boot Actions (not executed in --dry-run) ---"
	if [ "${PAIRED}" != "yes" ] || [ "${TRUSTED}" != "yes" ]; then
		echo "WOULD ABORT: peer ${PEER} requires Paired=yes and Trusted=yes (paired=${PAIRED:-no}, trusted=${TRUSTED:-no})"
		echo "DRY_RUN_STATUS=NEEDS_PAIR_TRUST"
		exit 0
	fi
	[ "${CONNECTED}" = "yes" ] || echo "1. bluetoothctl connect ${PEER}"
	echo "2. wpctl set-profile <${CARD_NAME}_id> <${PROFILE}_index>"
	echo "3. wpctl set-default <${SINK_PREFIX}*_id>"
	echo "DRY_RUN_STATUS=PASS"
	exit 0
fi

# Normal execution mode (boot-time / systemd user service)
[ -n "${PEER}" ] || { echo "ERROR: no peer MAC configured (set P3S_BT_A2DP_PEER or ~/.config/p3s/bt-a2dp.conf)" >&2; exit 2; }
PEER=$(echo "${PEER}" | tr '[:lower:]' '[:upper:]')
[[ "${PEER}" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]] || { echo "ERROR: invalid MAC '${PEER}'" >&2; exit 2; }

deadline=$((SECONDS + TIMEOUT))
while ! is_ready; do
	if [ "${SECONDS}" -ge "${deadline}" ]; then
		echo "ERROR: timeout waiting for bluetoothd/hci0/pipewire/wireplumber (${TIMEOUT}s)" >&2
		exit 1
	fi
	sleep 1
done

PEER_INFO=$(bluetoothctl info "${PEER}" 2>/dev/null || true)
echo "${PEER_INFO}" | grep -q "Paired: yes" || { echo "ERROR: peer ${PEER} is not paired" >&2; exit 1; }
echo "${PEER_INFO}" | grep -q "Trusted: yes" || { echo "ERROR: peer ${PEER} is not trusted" >&2; exit 1; }

if ! bluetoothctl info "${PEER}" | grep -q "Connected: yes"; then
	conn_ok=0
	for _ in 1 2 3; do
		if bluetoothctl connect "${PEER}"; then
			conn_ok=1
			break
		fi
		sleep 2
	done
	[ "${conn_ok}" -eq 1 ] || { echo "ERROR: failed to connect ${PEER}" >&2; exit 1; }
fi

MAC_US="${PEER//:/_}"
CARD_NAME="bluez_card.${MAC_US}"
SINK_PREFIX="bluez_output.${MAC_US}."

card_deadline=$((SECONDS + 15))
prof_info=""
while [ "${SECONDS}" -lt "${card_deadline}" ]; do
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
        order = [pref, "a2dp-sink-sbc", "a2dp-sink-sbc_xq", "a2dp-sink-aptx", "a2dp-sink"]
        chosen = None
        for want in order:
            if not want:
                continue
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
' "${CARD_NAME}" "${PROFILE}")
	if [ -n "${prof_info}" ]; then
		break
	fi
	sleep 1
done

[ -n "${prof_info}" ] || { echo "ERROR: PipeWire card ${CARD_NAME} not found" >&2; exit 1; }
read -r card_id cur_prof target_idx target_prof <<<"${prof_info}"
if [ "${cur_prof}" != "${target_prof}" ] && [ -n "${target_idx}" ]; then
	wpctl set-profile "${card_id}" "${target_idx}"
fi

sink_deadline=$((SECONDS + 10))
sink_info=""
while [ "${SECONDS}" -lt "${sink_deadline}" ]; do
	sink_info=$(pw-dump | python3 -c '
import json, sys
prefix = sys.argv[1]
dump = json.load(sys.stdin)
for obj in dump:
    props = obj.get("info", {}).get("props", {})
    if obj.get("type") == "PipeWire:Interface:Node" and props.get("media.class") == "Audio/Sink":
        name = props.get("node.name", "")
        if name.startswith(prefix):
            print(obj["id"], name)
            break
' "${SINK_PREFIX}")
	if [ -n "${sink_info}" ]; then
		break
	fi
	sleep 1
done

[ -n "${sink_info}" ] || { echo "ERROR: PipeWire sink ${SINK_PREFIX}* not found" >&2; exit 1; }
read -r sink_id sink_name <<<"${sink_info}"
wpctl set-default "${sink_id}"
echo "BT_AUTOCONNECT_OK peer=${PEER} profile=${target_prof} sink_id=${sink_id} sink=${sink_name}"
SCRIPT_EOF
)

REMOTE_BODY="${REMOTE_BODY//__CLI_PEER__/${CLI_PEER}}"
REMOTE_BODY="${REMOTE_BODY//__CLI_PROFILE__/${CLI_PROFILE}}"
REMOTE_BODY="${REMOTE_BODY//__CLI_TIMEOUT__/${CLI_TIMEOUT}}"
REMOTE_BODY="${REMOTE_BODY//__DRY_RUN__/${DRY_RUN}}"

if [ -n "${SSH_HOST}" ]; then
	SSH_OPTS=(
		-o BatchMode=yes
		-o ConnectTimeout=8
		-o StrictHostKeyChecking=accept-new
		-p "${SSH_PORT}"
	)
	if [ -n "${SSH_IDENTITY}" ]; then
		SSH_OPTS+=(-i "${SSH_IDENTITY}")
	fi
	ssh "${SSH_OPTS[@]}" "${SSH_USER}@${SSH_HOST}" "bash -s" <<<"${REMOTE_BODY}"
	exit $?
fi

bash -s <<<"${REMOTE_BODY}"
