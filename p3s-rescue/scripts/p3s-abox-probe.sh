#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-abox-probe.sh — Safely copy and run p3s_abox_probe.ko on mb011 (#60).
# Defaults to --dry-run (host pre-flight only, zero SSH). Only executes on the
# target device when explicitly called with --run.
#
# Usage:
#   p3s-rescue/scripts/p3s-abox-probe.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run            Validate local .ko & print plan without SSH (default)
#   --run                Upload .ko via SSH, run insmod (-ENODEV), capture dmesg
#   --host [USER@]HOST   Target SSH host (default: 192.168.178.155)
#   --user USER          SSH user if target omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --ko PATH            Path to p3s_abox_probe.ko
#   --log FILE           Write captured execution log to FILE
#   --probe-s2mpu-rw     Pass probe_s2mpu_rw=1 (reversible RW + NO_ACCESS grant)
#   --probe-el2-log       Pass probe_el2_log=1 (bounded single-page 0xC6000043 read, <=24 lines; may affect EL2 log/cursor)
#   --probe-el2-log-full  Pass probe_el2_log_full=1 (bounded best-effort 0xC6000043 snapshot; may affect EL2 log/cursor; incomplete)
#   -h, --help            Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK or PROBE_PASS (dmesg contains probe completion, lsmod clean)
#   1 = SHA-256 mismatch, missing .ko, SSH error, vermagic mismatch, or probe error
#   2 = invalid CLI usage

set -euo pipefail

# shellcheck source=p3s-data-root.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/p3s-data-root.sh"

DEFAULT_KO="$(p3s_mb011_path "build/audio60-logs/abox-probe/p3s_abox_probe.ko")"
KO_PATH="${P3S_ABOX_PROBE_KO:-${DEFAULT_KO}}"
TARGET_ARG="${P3S_SSH_HOST:-192.168.178.155}"
TARGET_SET=0
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
MODE="dry-run"
PROBE_S2MPU_RW=0
PROBE_EL2_LOG=0
PROBE_EL2_LOG_FULL=0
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
	--dry-run)        MODE="dry-run"; shift ;;
	--run)            MODE="run"; shift ;;
	--host)           require_arg $# "$1"; TARGET_ARG="$2"; TARGET_SET=1; shift 2 ;;
	--user)           require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)           require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)       require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts)    require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--ko)             require_arg $# "$1"; KO_PATH="$2"; shift 2 ;;
	--log)            require_arg $# "$1"; LOG_FILE="$2"; shift 2 ;;
	--probe-s2mpu-rw)     PROBE_S2MPU_RW=1; shift ;;
	--probe-el2-log)      PROBE_EL2_LOG=1; shift ;;
	--probe-el2-log-full) PROBE_EL2_LOG_FULL=1; shift ;;
	-h|--help)            usage; exit 0 ;;
	--)               shift; break ;;
	-*)               echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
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

if [ ! -f "${KO_PATH}" ] || [ ! -r "${KO_PATH}" ] || [ ! -s "${KO_PATH}" ]; then
	echo "ERROR: unreadable or missing kernel module: ${KO_PATH}" >&2
	exit 1
fi

KO_DIR=$(cd -- "$(dirname -- "${KO_PATH}")" && pwd)
KO_BASE=$(basename -- "${KO_PATH}")
KO_SHA=$(sha256sum "${KO_PATH}" | awk '{print $1}')

if [ -f "${KO_DIR}/SHA256SUMS" ]; then
	EXPECTED_SHA=$(awk -v f="${KO_BASE}" '$2 == f || $2 == ("./" f) { print $1; exit }' "${KO_DIR}/SHA256SUMS")
	if [ -z "${EXPECTED_SHA}" ]; then
		echo "ERROR: ${KO_BASE} missing from ${KO_DIR}/SHA256SUMS" >&2
		exit 1
	fi
	if [ "${EXPECTED_SHA}" != "${KO_SHA}" ]; then
		echo "ERROR: SHA-256 mismatch for ${KO_PATH} (expected ${EXPECTED_SHA}, got ${KO_SHA})" >&2
		exit 1
	fi
fi

if [[ "${TARGET_ARG}" == *@* ]]; then
	SSH_TARGET="${TARGET_ARG}"
else
	SSH_TARGET="${SSH_USER}@${TARGET_ARG}"
fi

