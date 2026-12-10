#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-usb-audio-status.sh — Read-only host SSH check for USB-C audio readiness
# and active ALSA/PipeWire state on mb011 (#60).
# Defaults to --dry-run (zero SSH, no writes, never starts services). Only
# queries the device when explicitly called with --run.
#
# Usage:
#   p3s-rescue/scripts/p3s-usb-audio-status.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run            Validate local options & print plan without SSH (default)
#   --run                Run read-only USB audio/Type-C/ALSA/PipeWire check via SSH
#   --host [USER@]HOST   Target SSH host (default: 192.168.178.155)
#   --user USER          SSH user if target omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --log FILE           Write captured output to FILE
#   -h, --help           Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK, USB_AUDIO_READY (ALSA USB card present), or
#       USB_AUDIO_NO_HW (snd-usb-audio ready, no USB DAC attached)
#   1 = SSH error, remote stage failure, or snd-usb-audio missing (USB_AUDIO_FAIL)
#   2 = invalid CLI usage

set -euo pipefail

DEFAULT_LOG_DIR="/home/gregor/phone-second-life-data/mb011/build/audio60-logs/usb-audio"
LOG_DIR="${P3S_USB_AUDIO_LOG_DIR:-${DEFAULT_LOG_DIR}}"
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
	echo "PLAN: read-only SSH check on ${SSH_TARGET} (snd-usb-audio driver/config, lsusb, max77705-typec roles, /proc/asound/cards, UID 1000 PipeWire/WirePlumber default sink)"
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
USB_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" 2>&1 <<'REMOTE_EOF'
set -euo pipefail
export PATH="${PATH}:/sbin:/usr/sbin"
STAGE="init"

on_err() {
	local rc=$?
	echo "USB_AUDIO_ERR stage=${STAGE} rc=${rc}"
}
trap on_err ERR

STAGE="meta"
KERNEL_REL=$(uname -r)
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
echo "META: kernel=${KERNEL_REL} boot_id=${BOOT_ID}"

STAGE="snd_usb_audio"
DRV_PRESENT="no"
if [ -d /sys/bus/usb/drivers/snd-usb-audio ]; then
	DRV_PRESENT="yes"
fi
CFG_VAL="unknown"
if [ -r /proc/config.gz ]; then
	CFG_LINE=$({ zcat /proc/config.gz 2>/dev/null || true; } | awk -F= 'found==0 && /^CONFIG_SND_USB_AUDIO=/{print $2; found=1}')
	if [ -n "${CFG_LINE}" ]; then
		CFG_VAL="${CFG_LINE}"
	else
		CFG_VAL="unset"
	fi
fi

DMESG_ERR=0
DMESG_RAW=$(sudo -n dmesg 2>&1) || DMESG_ERR=$?
if [ "${DMESG_ERR}" -ne 0 ]; then
	printf '%s\n' "${DMESG_RAW}"
	echo "USB_AUDIO_ERR stage=${STAGE} rc=${DMESG_ERR}: sudo -n dmesg failed"
	exit 1
fi
DMESG_USB=$(printf '%s\n' "${DMESG_RAW}" | awk 'BEGIN{IGNORECASE=1} /snd-usb-audio|max77705-typec/' || true)
echo "SND_USB_AUDIO: driver=${DRV_PRESENT} config=${CFG_VAL}"
echo "=== DMESG_USB_AUDIO_BEGIN ==="
if [ -n "${DMESG_USB}" ]; then
	printf '%s\n' "${DMESG_USB}"
else
	echo "(none)"
fi
echo "=== DMESG_USB_AUDIO_END ==="

STAGE="lsusb"
echo "=== LSUSB_BEGIN ==="
if command -v lsusb >/dev/null 2>&1; then
	lsusb 2>/dev/null || true
else
	echo "(lsusb_not_installed)"
fi
echo "=== LSUSB_END ==="

STAGE="typec"
TYPEC_DRV="unbound"
if [ -L /sys/bus/i2c/devices/1-0066/driver ]; then
	TYPEC_DRV_PATH=$(readlink -f /sys/bus/i2c/devices/1-0066/driver 2>/dev/null || true)
	if [ -n "${TYPEC_DRV_PATH}" ]; then
		TYPEC_DRV=$(basename "${TYPEC_DRV_PATH}")
	fi
