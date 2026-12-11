#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-calliope-spike.sh — Safely upload and run ephemeral p3s_calliope_spike.ko
# on mb011 (#60, audit §29 rank 1 / §32).
#
# Defaults to --dry-run (host pre-flight only, zero SSH). When run with --run
# and no --do-* flags, invokes `insmod` with NO module params so bare insmod
# only prints the plan and returns -ENODEV.
#
# Usage:
#   p3s-rescue/scripts/p3s-calliope-spike.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run            Validate local .ko & print plan without SSH (default)
#   --run                Upload .ko via SSH, run insmod (-ENODEV), capture dmesg
#   --host [USER@]HOST   Target SSH host (default: 192.168.178.155)
#   --user USER          SSH user if target omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --ko PATH            Path to p3s_calliope_spike.ko
#   --log FILE           Write captured execution log to FILE
#   --do-pd-restore      Pass do_pd_restore=1 (HVC 0xC6000108; skips NOT_AVAILABLE unless --pd-id N)
#   --pd-id N            Pass pd_id_set=1 pd_id=N (numeric; requires --do-pd-restore; 0 allowed)
#   --do-sram-check      Pass do_sram_check=1 (read-only first 16 bytes of 0x18e00000)
#   --do-verify          Pass do_verify=1 (request_firmware calliope_sram.bin + HVC 0xC6000110)
#   --do-stage2          Pass do_stage2=1 (HVC 0xC6000102; refused unless verify succeeds)
#   -h, --help           Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK or SPIKE_PASS (dmesg contains start/plan/summary/done, lsmod clean)
#   1 = SHA-256 mismatch, missing .ko, SSH error, vermagic mismatch, or spike error
#   2 = invalid CLI usage

set -euo pipefail

# shellcheck source=p3s-data-root.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/p3s-data-root.sh"

DEFAULT_KO="$(p3s_mb011_path "build/audio60-logs/calliope-spike/p3s_calliope_spike.ko")"
KO_PATH="${P3S_CALLIOPE_SPIKE_KO:-${DEFAULT_KO}}"
TARGET_ARG="${P3S_SSH_HOST:-192.168.178.155}"
TARGET_SET=0
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
MODE="dry-run"
DO_PD_RESTORE=0
PD_ID_SET=0
PD_ID_VAL=""
DO_SRAM_CHECK=0
DO_VERIFY=0
DO_STAGE2=0
LOG_FILE=""

usage() {
	sed -n '2,33p' "$0"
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
	--do-pd-restore)  DO_PD_RESTORE=1; shift ;;
	--pd-id)          require_arg $# "$1"; PD_ID_SET=1; PD_ID_VAL="$2"; shift 2 ;;
	--do-sram-check)  DO_SRAM_CHECK=1; shift ;;
	--do-verify)      DO_VERIFY=1; shift ;;
	--do-stage2)      DO_STAGE2=1; shift ;;
	-h|--help)        usage; exit 0 ;;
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

if [ "${PD_ID_SET}" -eq 1 ]; then
	if [ "${DO_PD_RESTORE}" -ne 1 ]; then
		echo "ERROR: --pd-id requires --do-pd-restore" >&2
		exit 2
	fi
	if [[ ! "${PD_ID_VAL}" =~ ^([0-9]+|0[xX][0-9a-fA-F]+)$ ]]; then
		echo "ERROR: invalid numeric --pd-id: ${PD_ID_VAL}" >&2
		exit 2
	fi
fi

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

INS_PARAM_LIST=()
if [ "${DO_PD_RESTORE}" -eq 1 ]; then
	INS_PARAM_LIST+=("do_pd_restore=1")
	if [ "${PD_ID_SET}" -eq 1 ]; then
		INS_PARAM_LIST+=("pd_id_set=1" "pd_id=${PD_ID_VAL}")
	fi
fi
if [ "${DO_SRAM_CHECK}" -eq 1 ]; then
	INS_PARAM_LIST+=("do_sram_check=1")
fi
if [ "${DO_VERIFY}" -eq 1 ]; then
	INS_PARAM_LIST+=("do_verify=1")
fi
if [ "${DO_STAGE2}" -eq 1 ]; then
	INS_PARAM_LIST+=("do_stage2=1")
fi

if [ "${#INS_PARAM_LIST[@]}" -eq 0 ]; then
	INS_ARGS_DESC="(none)"
	REMOTE_ARGS_QUOTED=""