INS_ARGS="probe_s2mpu_rw=${PROBE_S2MPU_RW} probe_el2_log=${PROBE_EL2_LOG} probe_el2_log_full=${PROBE_EL2_LOG_FULL}"

if [ -z "${LOG_FILE}" ]; then
	LOG_FILE="${KO_DIR}/run-$(date -u +%Y%m%dT%H%M%SZ).log"
fi

if [ "${MODE}" = "dry-run" ]; then
	echo "PLAN: upload ${KO_PATH} (sha256=${KO_SHA}) -> ${SSH_TARGET}:/tmp/${KO_BASE}"
	echo "PLAN: sudo -n insmod /tmp/${KO_BASE} ${INS_ARGS} (expect -ENODEV; capture dmesg delta; rmmod not needed)"
	echo "PLAN: write log to ${LOG_FILE}"
	echo "DRY_RUN_OK ko=${KO_PATH} sha256=${KO_SHA} target=${SSH_TARGET}"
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

REMOTE_KO="/tmp/p3s_abox_probe.$$.ko"
mkdir -p "$(dirname -- "${LOG_FILE}")"

set +e
UPLOAD_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" \
	"rm -f '${REMOTE_KO}' && cat > '${REMOTE_KO}' && chmod 0644 '${REMOTE_KO}'" \
	< "${KO_PATH}" 2>&1)
UPLOAD_RC=$?
set -e
if [ "${UPLOAD_RC}" -ne 0 ]; then
	{
		echo "### p3s-abox-probe run ($(date -u +%Y-%m-%dT%H%M%SZ))"
		echo "KO=${KO_PATH}"
		echo "SHA256=${KO_SHA}"
		echo "TARGET=${SSH_TARGET}"
		[ -n "${UPLOAD_OUT}" ] && printf '%s\n' "${UPLOAD_OUT}"
		echo "PROBE_ERR stage=upload rc=${UPLOAD_RC}"
	} > "${LOG_FILE}"
	cat "${LOG_FILE}" >&2
	echo "PROBE_FAIL stage=upload target=${SSH_TARGET} log=${LOG_FILE}" >&2
	exit 1
fi

set +e
PROBE_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s -- '${REMOTE_KO}' '${PROBE_S2MPU_RW}' '${PROBE_EL2_LOG}' '${PROBE_EL2_LOG_FULL}'" 2>&1 <<'REMOTE_EOF'
set -euo pipefail
export PATH="${PATH}:/sbin:/usr/sbin"
REMOTE_KO="$1"
RW_PARAM="$2"
EL2_LOG_PARAM="$3"
EL2_LOG_FULL_PARAM="$4"
STAGE="init"

cleanup() {
	rm -f "${REMOTE_KO}"
}
on_err() {
	local rc=$?
	echo "PROBE_ERR stage=${STAGE} rc=${rc}"
}
trap cleanup EXIT
trap on_err ERR

STAGE="lsmod_check"
LOADED_BEFORE=$({ lsmod 2>/dev/null || cat /proc/modules 2>/dev/null || true; } | awk '$1 == "p3s_abox_probe" { print $1 }')
if [ -n "${LOADED_BEFORE}" ]; then
	echo "PROBE_ERR stage=${STAGE} rc=1: p3s_abox_probe already loaded in lsmod"
	exit 1
fi

STAGE="sudo_check"
if ! sudo -n true >/dev/null 2>&1; then
	echo "PROBE_ERR stage=${STAGE} rc=1: sudo -n unavailable"
	exit 1
fi

