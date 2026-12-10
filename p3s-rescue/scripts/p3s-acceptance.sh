#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-acceptance.sh — Single-command read-only regression harness for display
# blanking, output off/on stability, power-key observer, and audio status
# suites (#136).
#
# Runs the 9 test suites in fixed order without modifying kernel/boot/packages
# or injecting input into the live session, verifies boot_id stability across
# the full run, writes the timestamped log under /var/tmp/p3s, and emits one
# PASS/FAIL line per suite plus an overall summary line.
#
# Usage:
#   p3s-rescue/scripts/p3s-acceptance.sh [--help]
#
# Environment overrides (for sandboxed host testing):
#   P3S_ACCEPTANCE_SCRIPTS_DIR   Directory containing test-*.sh suites
#   P3S_ACCEPTANCE_LOG_DIR       Output log directory (default: /var/tmp/p3s)
#   P3S_ACCEPTANCE_BOOT_ID_PATH  Path to boot_id file (default: /proc/sys/kernel/random/boot_id)
#
# Exit codes:
#   0 = all 9 suites passed with valid markers and unchanged boot_id
#   1 = one or more suites failed, missing script, missing marker, or INVALID boot_id
#   2 = invalid CLI usage

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
SCRIPTS_DIR="${P3S_ACCEPTANCE_SCRIPTS_DIR:-${SCRIPT_DIR}}"
LOG_DIR="${P3S_ACCEPTANCE_LOG_DIR:-/var/tmp/p3s}"
BOOT_ID_PATH="${P3S_ACCEPTANCE_BOOT_ID_PATH:-/proc/sys/kernel/random/boot_id}"

usage() {
	sed -n '2,23p' "$0"
}

while [ $# -gt 0 ]; do
	case "$1" in
	-h|--help)
		usage
		exit 0
		;;
	*)
		echo "ERROR: unknown argument: $1" >&2
		exit 2
		;;
	esac
done

SUITES=(
	"test-blank-diag.sh"
	"test-blank-cycles.sh"
	"test-exynos-dsim-bl.sh"
	"test-pwrkey-latency.sh"
	"test-amp-status.sh"
	"test-usb-audio-status.sh"
	"test-bt-audio-status.sh"
	"test-acpm-audio-status.sh"
	"test-abox-probe.sh"
)

RUN_TS=$(date -u +%Y%m%dT%H%M%SZ)
LOG_FILE="${LOG_DIR}/p3s-acceptance-${RUN_TS}.log"
TMP_DIR=$(mktemp -d /tmp/p3s-acceptance.XXXXXX)
STAGE_LOG="${TMP_DIR}/run.log"
trap 'rm -rf "${TMP_DIR}"' EXIT

ensure_log_dir() {
	if [ -d "${LOG_DIR}" ] && [ -w "${LOG_DIR}" ]; then
		return 0
	fi
	if mkdir -p "${LOG_DIR}" 2>/dev/null && [ -w "${LOG_DIR}" ]; then
		return 0
	fi
	if command -v sudo >/dev/null 2>&1 && sudo -n install -d -m 1777 "${LOG_DIR}" 2>/dev/null; then
		return 0
	fi
	echo "FAIL: cannot create writable log directory ${LOG_DIR}" >&2
	exit 1
}

read_boot_id() {
	if [ ! -r "${BOOT_ID_PATH}" ]; then
		echo "FAIL: cannot read boot_id from ${BOOT_ID_PATH}" >&2
		exit 1
	fi
	local bid
	bid=$(tr -d '[:space:]' < "${BOOT_ID_PATH}")
	if [ -z "${bid}" ]; then
		echo "FAIL: empty boot_id at ${BOOT_ID_PATH}" >&2
		exit 1
	fi
	printf '%s' "${bid}"
}

emit_line() {
	local line="$1"
	printf '%s\n' "${line}" | tee -a "${STAGE_LOG}"
}

ensure_log_dir
BOOT_ID_BEFORE=$(read_boot_id)
: > "${STAGE_LOG}"
{
	echo "### p3s-acceptance run (${RUN_TS})"
	echo "SCRIPTS_DIR=${SCRIPTS_DIR}"
	echo "BOOT_ID_BEFORE=${BOOT_ID_BEFORE}"
} >> "${STAGE_LOG}"

