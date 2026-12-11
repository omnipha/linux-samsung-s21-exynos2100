#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-omnipha-sync.sh — Idempotent single-command host wrapper that checks
# omnipha/{deck,keel,rudder} origin/main against the newest omnipha-debs-vN,
# rebuilds into omnipha-debs-v(N+1) only when bumped/changed, deploys over SSH,
# and verifies via the integrated p3s-omnipha-accept run (#70).
#
# Usage:
#   p3s-rescue/scripts/p3s-omnipha-sync.sh [OPTIONS]
#
# Options:
#   --dry-run          Run staleness check and print planned build/deploy without mutating
#   --debs-root PATH   Parent directory holding omnipha-debs-vN
#                      (default: ${P3S_DATA_ROOT:-/home/user/phone-second-life-data}/mb011/build)
#   --target HOST      Target device SSH host/IP (default: 192.168.178.155)
#   --skip-accept      Pass --no-accept to deploy-omnipha-debs.sh
#   --user USER        Optional SSH user forwarded to deploy-omnipha-debs.sh
#   --known-hosts PATH Optional known_hosts file forwarded to deploy-omnipha-debs.sh
#   --accept-out-dir PATH  Optional acceptance output dir forwarded to deploy-omnipha-debs.sh
#   -h, --help         Show this help
#
# Exit codes:
#   0  = UP_TO_DATE (SKIP_DEPLOY <dir>) or SYNC_DONE <dir> (or --dry-run plan)
#   2  = invalid CLI usage
#   9  = check or build failed
#   10 = NEEDS_REVISION_BUMP (pass-through from build-omnipha-debs.sh)
#   12 = deploy failed
#   13 = post-deploy acceptance failed

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=p3s-data-root.sh
. "${SCRIPT_DIR}/p3s-data-root.sh"
BUILD_BIN="${P3S_BUILD_OMNIPHA_DEBS_CMD:-${SCRIPT_DIR}/build-omnipha-debs.sh}"
DEPLOY_BIN="${P3S_DEPLOY_OMNIPHA_DEBS_CMD:-${SCRIPT_DIR}/deploy-omnipha-debs.sh}"

DRY_RUN=0
SKIP_ACCEPT=0
DEBS_ROOT="${P3S_DEBS_ROOT:-$(p3s_mb011_path "build")}"
TARGET="${P3S_SSH_HOST:-192.168.178.155}"
SSH_USER="${P3S_SSH_USER:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
ACCEPT_OUT_DIR="${P3S_ACCEPT_OUT_DIR:-}"

usage() {
	sed -n '2,29p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run)        DRY_RUN=1; shift ;;
	--skip-accept)    SKIP_ACCEPT=1; shift ;;
	--debs-root)      require_arg $# "$1"; DEBS_ROOT="$2"; shift 2 ;;
	--target|--host)  require_arg $# "$1"; TARGET="$2"; shift 2 ;;
	--user)           require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--known-hosts)    require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--accept-out-dir) require_arg $# "$1"; ACCEPT_OUT_DIR="$2"; shift 2 ;;
	-h|--help)        usage; exit 0 ;;
	*)                echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -x "${BUILD_BIN}" ] || { echo "ERROR: missing executable builder: ${BUILD_BIN}" >&2; exit 9; }
[ -x "${DEPLOY_BIN}" ] || { echo "ERROR: missing executable deployer: ${DEPLOY_BIN}" >&2; exit 9; }

build_deploy_args() {
	local dir="$1"
	DEPLOY_ARGS=(--debs-dir "${dir}" --host "${TARGET}")
	[ -n "${SSH_USER}" ] && DEPLOY_ARGS+=(--user "${SSH_USER}")
	[ -n "${KNOWN_HOSTS}" ] && DEPLOY_ARGS+=(--known-hosts "${KNOWN_HOSTS}")
	[ -n "${ACCEPT_OUT_DIR}" ] && DEPLOY_ARGS+=(--accept-out-dir "${ACCEPT_OUT_DIR}")
	[ "${SKIP_ACCEPT}" -eq 1 ] && DEPLOY_ARGS+=(--no-accept)
	return 0
}