else
	INS_ARGS_DESC="${INS_PARAM_LIST[*]}"
	REMOTE_ARGS_QUOTED=""
	for p in "${INS_PARAM_LIST[@]}"; do
		REMOTE_ARGS_QUOTED="${REMOTE_ARGS_QUOTED} '${p}'"
	done
fi

if [ -z "${LOG_FILE}" ]; then
	LOG_FILE="${KO_DIR}/run-$(date -u +%Y%m%dT%H%M%SZ).log"
fi

if [ "${MODE}" = "dry-run" ]; then
	echo "PLAN: upload ${KO_PATH} (sha256=${KO_SHA}) -> ${SSH_TARGET}:/tmp/${KO_BASE}"
	if [ "${#INS_PARAM_LIST[@]}" -eq 0 ]; then
		echo "PLAN: sudo -n insmod /tmp/${KO_BASE} (no params; expect -ENODEV; capture dmesg delta; rmmod not needed)"
	else
		echo "PLAN: sudo -n insmod /tmp/${KO_BASE} ${INS_ARGS_DESC} (expect -ENODEV; capture dmesg delta; rmmod not needed)"
	fi
	echo "PLAN: write log to ${LOG_FILE}"
	echo "DRY_RUN_OK ko=${KO_PATH} sha256=${KO_SHA} params=${#INS_PARAM_LIST[@]} target=${SSH_TARGET}"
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

REMOTE_KO="/tmp/p3s_calliope_spike.$$.ko"
mkdir -p "$(dirname -- "${LOG_FILE}")"

set +e
UPLOAD_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" \
	"rm -f '${REMOTE_KO}' && cat > '${REMOTE_KO}' && chmod 0644 '${REMOTE_KO}'" \
	< "${KO_PATH}" 2>&1)
UPLOAD_RC=$?
set -e
if [ "${UPLOAD_RC}" -ne 0 ]; then
	{
		echo "### p3s-calliope-spike run ($(date -u +%Y-%m-%dT%H%M%SZ))"
		echo "KO=${KO_PATH}"
		echo "SHA256=${KO_SHA}"
		echo "TARGET=${SSH_TARGET}"
		[ -n "${UPLOAD_OUT}" ] && printf '%s\n' "${UPLOAD_OUT}"
		echo "SPIKE_ERR stage=upload rc=${UPLOAD_RC}"
	} > "${LOG_FILE}"
	cat "${LOG_FILE}" >&2
	echo "SPIKE_FAIL stage=upload target=${SSH_TARGET} log=${LOG_FILE}" >&2
	exit 1
fi

set +e
SPIKE_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s -- '${REMOTE_KO}'${REMOTE_ARGS_QUOTED}" 2>&1 <<'REMOTE_EOF'
set -euo pipefail
export PATH="${PATH}:/sbin:/usr/sbin"
REMOTE_KO="$1"
shift
MOD_PARAMS=("$@")
STAGE="init"

cleanup() {
	rm -f "${REMOTE_KO}"
}
on_err() {
	local rc=$?
	echo "SPIKE_ERR stage=${STAGE} rc=${rc}"
}
trap cleanup EXIT
trap on_err ERR

STAGE="lsmod_check"
LOADED_BEFORE=$({ lsmod 2>/dev/null || cat /proc/modules 2>/dev/null || true; } | awk '$1 == "p3s_calliope_spike" { print $1 }')
if [ -n "${LOADED_BEFORE}" ]; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: p3s_calliope_spike already loaded in lsmod"
	exit 1
fi

STAGE="sudo_check"
if ! sudo -n true >/dev/null 2>&1; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: sudo -n unavailable"
	exit 1
fi

