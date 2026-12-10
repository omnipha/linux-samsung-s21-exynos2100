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
#   0 = DRY_RUN_OK, BT_AUDIO_READY (controller + bluetoothd + connected peer/sink),
#       or BT_AUDIO_NO_HW (BT stack unblocked, no controller or no connected sink)
#   1 = SSH error, remote stage failure, missing BT support, or rfkill blocked (BT_AUDIO_FAIL)
#   2 = invalid CLI usage

set -euo pipefail

DEFAULT_LOG_DIR="/home/gregor/phone-second-life-data/mb011/build/audio60-logs/bt-audio"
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
	sed -n '2,28p' "$0"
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
	echo "PLAN: read-only SSH check on ${SSH_TARGET} (CONFIG_BT/modules, rfkill, bluetoothd, bluetoothctl show/devices/info, PipeWire bluez5 module & sinks as UID 1000)"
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

set +e
BT_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" 2>&1 <<'REMOTE_EOF'
set -euo pipefail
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
CONNECTED_MACS=""
echo "=== BLUETOOTHCTL_BEGIN ==="
if command -v bluetoothctl >/dev/null 2>&1; then
	BT_SHOW=$(run_btctl show)
	printf '%s\n' "${BT_SHOW}"
	if printf '%s\n' "${BT_SHOW}" | grep -qi "No default controller available"; then
		echo "BTCTL_CONTROLLER: absent"
	else
		BT_PAIRED=$(run_btctl devices Paired)
		BT_CONN=$(run_btctl devices Connected)
		PAIRED_MACS=$(printf '%s\n' "${BT_PAIRED}" | awk '/^Device /{print $2}' | paste -sd, - || true)
		CONNECTED_MACS=$(printf '%s\n' "${BT_CONN}" | awk '/^Device /{print $2}' | paste -sd, - || true)
		echo "BTCTL_PAIRED: ${PAIRED_MACS:-none}"
		echo "BTCTL_CONNECTED: ${CONNECTED_MACS:-none}"
		for mac in $(printf '%s\n%s\n' "${BT_PAIRED}" "${BT_CONN}" | awk '/^Device /{print $2}' | awk '!seen[$0]++'); do
			echo "--- btctl info ${mac} ---"
			run_btctl info "${mac}"
		done
	fi
else
	echo "(bluetoothctl_not_installed)"
fi
echo "=== BLUETOOTHCTL_END ==="

STAGE="pipewire"
SPA_BLUEZ="absent"
for p in /usr/lib/aarch64-linux-gnu/spa-0.2/bluez5/libspa-bluez5.so /usr/lib/*/spa-0.2/bluez5/libspa-bluez5.so; do
	if [ -e "${p}" ]; then
		SPA_BLUEZ="${p}"
		break
	fi
done

PW_STATUS_OUT="absent"
BLUEZ_SINKS=""
PW_DEFAULT_SINK="absent"
if [ -S /run/user/1000/pipewire-0 ] && command -v wpctl >/dev/null 2>&1; then
	CUR_UID=$(id -u)
	if [ "${CUR_UID}" -eq 1000 ]; then
		PW_STATUS_RAW=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl status 2>/dev/null || true)
		PW_INSPECT=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)
	else
		PW_STATUS_RAW=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl status 2>/dev/null || true)
		PW_INSPECT=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)
	fi
	if [ -n "${PW_INSPECT}" ]; then
		NODE_NAME=$(printf '%s\n' "${PW_INSPECT}" | sed -n 's/.*node\.name = "\([^"]*\)".*/\1/p' | awk 'f==0{print; f=1}')
		NODE_DESC=$(printf '%s\n' "${PW_INSPECT}" | sed -n 's/.*node\.description = "\([^"]*\)".*/\1/p' | awk 'f==0{print; f=1}')
		PW_DEFAULT_SINK="${NODE_NAME:-unknown} (${NODE_DESC:-unknown})"
	fi
	if [ -n "${PW_STATUS_RAW}" ]; then
		PW_STATUS_OUT="active"
	fi
	if command -v pw-cli >/dev/null 2>&1; then
		if [ "${CUR_UID}" -eq 1000 ]; then
			PW_NODES=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus pw-cli ls Node 2>/dev/null || true)
		else
			PW_NODES=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus pw-cli ls Node 2>/dev/null || true)
		fi
		BLUEZ_SINKS=$(printf '%s\n' "${PW_NODES}" | sed -n 's/.*node\.name = "\(\(bluez_output\|bluez_sink\)\.[^"]*\)".*/\1/p' | paste -sd, - || true)
	fi
	if [ -z "${BLUEZ_SINKS}" ] && [[ "${PW_DEFAULT_SINK}" == bluez_* ]]; then
		BLUEZ_SINKS="${PW_DEFAULT_SINK%% *}"
	fi
fi
echo "PW_BLUEZ: spa=${SPA_BLUEZ} pipewire=${PW_STATUS_OUT} default_sink=${PW_DEFAULT_SINK} bluez_sinks=${BLUEZ_SINKS:-none}"

STAGE="verify"
if [ "${BT_KERNEL_OK}" -ne 1 ]; then
	echo "BT_AUDIO_ERR stage=${STAGE} rc=1: Bluetooth kernel support missing (CONFIG_BT=${CFG_BT})"
	exit 1
fi
if [ "${RFKILL_BLOCKED}" -ne 0 ]; then
	echo "BT_AUDIO_ERR stage=rfkill rc=1: Bluetooth rfkill soft/hard blocked"
	exit 1
fi

if [ -z "${HCI_LIST}" ]; then
	echo "BT_AUDIO_RESULT=NO_HW reason=no_controller hci=none"
elif [ "${BLUETOOTHD_RUNNING}" -eq 1 ] && { [ -n "${CONNECTED_MACS}" ] || [ -n "${BLUEZ_SINKS}" ]; }; then
	echo "BT_AUDIO_RESULT=READY hci=${HCI_LIST} connected=${CONNECTED_MACS:-none} sinks=${BLUEZ_SINKS:-none}"
else
	echo "BT_AUDIO_RESULT=NO_HW reason=no_connected_sink hci=${HCI_LIST} bluetoothd=${BLUETOOTHD_RUNNING}"
fi
REMOTE_EOF
)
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

RESULT_KIND=$(sed -n 's/^BT_AUDIO_RESULT=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
if [ "${RESULT_KIND}" = "READY" ]; then
	echo "BT_AUDIO_READY log=${LOG_FILE}"
	exit 0
fi

echo "BT_AUDIO_NO_HW log=${LOG_FILE}"
exit 0