fi
DATA_ROLE=$({ cat /sys/class/typec/port0/data_role 2>/dev/null || echo "n/a"; } | tr -d '\n')
POWER_ROLE=$({ cat /sys/class/typec/port0/power_role 2>/dev/null || echo "n/a"; } | tr -d '\n')
USB_ROLE=$({ cat /sys/class/usb_role/10e00000.usb-role-switch/role 2>/dev/null || echo "n/a"; } | tr -d '\n')
echo "TYPEC: drv=${TYPEC_DRV} data_role=${DATA_ROLE} power_role=${POWER_ROLE} usb_role=${USB_ROLE}"

STAGE="alsa_cards"
echo "=== ASOUND_CARDS_BEGIN ==="
CARDS_OUT=$(cat /proc/asound/cards 2>/dev/null || true)
if [ -n "${CARDS_OUT}" ]; then
	printf '%s\n' "${CARDS_OUT}"
else
	echo "(absent)"
fi
echo "=== ASOUND_CARDS_END ==="
ACTIVE_CARDS=$(printf '%s\n' "${CARDS_OUT}" | awk '/^[[:space:]]*[0-9]+[[:space:]]+\[/{print $1}' | paste -sd, - || true)

STAGE="pipewire"
PW_SINK="absent"
PW_DEFAULT_NAME="none"
if [ -S /run/user/1000/pipewire-0 ] && command -v wpctl >/dev/null 2>&1; then
	CUR_UID=$(id -u)
	if [ "${CUR_UID}" -eq 1000 ]; then
		PW_STATUS=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl status 2>/dev/null || true)
		PW_INSPECT=$(XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)
	else
		PW_STATUS=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl status 2>/dev/null || true)
		PW_INSPECT=$(sudo -n -u rescue env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)
	fi
	if [ -n "${PW_INSPECT}" ]; then
		NODE_NAME=$(printf '%s\n' "${PW_INSPECT}" | sed -n 's/.*node\.name = "\([^"]*\)".*/\1/p' | awk 'found==0{print; found=1}')
		NODE_DESC=$(printf '%s\n' "${PW_INSPECT}" | sed -n 's/.*node\.description = "\([^"]*\)".*/\1/p' | awk 'found==0{print; found=1}')
		[ -n "${NODE_NAME}" ] && PW_DEFAULT_NAME="${NODE_NAME}"
		PW_SINK="${PW_DEFAULT_NAME} (${NODE_DESC:-unknown})"
	elif [ -n "${PW_STATUS}" ]; then
		SINK_LINE=$(printf '%s\n' "${PW_STATUS}" | awk '/Sinks:/,/Sources:/ { if (found==0 && $0 ~ /\*/) { sub(/^[[:space:]│*]+/, "", $0); print; found=1 } }' || true)
		[ -n "${SINK_LINE}" ] && PW_SINK="${SINK_LINE}"
	fi
fi
echo "PW_DEFAULT_SINK: ${PW_SINK}"

STAGE="verify"
if [ "${DRV_PRESENT}" != "yes" ] && [ "${CFG_VAL}" != "y" ]; then
	echo "USB_AUDIO_ERR stage=${STAGE} rc=1: snd-usb-audio missing (driver=${DRV_PRESENT} config=${CFG_VAL})"
	exit 1
fi

if [ -n "${ACTIVE_CARDS}" ]; then
	echo "USB_AUDIO_RESULT=READY cards=${ACTIVE_CARDS} sink=${PW_DEFAULT_NAME}"
else
	echo "USB_AUDIO_RESULT=NO_HW cards=none sink=${PW_DEFAULT_NAME}"
fi
REMOTE_EOF
)
REMOTE_RC=$?
set -e

{
	echo "### p3s-usb-audio-status run ($(date -u +%Y-%m-%dT%H%M%SZ))"
	echo "TARGET=${SSH_TARGET}"
	printf '%s\n' "${USB_OUT}"
	if [ "${REMOTE_RC}" -ne 0 ] && ! grep -q '^USB_AUDIO_ERR ' <<< "${USB_OUT}"; then
		echo "USB_AUDIO_ERR stage=remote_exec rc=${REMOTE_RC}"
	fi
} > "${LOG_FILE}"

cat "${LOG_FILE}"

if [ "${REMOTE_RC}" -ne 0 ]; then
	ERR_STAGE=$(sed -n 's/^USB_AUDIO_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "USB_AUDIO_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

RESULT_KIND=$(sed -n 's/^USB_AUDIO_RESULT=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
if [ "${RESULT_KIND}" = "READY" ]; then
	echo "USB_AUDIO_READY log=${LOG_FILE}"
	exit 0
fi

echo "USB_AUDIO_NO_HW log=${LOG_FILE}"
exit 0
