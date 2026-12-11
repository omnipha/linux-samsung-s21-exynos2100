#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-omnipha-sync-service.sh — Wrapper script invoked by p3s-omnipha-sync.service
# (systemd user oneshot unit) to periodically check/build/deploy Omnipha packages.
#
# Behavior:
#   1. Acquires a non-blocking flock on $XDG_RUNTIME_DIR/p3s-omnipha-sync.lock.
#      If another instance is active, exits 0 quietly without logging or modifying state.
#   2. Checks the opt-in enable flag (~/.config/sprintcx/omnipha-sync.enabled).
#      - When absent: runs p3s-omnipha-sync.sh in --dry-run mode only (logs
#        UP_TO_DATE / planned steps, performs no build or deploy).
#      - When present: probes device reachability first with ssh -o ConnectTimeout=8
#        -o BatchMode=yes. If unreachable, logs SKIP_DEVICE_OFFLINE, records status,
#        and exits 0 (never counted as a deploy failure). Otherwise runs
#        p3s-omnipha-sync.sh cleanly.
#   3. Appends all output with UTC timestamps to
#      ~/phone-second-life-data/mb011/build/omnipha-sync-logs/sync-YYYYMMDD.log
#      and atomically writes last-sync.json next to the logs.

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=p3s-data-root.sh
. "${SCRIPT_DIR}/p3s-data-root.sh"
SYNC_BIN="${P3S_OMNIPHA_SYNC_CMD:-${SCRIPT_DIR}/p3s-omnipha-sync.sh}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
DEBS_ROOT="${P3S_DEBS_ROOT:-$(p3s_mb011_path "build")}"
TARGET="${P3S_SSH_HOST:-192.168.178.155}"
SSH_USER="${P3S_SSH_USER:-rescue}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
ACCEPT_OUT_DIR="${P3S_ACCEPT_OUT_DIR:-}"
ENABLE_FLAG="${P3S_SYNC_ENABLE_FLAG:-${HOME}/.config/sprintcx/omnipha-sync.enabled}"
LOG_DIR="${P3S_SYNC_LOG_DIR:-${HOME}/phone-second-life-data/mb011/build/omnipha-sync-logs}"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"
LOCK_FILE="${P3S_SYNC_LOCK_FILE:-${RUNTIME_DIR}/p3s-omnipha-sync.lock}"

mkdir -p "$(dirname -- "${LOCK_FILE}")"
exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
	exit 0
fi

mkdir -p "${LOG_DIR}"
TODAY_UTC=$(date -u +%Y%m%d)
LOG_FILE="${LOG_DIR}/sync-${TODAY_UTC}.log"
STATUS_FILE="${LOG_DIR}/last-sync.json"

log_line() {
	local ts line="$1"
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	printf '[%s] %s\n' "${ts}" "${line}" | tee -a "${LOG_FILE}"
}