PASS_COUNT=0
FAIL_COUNT=0
TOTAL_COUNT=${#SUITES[@]}

for suite in "${SUITES[@]}"; do
	suite_path="${SCRIPTS_DIR}/${suite}"
	suite_out="${TMP_DIR}/${suite}.out"

	if [ ! -f "${suite_path}" ] || [ ! -x "${suite_path}" ]; then
		FAIL_COUNT=$((FAIL_COUNT + 1))
		{
			echo ""
			echo "=== SUITE: ${suite} ==="
			echo "ERROR: missing or non-executable suite script: ${suite_path}"
		} >> "${STAGE_LOG}"
		emit_line "FAIL suite=${suite} rc=127 marker=NONE reason=missing_script"
		continue
	fi

	set +e
	"${suite_path}" > "${suite_out}" 2>&1
	rc=$?
	set -e

	{
		echo ""
		echo "=== SUITE: ${suite} (rc=${rc}) ==="
		cat "${suite_out}"
	} >> "${STAGE_LOG}"

	marker=$(grep -E '^(ALL_TESTS_PASSED \([0-9]+\)|[A-Z0-9_]+_RESULT=.+)$' "${suite_out}" | tail -n 1 || true)

	if [ "${rc}" -ne 0 ]; then
		FAIL_COUNT=$((FAIL_COUNT + 1))
		emit_line "FAIL suite=${suite} rc=${rc} marker=${marker:-NONE} reason=suite_error"
	elif [ -z "${marker}" ]; then
		FAIL_COUNT=$((FAIL_COUNT + 1))
		emit_line "FAIL suite=${suite} rc=0 marker=NONE reason=missing_result_marker"
	elif printf '%s\n' "${marker}" | grep -Eq '^[A-Z0-9_]+_RESULT=(FAIL|SYNC_FAIL|SLOW_WAKE|DCS_ERROR|NO_PRESS|IRQ_MISSING|INPUT_LATE|WAKE_LATE|UNTESTED|BOGUS|INVALID)([[:space:]]|$)'; then
		FAIL_COUNT=$((FAIL_COUNT + 1))
		emit_line "FAIL suite=${suite} rc=0 marker=\"${marker}\" reason=failure_marker"
	else
		PASS_COUNT=$((PASS_COUNT + 1))
		emit_line "PASS suite=${suite} rc=0 marker=\"${marker}\""
	fi
done

BOOT_ID_AFTER=$(read_boot_id)
echo "BOOT_ID_AFTER=${BOOT_ID_AFTER}" >> "${STAGE_LOG}"

FINAL_RC=0
if [ "${BOOT_ID_BEFORE}" != "${BOOT_ID_AFTER}" ]; then
	emit_line "ACCEPTANCE_SUMMARY status=INVALID reason=boot_id_changed boot_before=${BOOT_ID_BEFORE} boot_after=${BOOT_ID_AFTER} passed=${PASS_COUNT} failed=${FAIL_COUNT} total=${TOTAL_COUNT}"
	FINAL_RC=1
elif [ "${FAIL_COUNT}" -eq 0 ] && [ "${PASS_COUNT}" -eq "${TOTAL_COUNT}" ]; then
	emit_line "ACCEPTANCE_SUMMARY status=PASS passed=${PASS_COUNT} failed=${FAIL_COUNT} total=${TOTAL_COUNT} boot_id=${BOOT_ID_AFTER}"
	FINAL_RC=0
else
	emit_line "ACCEPTANCE_SUMMARY status=FAIL passed=${PASS_COUNT} failed=${FAIL_COUNT} total=${TOTAL_COUNT} boot_id=${BOOT_ID_AFTER}"
	FINAL_RC=1
fi

if ! cp "${STAGE_LOG}" "${LOG_FILE}" 2>/dev/null; then
	sudo -n cp "${STAGE_LOG}" "${LOG_FILE}"
	sudo -n chmod 644 "${LOG_FILE}"
fi

echo "LOG_PATH=${LOG_FILE}"
exit "${FINAL_RC}"