# 1. Check origin/main vs latest omnipha-debs-vN
TMP_OUT=$(mktemp /tmp/p3s-omnipha-sync.XXXXXX)
trap 'rm -f "${TMP_OUT}"' EXIT

CHK_RC=0
"${BUILD_BIN}" --check-only --debs-root "${DEBS_ROOT}" > "${TMP_OUT}" 2>&1 || CHK_RC=$?
cat "${TMP_OUT}"

if [ "${CHK_RC}" -eq 0 ]; then
	CURRENT_DIR=$(awk '/^UP_TO_DATE dir=/ {sub(/^UP_TO_DATE dir=/, ""); print; exit}' "${TMP_OUT}")
	[ -n "${CURRENT_DIR}" ] || CURRENT_DIR="${DEBS_ROOT}"
	echo "SKIP_DEPLOY ${CURRENT_DIR}"
	exit 0
fi

if [ "${CHK_RC}" -ne 10 ]; then
	echo "ERROR: staleness check failed (rc=${CHK_RC})" >&2
	exit 9
fi

if grep -q '^NEEDS_REVISION_BUMP ' "${TMP_OUT}"; then
	if [ "${DRY_RUN}" -eq 1 ]; then
		echo "DRY-RUN: revision bump required before building/deploying (see NEEDS_REVISION_BUMP)"
	fi
	exit 10
fi

NEXT_DIR=$(awk '/^UPDATE_NEEDED next=/ {sub(/^UPDATE_NEEDED next=/, ""); print; exit}' "${TMP_OUT}")
[ -n "${NEXT_DIR}" ] || { echo "ERROR: missing UPDATE_NEEDED next= in check output" >&2; exit 9; }

if [ "${DRY_RUN}" -eq 1 ]; then
	build_deploy_args "${NEXT_DIR}"
	echo "DRY-RUN plan: ${BUILD_BIN} --debs-root ${DEBS_ROOT}"
	echo "DRY-RUN plan: ${DEPLOY_BIN} ${DEPLOY_ARGS[*]}"
	exit 0
fi

# 2. Rebuild updated component(s) into omnipha-debs-v(N+1)
BLD_RC=0
"${BUILD_BIN}" --debs-root "${DEBS_ROOT}" > "${TMP_OUT}" 2>&1 || BLD_RC=$?
cat "${TMP_OUT}"

if grep -q '^NEEDS_REVISION_BUMP ' "${TMP_OUT}" || [ "${BLD_RC}" -eq 10 ] || [ "${BLD_RC}" -eq 12 ]; then
	exit 10
fi
if [ "${BLD_RC}" -ne 0 ]; then
	echo "ERROR: deb build failed (rc=${BLD_RC})" >&2
	exit 9
fi

if grep -q '^UP_TO_DATE ' "${TMP_OUT}"; then
	CURRENT_DIR=$(awk '/^UP_TO_DATE dir=/ {sub(/^UP_TO_DATE dir=/, ""); print; exit}' "${TMP_OUT}")
	echo "SKIP_DEPLOY ${CURRENT_DIR:-${DEBS_ROOT}}"
	exit 0
fi

READY_DIR=$(awk '/^BUILD_READY / {sub(/^BUILD_READY /, ""); print; exit}' "${TMP_OUT}")
if [ -z "${READY_DIR}" ] || [ ! -d "${READY_DIR}" ]; then
	echo "ERROR: build succeeded without valid BUILD_READY directory" >&2
	exit 9
fi

# 3. Deploy omnipha-debs-v(N+1) (which runs integrated acceptance after VERIFY_OK)
build_deploy_args "${READY_DIR}"
DEP_RC=0
"${DEPLOY_BIN}" "${DEPLOY_ARGS[@]}" 2>&1 | tee "${TMP_OUT}"
DEP_RC=${PIPESTATUS[0]}

if [ "${DEP_RC}" -eq 0 ]; then
	echo "SYNC_DONE ${READY_DIR}"
	exit 0
fi

if grep -q 'post-deploy acceptance FAILED' "${TMP_OUT}"; then
	echo "ERROR: deploy succeeded but post-deploy acceptance failed (rc=${DEP_RC}, dir=${READY_DIR})" >&2
	exit 13
fi

echo "ERROR: deploy failed (rc=${DEP_RC}, dir=${READY_DIR})" >&2
exit 12
