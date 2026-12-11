#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-bt-audio-status.sh — Read-only host SSH check for Bluetooth A2DP
# readiness and PipeWire bluez5 sink state on mb011 (#60).
# Defaults to --dry-run (zero SSH, no writes, never starts services, never
# pairs or connects). Only queries the device when explicitly called with --run.
#
# Usage:
#   p3s-rescue/scripts/p3s-bt-audio-status.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run            Validate local options & print plan without SSH (default)
#   --run                Run read-only BT/rfkill/bluez5/PipeWire check via SSH
#   --host [USER@]HOST   Target SSH host (default: 192.168.178.155)
#   --user USER          SSH user if target omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --log FILE           Write captured output to FILE
#   -h, --help           Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK, BT_AUDIO_READY (connected A2DP sink peer + active
#       PipeWire/BlueZ SPA + MAC-matched bluez output sink), or BT_AUDIO_NO_HW
#       (BT stack unblocked, no controller or no connected A2DP audio sink)
#   1 = SSH error, stage failure, blocked rfkill, connected A2DP sink with
#       unavailable audio stack/mismatch, or invalid remote result marker (BT_AUDIO_FAIL)
#   2 = invalid CLI usage

set -euo pipefail

# Pure helpers shared identically between the remote execution stream (via
# `declare -f`) and host-only classifier unit tests (`P3S_BT_SOURCE_ONLY=1`).
p3s_bt_extract_sink_mac_us() {
	local node="${1^^}"
	local rest=""
	case "${node}" in
	BLUEZ_OUTPUT.*) rest="${node#BLUEZ_OUTPUT.}" ;;
	BLUEZ_SINK.*)   rest="${node#BLUEZ_SINK.}" ;;
	*) return 1 ;;
	esac
	rest="${rest//-/_}"
	if [[ "${rest}" =~ ^([0-9A-F]{2}_[0-9A-F]{2}_[0-9A-F]{2}_[0-9A-F]{2}_[0-9A-F]{2}_[0-9A-F]{2})(\.|$) ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
		return 0
	fi
	return 1
}

p3s_bt_classify_facts() {
	local bt_kernel_ok="${1:-0}"
	local rfkill_blocked="${2:-0}"
	local hci_list="${3:-}"
	local bluetoothd_running="${4:-0}"
	local connected_a2dp_macs="${5:-}"
	local connected_nonaudio_macs="${6:-}"
	local spa_bluez_present="${7:-0}"
	local pipewire_active="${8:-0}"
	local bluez_sink_nodes="${9:-}"

	connected_a2dp_macs="${connected_a2dp_macs//,/ }"
	connected_nonaudio_macs="${connected_nonaudio_macs//,/ }"
	bluez_sink_nodes="${bluez_sink_nodes//,/ }"

	# Collapse repeated whitespace while preserving single-space lists.
	connected_a2dp_macs=$(printf '%s\n' "${connected_a2dp_macs}" | awk '{$1=$1;print}')
	connected_nonaudio_macs=$(printf '%s\n' "${connected_nonaudio_macs}" | awk '{$1=$1;print}')
	bluez_sink_nodes=$(printf '%s\n' "${bluez_sink_nodes}" | awk '{$1=$1;print}')

	if [ "${bt_kernel_ok}" != "1" ]; then
		echo "BT_AUDIO_RESULT=FAIL stage=bt_kernel reason=bt_kernel_unsupported hci=${hci_list:-none}"
		return 0
	fi
	if [ "${rfkill_blocked}" != "0" ]; then
		echo "BT_AUDIO_RESULT=FAIL stage=rfkill reason=rfkill_blocked hci=${hci_list:-none}"
		return 0
	fi
	if [ -z "${hci_list}" ]; then
		echo "BT_AUDIO_RESULT=NO_HW reason=no_controller hci=none"
		return 0
	fi

	if [ -z "${connected_a2dp_macs}" ]; then
		if [ "${bluetoothd_running}" != "1" ]; then
			echo "BT_AUDIO_RESULT=NO_HW reason=bluetoothd_inactive hci=${hci_list}"
			return 0
		fi
		if [ -n "${bluez_sink_nodes}" ]; then
			echo "BT_AUDIO_RESULT=NO_HW reason=stale_sink_no_connected_peer hci=${hci_list} sinks=${bluez_sink_nodes// /,}"
			return 0
		fi
		if [ -n "${connected_nonaudio_macs}" ]; then
			echo "BT_AUDIO_RESULT=NO_HW reason=non_audio_peer_only hci=${hci_list} peers=${connected_nonaudio_macs// /,}"
			return 0
		fi
		echo "BT_AUDIO_RESULT=NO_HW reason=no_connected_a2dp_sink hci=${hci_list}"
		return 0
	fi

	if [ "${bluetoothd_running}" != "1" ]; then
		echo "BT_AUDIO_RESULT=FAIL stage=bluetoothd reason=bluetoothd_inactive hci=${hci_list} peers=${connected_a2dp_macs// /,}"
		return 0
	fi
	if [ "${spa_bluez_present}" != "1" ] || [ "${pipewire_active}" != "1" ]; then
		echo "BT_AUDIO_RESULT=FAIL stage=pipewire reason=audio_stack_unavailable hci=${hci_list} peers=${connected_a2dp_macs// /,} spa=${spa_bluez_present} pipewire=${pipewire_active}"
		return 0
	fi
	if [ -z "${bluez_sink_nodes}" ]; then
		echo "BT_AUDIO_RESULT=FAIL stage=pipewire reason=no_bluez_sink hci=${hci_list} peers=${connected_a2dp_macs// /,}"
		return 0
	fi

	local matched_pairs=""
	local mac mac_us node sink_mac_us
	for mac in ${connected_a2dp_macs}; do
		mac_us="${mac^^}"
		mac_us="${mac_us//:/_}"
		for node in ${bluez_sink_nodes}; do
			sink_mac_us=$(p3s_bt_extract_sink_mac_us "${node}" || true)
			if [ -n "${sink_mac_us}" ] && [ "${sink_mac_us}" = "${mac_us}" ]; then
				matched_pairs="${matched_pairs} ${mac^^}=${node}"
			fi
		done
	done

	if [ -n "${matched_pairs}" ]; then
		matched_pairs="${matched_pairs# }"
		echo "BT_AUDIO_RESULT=READY reason=connected_a2dp_sink_matched hci=${hci_list} matched=${matched_pairs// /,}"
		return 0
	fi

	echo "BT_AUDIO_RESULT=FAIL stage=pipewire reason=sink_identity_mismatch hci=${hci_list} peers=${connected_a2dp_macs// /,} sinks=${bluez_sink_nodes// /,}"
	return 0
}

if [ "${P3S_BT_SOURCE_ONLY:-0}" = "1" ]; then
	return 0 2>/dev/null || exit 0
fi

# shellcheck source=p3s-data-root.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/p3s-data-root.sh"

DEFAULT_LOG_DIR="$(p3s_mb011_path "build/audio60-logs/bt-audio")"
LOG_DIR="${P3S_BT_AUDIO_LOG_DIR:-${DEFAULT_LOG_DIR}}"
TARGET_ARG="${P3S_SSH_HOST:-192.168.178.155}"
TARGET_SET=0
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
MODE="dry-run"
LOG_FILE=""

usage() {
	sed -n '2,31p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run)     MODE="dry-run"; shift ;;
	--run)         MODE="run"; shift ;;
	--host)        require_arg $# "$1"; TARGET_ARG="$2"; TARGET_SET=1; shift 2 ;;
	--user)        require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)        require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)    require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts) require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--log)         require_arg $# "$1"; LOG_FILE="$2"; shift 2 ;;
	-h|--help)     usage; exit 0 ;;
	--)            shift; break ;;
	-*)            echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	*)
		if [ "${TARGET_SET}" -eq 1 ]; then
			echo "ERROR: unexpected extra positional argument: $1" >&2
			exit 2
		fi
		TARGET_ARG="$1"
		TARGET_SET=1
		shift
		;;
	esac