STAGE="meta_before"
KERNEL_REL=$(uname -r)
BOOT_BEFORE=$(cat /proc/sys/kernel/random/boot_id)
PSTORE_BEFORE=$({ sudo -n find /sys/fs/pstore -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')

STAGE="dmesg_before"
DMESG_LINES_BEFORE=$(sudo -n dmesg | wc -l | tr -d '[:space:]')

echo "META: kernel=${KERNEL_REL} boot_before=${BOOT_BEFORE} pstore_before=${PSTORE_BEFORE}"
if [ "${#MOD_PARAMS[@]}" -eq 0 ]; then
	echo "CMD: sudo -n insmod ${REMOTE_KO}"
else
	echo "CMD: sudo -n insmod ${REMOTE_KO} ${MOD_PARAMS[*]}"
fi

STAGE="insmod"
set +e
if [ "${#MOD_PARAMS[@]}" -eq 0 ]; then
	INS_MSG=$(sudo -n insmod "${REMOTE_KO}" 2>&1)
else
	INS_MSG=$(sudo -n insmod "${REMOTE_KO}" "${MOD_PARAMS[@]}" 2>&1)
fi
INS_RC=$?
set -e

STAGE="meta_after"
BOOT_AFTER=$(cat /proc/sys/kernel/random/boot_id)
PSTORE_AFTER=$({ sudo -n find /sys/fs/pstore -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')
STILL_LOADED=$({ lsmod 2>/dev/null || cat /proc/modules 2>/dev/null || true; } | awk '$1 == "p3s_calliope_spike" { print $1 }')

STAGE="dmesg_after"
DMESG_DELTA=$(sudo -n dmesg | tail -n +"$((DMESG_LINES_BEFORE + 1))")

echo "INSMOD: rc=${INS_RC} msg=${INS_MSG}"
echo "META_AFTER: boot_after=${BOOT_AFTER} pstore_after=${PSTORE_AFTER} loaded=${STILL_LOADED:-none}"
echo "=== DMESG_DELTA_BEGIN ==="
printf '%s\n' "${DMESG_DELTA}"
echo "=== DMESG_DELTA_END ==="

STAGE="verify"
if [ -n "${STILL_LOADED}" ]; then
	sudo -n rmmod p3s_calliope_spike >/dev/null 2>&1 || true
	echo "SPIKE_ERR stage=${STAGE} rc=1: module stayed loaded unexpectedly"
	exit 1
fi
if [ "${INS_RC}" -eq 0 ]; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: expected insmod to return -ENODEV, got rc=0"
	exit 1
fi
if ! grep -q 'p3s_calliope_spike: start (' <<< "${DMESG_DELTA}"; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: missing start marker in dmesg delta (possible dmesg ring wrap)"
	exit 1
fi
if ! grep -q 'p3s_calliope_spike: plan:' <<< "${DMESG_DELTA}"; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: missing plan marker in dmesg delta"
	exit 1
fi
if ! grep -q 'p3s_calliope_spike: done (returning -ENODEV' <<< "${DMESG_DELTA}"; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: missing completion marker in dmesg delta"
	exit 1
fi
if [ "${BOOT_BEFORE}" != "${BOOT_AFTER}" ]; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: boot_id changed across insmod"
	exit 1
fi
if [ "${PSTORE_AFTER}" -ne "${PSTORE_BEFORE}" ]; then
	echo "SPIKE_ERR stage=${STAGE} rc=1: new pstore files created"
	exit 1
fi
REMOTE_EOF
)
REMOTE_RC=$?
set -e

{
	echo "### p3s-calliope-spike run ($(date -u +%Y-%m-%dT%H%M%SZ))"
	echo "KO=${KO_PATH}"
	echo "SHA256=${KO_SHA}"
	echo "TARGET=${SSH_TARGET}"
	printf '%s\n' "${SPIKE_OUT}"
	if [ "${REMOTE_RC}" -ne 0 ] && ! grep -q '^SPIKE_ERR ' <<< "${SPIKE_OUT}"; then
		echo "SPIKE_ERR stage=remote_exec rc=${REMOTE_RC}"
	fi
} > "${LOG_FILE}"

cat "${LOG_FILE}"

if [ "${REMOTE_RC}" -ne 0 ]; then
	ERR_STAGE=$(sed -n 's/^SPIKE_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "SPIKE_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

SUMMARY_LINE=$(grep -E 'p3s_calliope_spike: summary ' "${LOG_FILE}" | tail -n 1 || true)
if [ -z "${SUMMARY_LINE}" ]; then
	echo "SPIKE_FAIL stage=spike_summary reason=missing_summary_in_dmesg log=${LOG_FILE}" >&2
	exit 1
fi
SUMMARY_FIELDS="${SUMMARY_LINE#*summary }"
printf 'SPIKE_SUMMARY: %s\n' "${SUMMARY_FIELDS}" | tee -a "${LOG_FILE}"

echo "SPIKE_PASS log=${LOG_FILE}"
exit 0
