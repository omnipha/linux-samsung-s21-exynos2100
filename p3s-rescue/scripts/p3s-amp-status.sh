#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-amp-status.sh — Read-only host SSH check for p3s CS35L40 speaker amps
# on i2c-3 (HSI2C_19, 3-0040 and 3-0041) (#60).
# Defaults to --dry-run (zero SSH, no writes). Only queries the device when
# explicitly called with --run.
#
# Usage:
#   p3s-rescue/scripts/p3s-amp-status.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run            Validate local options & print plan without SSH (default)
#   --run                Run read-only amp/regmap/ALSA inspection via SSH
#   --host [USER@]HOST   Target SSH host (default: 192.168.178.155)
#   --user USER          SSH user if target omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --log FILE           Write captured output to FILE
#   -h, --help           Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK or AMP_PASS (3-0040 & 3-0041 bound to cs35l41)
#   1 = SSH error, stage failure, or one/both amps missing/unbound (AMP_FAIL)
#   2 = invalid CLI usage

set -euo pipefail

DEFAULT_LOG_DIR="/home/gregor/phone-second-life-data/mb011/build/audio60-logs/amp-status"
LOG_DIR="${P3S_AMP_STATUS_LOG_DIR:-${DEFAULT_LOG_DIR}}"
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
	sed -n '2,27p' "$0"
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
	echo "PLAN: read-only SSH check on ${SSH_TARGET} (3-0040/3-0041 bind/driver, dmesg cs35l41, regmap/*/registers via sudo -n if present, /proc/asound/cards)"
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
AMP_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" 2>&1 <<'REMOTE_EOF'
set -euo pipefail
export PATH="${PATH}:/sbin:/usr/sbin"
STAGE="init"

on_err() {
	local rc=$?
	echo "AMP_ERR stage=${STAGE} rc=${rc}"
}
trap on_err ERR

STAGE="sudo_check"
if ! sudo -n true >/dev/null 2>&1; then
	echo "AMP_ERR stage=${STAGE} rc=1: sudo -n unavailable"
	exit 1
fi

STAGE="meta"
KERNEL_REL=$(uname -r)
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
echo "META: kernel=${KERNEL_REL} boot_id=${BOOT_ID}"

STAGE="i2c_bind"
BOUND_40=""
BOUND_41=""
for dev in 3-0040 3-0041; do
	DEV_PATH="/sys/bus/i2c/devices/${dev}"
	DEV_NAME="missing"
	DRV_NAME="unbound"
	if [ -d "${DEV_PATH}" ]; then
		DEV_NAME=$({ cat "${DEV_PATH}/name" 2>/dev/null || echo "unknown"; } | tr -d '[:space:]')
		if [ -L "${DEV_PATH}/driver" ]; then
			DRV_PATH=$(readlink -f "${DEV_PATH}/driver" 2>/dev/null || true)
			if [ -n "${DRV_PATH}" ]; then
				DRV_NAME=$(basename "${DRV_PATH}")
			fi
		fi
	fi
	echo "AMP_DEV ${dev}: name=${DEV_NAME} driver=${DRV_NAME}"
	if [ "${dev}" = "3-0040" ]; then
		BOUND_40="${DRV_NAME}"
	else
		BOUND_41="${DRV_NAME}"
	fi
done

STAGE="dmesg_cs35l41"
DMESG_AMP=$({ sudo -n dmesg || true; } | awk 'BEGIN{IGNORECASE=1} /cs35l4[01]|11f10000\.i2c|3-004[01]/')
echo "=== DMESG_CS35L41_BEGIN ==="
if [ -n "${DMESG_AMP}" ]; then
	printf '%s\n' "${DMESG_AMP}"
else
	echo "(none)"
fi
echo "=== DMESG_CS35L41_END ==="

# Confirm sudo -n dmesg itself succeeded (awk above masks pipeline rc via || true)
DMESG_CHECK_RC=0
sudo -n dmesg >/dev/null || DMESG_CHECK_RC=$?
if [ "${DMESG_CHECK_RC}" -ne 0 ]; then
	echo "AMP_ERR stage=${STAGE} rc=${DMESG_CHECK_RC}: sudo -n dmesg failed"
	exit 1
fi

STAGE="regmap_debugfs"
for dev in 3-0040 3-0041; do
	REG_FILE="/sys/kernel/debug/regmap/${dev}/registers"
	echo "=== REGMAP_${dev}_BEGIN ==="
	REGS_OUT=""
	if sudo -n test -r "${REG_FILE}" >/dev/null 2>&1; then
		REGS_OUT=$(sudo -n cat "${REG_FILE}" 2>/dev/null || true)
	fi
	if [ -n "${REGS_OUT}" ]; then
		printf '%s\n' "${REGS_OUT}"
	else
		echo "absent_or_unreadable"
	fi
	echo "=== REGMAP_${dev}_END ==="
done

STAGE="alsa_cards"
echo "=== ASOUND_CARDS_BEGIN ==="
CARDS_OUT=$(cat /proc/asound/cards 2>/dev/null || true)
if [ -n "${CARDS_OUT}" ]; then
	printf '%s\n' "${CARDS_OUT}"
else
	echo "(absent)"
fi
echo "=== ASOUND_CARDS_END ==="

STAGE="verify"
if [ "${BOUND_40}" != "cs35l41" ] || [ "${BOUND_41}" != "cs35l41" ]; then
	echo "AMP_ERR stage=${STAGE} rc=1: expected cs35l41 driver on 3-0040 (${BOUND_40}) and 3-0041 (${BOUND_41})"
	exit 1
fi
REMOTE_EOF
)
REMOTE_RC=$?
set -e

{
	echo "### p3s-amp-status run ($(date -u +%Y-%m-%dT%H%M%SZ))"
	echo "TARGET=${SSH_TARGET}"
	printf '%s\n' "${AMP_OUT}"
	if [ "${REMOTE_RC}" -ne 0 ] && ! grep -q '^AMP_ERR ' <<< "${AMP_OUT}"; then
		echo "AMP_ERR stage=remote_exec rc=${REMOTE_RC}"
	fi
} > "${LOG_FILE}"

cat "${LOG_FILE}"

if [ "${REMOTE_RC}" -ne 0 ]; then
	ERR_STAGE=$(sed -n 's/^AMP_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "AMP_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

echo "AMP_PASS log=${LOG_FILE}"
exit 0