done

if [ $# -gt 0 ]; then
	if [ "${TARGET_SET}" -eq 1 ] || [ $# -gt 1 ]; then
		echo "ERROR: unexpected extra positional arguments: $*" >&2
		exit 2
	fi
	TARGET_ARG="$1"
	TARGET_SET=1
fi

case "${SSH_PORT}" in
''|*[!0-9]*)
	echo "ERROR: invalid --port: ${SSH_PORT}" >&2
	exit 2
	;;
esac

if [[ "${TARGET_ARG}" == *@* ]]; then
	SSH_TARGET="${TARGET_ARG}"
else
	SSH_TARGET="${SSH_USER}@${TARGET_ARG}"
fi

if [ -z "${LOG_FILE}" ]; then
	LOG_FILE="${LOG_DIR}/run-$(date -u +%Y%m%dT%H%M%SZ).log"
fi

if [ "${MODE}" = "dry-run" ]; then
	echo "PLAN: read-only SSH check on ${SSH_TARGET} (CONFIG_BT/modules, rfkill, bluetoothd, bluetoothctl show/devices/info for A2DP Audio Sink UUID 0000110b, PipeWire bluez5 SPA & MAC-matched bluez sinks as UID 1000)"
	echo "PLAN: write log to ${LOG_FILE}"
	echo "DRY_RUN_OK target=${SSH_TARGET}"
	exit 0
fi

SSH_OPTS=(
	-p "${SSH_PORT}"
	-o BatchMode=yes
	-o ConnectTimeout=10
	-o StrictHostKeyChecking=accept-new
)
if [ -n "${SSH_IDENTITY}" ]; then
	SSH_OPTS+=(-i "${SSH_IDENTITY}" -o IdentitiesOnly=yes)
fi
if [ -n "${KNOWN_HOSTS}" ]; then
	SSH_OPTS+=(-o "UserKnownHostsFile=${KNOWN_HOSTS}")
fi

mkdir -p "$(dirname -- "${LOG_FILE}")"

REMOTE_PAYLOAD=$(
	printf 'set -euo pipefail\n'
	declare -f p3s_bt_extract_sink_mac_us
	declare -f p3s_bt_classify_facts
	cat <<'REMOTE_EOF'
export PATH="${PATH}:/sbin:/usr/sbin"
STAGE="init"

on_err() {
	local rc=$?
	echo "BT_AUDIO_ERR stage=${STAGE} rc=${rc}"
}
trap on_err ERR

STAGE="meta"
KERNEL_REL=$(uname -r)
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
echo "META: kernel=${KERNEL_REL} boot_id=${BOOT_ID}"

STAGE="bt_kernel"
CFG_BT="unknown"
CFG_HCIUART="unknown"
CFG_BCM="unknown"
if [ -r /proc/config.gz ]; then
	CFG_DUMP=$({ zcat /proc/config.gz 2>/dev/null || true; })
	CFG_BT=$(printf '%s\n' "${CFG_DUMP}" | awk -F= 'f==0 && /^CONFIG_BT=/{print $2; f=1}')
	CFG_HCIUART=$(printf '%s\n' "${CFG_DUMP}" | awk -F= 'f==0 && /^CONFIG_BT_HCIUART=/{print $2; f=1}')
	CFG_BCM=$(printf '%s\n' "${CFG_DUMP}" | awk -F= 'f==0 && /^CONFIG_BT_HCIUART_BCM=/{print $2; f=1}')
	: "${CFG_BT:=unset}"
	: "${CFG_HCIUART:=unset}"
	: "${CFG_BCM:=unset}"
fi
echo "BT_CONFIG: CONFIG_BT=${CFG_BT} CONFIG_BT_HCIUART=${CFG_HCIUART} CONFIG_BT_HCIUART_BCM=${CFG_BCM}"

MOD_STATES=""
for mod in bluetooth btusb btrtl btintel btbcm hci_uart; do
	ST="absent"
	if grep -q "^${mod} " /proc/modules 2>/dev/null; then
		ST="loaded"
	elif [ -d "/sys/module/${mod}" ]; then
		ST="builtin"
	fi
	MOD_STATES="${MOD_STATES} ${mod}=${ST}"
done
echo "BT_MODULES:${MOD_STATES}"

HCI_LIST=""
for h in /sys/class/bluetooth/hci*; do
	if [ -e "${h}" ]; then
		HNAME=$(basename "${h}")
		if [ -z "${HCI_LIST}" ]; then
			HCI_LIST="${HNAME}"
		else
			HCI_LIST="${HCI_LIST},${HNAME}"
		fi
	fi
done
echo "BT_CONTROLLERS: ${HCI_LIST:-none}"

BT_KERNEL_OK=0
if [ "${CFG_BT}" = "y" ] || [ "${CFG_BT}" = "m" ] || [ -d /sys/module/bluetooth ] || [ -n "${HCI_LIST}" ]; then
	BT_KERNEL_OK=1
fi

STAGE="rfkill"
RFKILL_BLOCKED=0
echo "=== RFKILL_BEGIN ==="
for rf in /sys/class/rfkill/rfkill*; do
	if [ -d "${rf}" ]; then
		RTYPE=$({ cat "${rf}/type" 2>/dev/null || true; } | tr -d '[:space:]')
		RNAME=$({ cat "${rf}/name" 2>/dev/null || true; } | tr -d '[:space:]')
		RSOFT=$({ cat "${rf}/soft" 2>/dev/null || true; } | tr -d '[:space:]')
		RHARD=$({ cat "${rf}/hard" 2>/dev/null || true; } | tr -d '[:space:]')
		echo "$(basename "${rf}"): type=${RTYPE:-unknown} name=${RNAME:-unknown} soft=${RSOFT:-?} hard=${RHARD:-?}"
		if [ "${RTYPE}" = "bluetooth" ] && { [ "${RSOFT}" = "1" ] || [ "${RHARD}" = "1" ]; }; then
			RFKILL_BLOCKED=1
		fi
	fi
done
if command -v rfkill >/dev/null 2>&1; then
	RF_CLI=$(rfkill list bluetooth 2>/dev/null || true)
	if [ -n "${RF_CLI}" ]; then
		printf '%s\n' "${RF_CLI}"
		if printf '%s\n' "${RF_CLI}" | grep -qiE '(Soft|Hard) blocked:[[:space:]]*yes'; then
			RFKILL_BLOCKED=1
		fi
	fi
fi
echo "RFKILL_BT_BLOCKED=${RFKILL_BLOCKED}"
echo "=== RFKILL_END ==="

STAGE="bluetoothd"
BLUETOOTHD_PIDS=""
if command -v pgrep >/dev/null 2>&1; then
	BLUETOOTHD_PIDS=$(pgrep -d, -x bluetoothd 2>/dev/null || true)
fi
SVC_STATE="unknown"
SVC_SUB="unknown"
if command -v systemctl >/dev/null 2>&1; then
	SYSCTL_ERR=0
	SYSCTL_OUT=$(systemctl show bluetooth.service -p LoadState,ActiveState,SubState --no-pager 2>&1) || SYSCTL_ERR=$?
	if [ "${SYSCTL_ERR}" -ne 0 ]; then
		printf '%s\n' "${SYSCTL_OUT}"
		echo "BT_AUDIO_ERR stage=${STAGE} rc=${SYSCTL_ERR}: systemctl show bluetooth.service failed"
		exit 1
	fi
	SVC_STATE=$(printf '%s\n' "${SYSCTL_OUT}" | awk -F= 'f==0 && /^ActiveState=/{print $2; f=1}')
	SVC_SUB=$(printf '%s\n' "${SYSCTL_OUT}" | awk -F= 'f==0 && /^SubState=/{print $2; f=1}')
fi
BLUETOOTHD_RUNNING=0
if [ -n "${BLUETOOTHD_PIDS}" ] || [ "${SVC_STATE}" = "active" ]; then
	BLUETOOTHD_RUNNING=1
fi
echo "BLUETOOTHD: active=${SVC_STATE:-unknown} sub=${SVC_SUB:-unknown} pids=${BLUETOOTHD_PIDS:-none}"

STAGE="bluetoothctl"
run_btctl() {
	if command -v timeout >/dev/null 2>&1; then
		timeout 5 bluetoothctl "$@" </dev/null 2>&1 || true
	else
		bluetoothctl "$@" </dev/null 2>&1 || true
	fi
}

PAIRED_MACS=""
CONNECTED_A2DP_MACS=""
CONNECTED_NONAUDIO_MACS=""
echo "=== BLUETOOTHCTL_BEGIN ==="
if command -v bluetoothctl >/dev/null 2>&1; then
	BT_SHOW=$(run_btctl show)
	printf '%s\n' "${BT_SHOW}"
	if printf '%s\n' "${BT_SHOW}" | grep -qi "No default controller available"; then
		echo "BTCTL_CONTROLLER: absent"
	else
		BT_PAIRED=$(run_btctl devices Paired)
		BT_CONN=$(run_btctl devices Connected)
		PAIRED_MACS=$(printf '%s\n' "${BT_PAIRED}" | awk '/^Device /{print toupper($2)}' | paste -sd, - || true)
		ALL_CONN_MACS=$(printf '%s\n' "${BT_CONN}" | awk '/^Device /{print toupper($2)}' | awk '!seen[$0]++')
		echo "BTCTL_PAIRED: ${PAIRED_MACS:-none}"
		echo "BTCTL_CONNECTED_RAW: $(printf '%s\n' "${ALL_CONN_MACS}" | paste -sd, - || true)"
		for mac in $(printf '%s\n%s\n' "${BT_PAIRED}" "${BT_CONN}" | awk '/^Device /{print toupper($2)}' | awk '!seen[$0]++'); do
			echo "--- btctl info ${mac} ---"
			PEER_INFO=$(run_btctl info "${mac}")
			printf '%s\n' "${PEER_INFO}"
			if printf '%s\n' "${PEER_INFO}" | grep -qiE '^[[:space:]]*Connected:[[:space:]]*yes'; then
				if printf '%s\n' "${PEER_INFO}" | grep -qiE '^[[:space:]]*UUID:[[:space:]]*(Audio Sink|0000110b)'; then
					CONNECTED_A2DP_MACS="${CONNECTED_A2DP_MACS} ${mac}"
				else
					CONNECTED_NONAUDIO_MACS="${CONNECTED_NONAUDIO_MACS} ${mac}"
				fi
			fi
		done
		CONNECTED_A2DP_MACS="${CONNECTED_A2DP_MACS# }"
		CONNECTED_NONAUDIO_MACS="${CONNECTED_NONAUDIO_MACS# }"
	fi
else
	echo "(bluetoothctl_not_installed)"
fi
echo "BTCTL_CONNECTED_A2DP_SINKS: ${CONNECTED_A2DP_MACS// /,}"
echo "BTCTL_CONNECTED_NON_SINK: ${CONNECTED_NONAUDIO_MACS// /,}"
echo "=== BLUETOOTHCTL_END ==="

STAGE="pipewire"
SPA_BLUEZ="absent"
SPA_BLUEZ_PRESENT=0
for p in /usr/lib/aarch64-linux-gnu/spa-0.2/bluez5/libspa-bluez5.so /usr/lib/*/spa-0.2/bluez5/libspa-bluez5.so; do
	if [ -e "${p}" ]; then
		SPA_BLUEZ="${p}"
		SPA_BLUEZ_PRESENT=1
		break
	fi
done

PW_STATUS_OUT="absent"
PW_ACTIVE=0
BLUEZ_SINKS=""
PW_DEFAULT_SINK="absent"
if [ -S /run/user/1000/pipewire-0 ]; then
	CUR_UID=$(id -u)
	PW_STATUS_RAW=""
	PW_INSPECT=""
	PW_NODES=""
	if command -v wpctl >/dev/null 2>&1; then
		if [ "${CUR_UID}" -eq 1000 ]; then
			PW_STATUS_RAW=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl status 2>/dev/null || true)
			PW_INSPECT=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)
		else
			PW_STATUS_RAW=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl status 2>/dev/null || true)
			PW_INSPECT=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)
		fi
	fi
	if command -v pw-cli >/dev/null 2>&1; then
		if [ "${CUR_UID}" -eq 1000 ]; then
			PW_NODES=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus pw-cli ls Node 2>/dev/null || true)
		else
			PW_NODES=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus pw-cli ls Node 2>/dev/null || true)
		fi
	fi
	if [ -n "${PW_STATUS_RAW}" ] || [ -n "${PW_INSPECT}" ] || [ -n "${PW_NODES}" ]; then
		PW_STATUS_OUT="active"
		PW_ACTIVE=1
	fi
	if [ -n "${PW_INSPECT}" ]; then
		NODE_NAME=$(printf '%s\n' "${PW_INSPECT}" | sed -n 's/.*node\.name = "\([^"]*\)".*/\1/p' | awk 'f==0{print; f=1}')
		NODE_DESC=$(printf '%s\n' "${PW_INSPECT}" | sed -n 's/.*node\.description = "\([^"]*\)".*/\1/p' | awk 'f==0{print; f=1}')
		PW_DEFAULT_SINK="${NODE_NAME:-unknown} (${NODE_DESC:-unknown})"
	fi
	BLUEZ_SINKS_LIST=$(
		{
			printf '%s\n' "${PW_NODES}" | sed -n 's/.*node\.name = "\(\(bluez_output\|bluez_sink\)\.[^"]*\)".*/\1/p'
			if [ -n "${NODE_NAME:-}" ] && [[ "${NODE_NAME}" =~ ^(bluez_output|bluez_sink)\. ]]; then
				printf '%s\n' "${NODE_NAME}"
			fi
		} | awk 'NF && !seen[$0]++' | paste -sd, - || true
	)
	BLUEZ_SINKS="${BLUEZ_SINKS_LIST}"
fi
echo "PW_BLUEZ: spa=${SPA_BLUEZ} pipewire=${PW_STATUS_OUT} default_sink=${PW_DEFAULT_SINK} bluez_sinks=${BLUEZ_SINKS:-none}"

STAGE="classify"
p3s_bt_classify_facts \
	"${BT_KERNEL_OK}" \
	"${RFKILL_BLOCKED}" \
	"${HCI_LIST}" \
	"${BLUETOOTHD_RUNNING}" \
	"${CONNECTED_A2DP_MACS}" \
	"${CONNECTED_NONAUDIO_MACS}" \
	"${SPA_BLUEZ_PRESENT}" \
	"${PW_ACTIVE}" \
	"${BLUEZ_SINKS}"
REMOTE_EOF
)

set +e
BT_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" 2>&1 <<< "${REMOTE_PAYLOAD}")
REMOTE_RC=$?
set -e

{
	echo "### p3s-bt-audio-status run ($(date -u +%Y-%m-%dT%H%M%SZ))"
	echo "TARGET=${SSH_TARGET}"
	printf '%s\n' "${BT_OUT}"
	if [ "${REMOTE_RC}" -ne 0 ] && ! grep -q '^BT_AUDIO_ERR ' <<< "${BT_OUT}"; then
		echo "BT_AUDIO_ERR stage=remote_exec rc=${REMOTE_RC}"
	fi
} > "${LOG_FILE}"

cat "${LOG_FILE}"

if [ "${REMOTE_RC}" -ne 0 ]; then
	ERR_STAGE=$(sed -n 's/^BT_AUDIO_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "BT_AUDIO_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

MARKER_COUNT=$(grep -c '^BT_AUDIO_RESULT=' <<< "${BT_OUT}" || true)
if [ "${MARKER_COUNT}" -eq 0 ]; then
	echo "BT_AUDIO_ERR stage=result_marker reason=missing_marker" >> "${LOG_FILE}"
	echo "BT_AUDIO_FAIL stage=result_marker reason=missing_marker log=${LOG_FILE}" >&2
	exit 1
fi
if [ "${MARKER_COUNT}" -gt 1 ]; then
	echo "BT_AUDIO_ERR stage=result_marker reason=duplicate_marker count=${MARKER_COUNT}" >> "${LOG_FILE}"
	echo "BT_AUDIO_FAIL stage=result_marker reason=duplicate_marker count=${MARKER_COUNT} log=${LOG_FILE}" >&2
	exit 1
fi

RESULT_LINE=$(grep '^BT_AUDIO_RESULT=' <<< "${BT_OUT}")
if ! [[ "${RESULT_LINE}" =~ ^BT_AUDIO_RESULT=(READY|NO_HW|FAIL)([[:space:]].*)?$ ]]; then
	echo "BT_AUDIO_ERR stage=result_marker reason=malformed_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
	echo "BT_AUDIO_FAIL stage=result_marker reason=malformed_marker log=${LOG_FILE}" >&2
	exit 1
fi
RESULT_KIND="${BASH_REMATCH[1]}"
RESULT_STAGE=$(sed -n 's/.*[[:space:]]stage=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)
RESULT_REASON=$(sed -n 's/.*[[:space:]]reason=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)

case "${RESULT_KIND}" in
READY)
	if [ -z "${RESULT_REASON}" ] || ! grep -q ' matched=' <<< "${RESULT_LINE}"; then
		echo "BT_AUDIO_ERR stage=result_marker reason=malformed_ready_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
		echo "BT_AUDIO_FAIL stage=result_marker reason=malformed_ready_marker log=${LOG_FILE}" >&2
		exit 1
	fi
	echo "BT_AUDIO_READY reason=${RESULT_REASON} log=${LOG_FILE}"
	exit 0
	;;
NO_HW)
	if [ -z "${RESULT_REASON}" ]; then
		echo "BT_AUDIO_ERR stage=result_marker reason=malformed_no_hw_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
		echo "BT_AUDIO_FAIL stage=result_marker reason=malformed_no_hw_marker log=${LOG_FILE}" >&2
		exit 1
	fi
	echo "BT_AUDIO_NO_HW reason=${RESULT_REASON} log=${LOG_FILE}"
	exit 0
	;;
FAIL)
	echo "BT_AUDIO_FAIL stage=${RESULT_STAGE:-classify} reason=${RESULT_REASON:-failed} log=${LOG_FILE}" >&2
	exit 1
	;;
esac