write_status() {
	local rc="$1" dir="$2" mode="$3" outcome="$4"
	local utc_time tmp_status
	utc_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	tmp_status="${STATUS_FILE}.tmp.$$"
	python3 - "${tmp_status}" "${rc}" "${utc_time}" "${dir}" "${mode}" "${outcome}" <<'PY'
import json
import sys

out_path, rc_s, utc_time, sync_dir, mode, outcome = sys.argv[1:7]
payload = {
    "exit_code": int(rc_s),
    "utc_time": utc_time,
    "dir": sync_dir,
    "mode": mode,
    "outcome": outcome,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
    fh.write("\n")
PY
	mv -f "${tmp_status}" "${STATUS_FILE}"
}

extract_dir() {
	local out_file="$1"
	local found=""

	found=$(awk '/^SKIP_DEPLOY / {sub(/^SKIP_DEPLOY /, ""); print; exit}' "${out_file}")
	[ -n "${found}" ] && { printf '%s' "${found}"; return 0; }

	found=$(awk '/^SYNC_DONE / {sub(/^SYNC_DONE /, ""); print; exit}' "${out_file}")
	[ -n "${found}" ] && { printf '%s' "${found}"; return 0; }

	found=$(awk '/^UP_TO_DATE dir=/ {sub(/^UP_TO_DATE dir=/, ""); print; exit}' "${out_file}")
	[ -n "${found}" ] && { printf '%s' "${found}"; return 0; }

	found=$(awk '/^UPDATE_NEEDED next=/ {sub(/^UPDATE_NEEDED next=/, ""); print; exit}' "${out_file}")
	[ -n "${found}" ] && { printf '%s' "${found}"; return 0; }

	found=$(sed -n 's/.*--debs-dir \([^ ]*\).*/\1/p' "${out_file}" | head -n 1)
	[ -n "${found}" ] && { printf '%s' "${found}"; return 0; }

	found=$(sed -n 's/.*dir=\([^, )]*\).*/\1/p' "${out_file}" | head -n 1)
	printf '%s' "${found}"
}

if [ ! -x "${SYNC_BIN}" ]; then
	log_line "ERROR: missing executable sync wrapper: ${SYNC_BIN}"
	write_status 9 "" "error" "MISSING_SYNC_BIN"
	exit 9
fi

MODE="dry-run"
SYNC_ARGS=(--debs-root "${DEBS_ROOT}" --target "${TARGET}")
[ -n "${SSH_USER}" ] && SYNC_ARGS+=(--user "${SSH_USER}")
[ -n "${KNOWN_HOSTS}" ] && SYNC_ARGS+=(--known-hosts "${KNOWN_HOSTS}")
[ -n "${ACCEPT_OUT_DIR}" ] && SYNC_ARGS+=(--accept-out-dir "${ACCEPT_OUT_DIR}")

if [ -e "${ENABLE_FLAG}" ]; then
	MODE="auto-deploy"
	SSH_OPTS=(-o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=yes)
	if [ -n "${KNOWN_HOSTS}" ]; then
		SSH_OPTS=(-o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=${KNOWN_HOSTS}")
	fi
	log_line "START mode=${MODE} flag=${ENABLE_FLAG} target=${SSH_USER}@${TARGET} debs_root=${DEBS_ROOT}"
	if ! "${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_USER}@${TARGET}" true >/dev/null 2>&1; then
		log_line "SKIP_DEVICE_OFFLINE target=${SSH_USER}@${TARGET}"
		write_status 0 "" "${MODE}" "SKIP_DEVICE_OFFLINE"
		exit 0
	fi
else
	SYNC_ARGS=(--dry-run "${SYNC_ARGS[@]}")
	log_line "START mode=${MODE} flag_absent=${ENABLE_FLAG} target=${SSH_USER}@${TARGET} debs_root=${DEBS_ROOT}"
fi

TMP_OUT=$(mktemp /tmp/p3s-omnipha-sync-service.XXXXXX)
trap 'rm -f "${TMP_OUT}"' EXIT

"${SYNC_BIN}" "${SYNC_ARGS[@]}" 2>&1 | tee "${TMP_OUT}" | while IFS= read -r line; do
	log_line "${line}"
done
SYNC_RC=${PIPESTATUS[0]}

RESOLVED_DIR=$(extract_dir "${TMP_OUT}")
OUTCOME="OK"
if grep -q '^SKIP_DEPLOY ' "${TMP_OUT}"; then
	OUTCOME="SKIP_DEPLOY"
elif grep -q '^SYNC_DONE ' "${TMP_OUT}"; then
	OUTCOME="SYNC_DONE"
elif grep -q '^NEEDS_REVISION_BUMP ' "${TMP_OUT}"; then
	OUTCOME="NEEDS_REVISION_BUMP"
elif [ "${MODE}" = "dry-run" ] && grep -q '^DRY-RUN ' "${TMP_OUT}"; then
	OUTCOME="DRY_RUN_PLAN"
elif [ "${SYNC_RC}" -ne 0 ]; then
	OUTCOME="ERROR_RC_${SYNC_RC}"
fi

log_line "END mode=${MODE} rc=${SYNC_RC} outcome=${OUTCOME} dir=${RESOLVED_DIR}"
write_status "${SYNC_RC}" "${RESOLVED_DIR}" "${MODE}" "${OUTCOME}"
exit "${SYNC_RC}"