STAGE="meta_before"
KERNEL_REL=$(uname -r)
BOOT_BEFORE=$(cat /proc/sys/kernel/random/boot_id)
PSTORE_BEFORE=$({ sudo -n find /sys/fs/pstore -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')

STAGE="dmesg_before"
DMESG_LINES_BEFORE=$(sudo -n dmesg | wc -l | tr -d '[:space:]')

echo "META: kernel=${KERNEL_REL} boot_before=${BOOT_BEFORE} pstore_before=${PSTORE_BEFORE}"
echo "CMD: sudo -n insmod ${REMOTE_KO} probe_s2mpu_rw=${RW_PARAM} probe_el2_log=${EL2_LOG_PARAM} probe_el2_log_full=${EL2_LOG_FULL_PARAM}"

STAGE="insmod"
set +e
INS_MSG=$(sudo -n insmod "${REMOTE_KO}" "probe_s2mpu_rw=${RW_PARAM}" "probe_el2_log=${EL2_LOG_PARAM}" "probe_el2_log_full=${EL2_LOG_FULL_PARAM}" 2>&1)
INS_RC=$?
set -e

STAGE="meta_after"
BOOT_AFTER=$(cat /proc/sys/kernel/random/boot_id)
PSTORE_AFTER=$({ sudo -n find /sys/fs/pstore -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')
STILL_LOADED=$({ lsmod 2>/dev/null || cat /proc/modules 2>/dev/null || true; } | awk '$1 == "p3s_abox_probe" { print $1 }')

STAGE="dmesg_after"
DMESG_DELTA=$(sudo -n dmesg | tail -n +"$((DMESG_LINES_BEFORE + 1))")

echo "INSMOD: rc=${INS_RC} msg=${INS_MSG}"
echo "META_AFTER: boot_after=${BOOT_AFTER} pstore_after=${PSTORE_AFTER} loaded=${STILL_LOADED:-none}"
echo "=== DMESG_DELTA_BEGIN ==="
printf '%s\n' "${DMESG_DELTA}"
echo "=== DMESG_DELTA_END ==="

STAGE="verify"
if [ -n "${STILL_LOADED}" ]; then
	sudo -n rmmod p3s_abox_probe >/dev/null 2>&1 || true
	echo "PROBE_ERR stage=${STAGE} rc=1: module stayed loaded unexpectedly"
	exit 1
fi
if [ "${INS_RC}" -eq 0 ]; then
	echo "PROBE_ERR stage=${STAGE} rc=1: expected insmod to return -ENODEV, got rc=0"
	exit 1
fi
if ! grep -q 'p3s_abox_probe: start (' <<< "${DMESG_DELTA}"; then
	echo "PROBE_ERR stage=${STAGE} rc=1: missing start marker in dmesg delta (possible dmesg ring wrap)"
	exit 1
fi
if ! grep -q 'p3s_abox_probe: done (returning -ENODEV' <<< "${DMESG_DELTA}"; then
	echo "PROBE_ERR stage=${STAGE} rc=1: missing completion marker in dmesg delta"
	exit 1
fi
if [ "${BOOT_BEFORE}" != "${BOOT_AFTER}" ]; then
	echo "PROBE_ERR stage=${STAGE} rc=1: boot_id changed across insmod"
	exit 1
fi
if [ "${PSTORE_AFTER}" -ne "${PSTORE_BEFORE}" ]; then
	echo "PROBE_ERR stage=${STAGE} rc=1: new pstore files created"
	exit 1
fi
REMOTE_EOF
)
REMOTE_RC=$?
set -e

{
	echo "### p3s-abox-probe run ($(date -u +%Y-%m-%dT%H%M%SZ))"
	echo "KO=${KO_PATH}"
	echo "SHA256=${KO_SHA}"
	echo "TARGET=${SSH_TARGET}"
	printf '%s\n' "${PROBE_OUT}"
	if [ "${REMOTE_RC}" -ne 0 ] && ! grep -q '^PROBE_ERR ' <<< "${PROBE_OUT}"; then
		echo "PROBE_ERR stage=remote_exec rc=${REMOTE_RC}"
	fi
} > "${LOG_FILE}"

cat "${LOG_FILE}"

if [ "${REMOTE_RC}" -ne 0 ]; then
	ERR_STAGE=$(sed -n 's/^PROBE_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "PROBE_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

EL2_SUMMARY_LINE=$(grep -E 'p3s_abox_probe: hvc get_el2_log_(single|full): summary ' "${LOG_FILE}" | tail -n 1 || true)
if [ "${PROBE_EL2_LOG}" -eq 1 ] || [ "${PROBE_EL2_LOG_FULL}" -eq 1 ]; then
	if [ -z "${EL2_SUMMARY_LINE}" ]; then
		echo "PROBE_FAIL stage=el2_log_summary reason=missing_summary_in_dmesg log=${LOG_FILE}" >&2
		exit 1
	fi
fi
if [ -n "${EL2_SUMMARY_LINE}" ]; then
	EL2_FIELDS="${EL2_SUMMARY_LINE#*summary }"
	CAPTURE_STATUS="EL2_LOG_CAPTURE: status=incomplete ${EL2_FIELDS}"
	printf '%s\n' "${CAPTURE_STATUS}" | tee -a "${LOG_FILE}"
fi

echo "PROBE_PASS log=${LOG_FILE}"
exit 0
