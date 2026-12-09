#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# install-omnipha-sync-timer.sh — Idempotently install or uninstall the host-side
# systemd user units (p3s-omnipha-sync.service and p3s-omnipha-sync.timer).
#
# Auto-deploy safety default:
#   Installing and enabling the timer does NOT enable automatic device deploys by
#   default. Unless the flag file ~/.config/sprintcx/omnipha-sync.enabled exists,
#   p3s-omnipha-sync.service invokes p3s-omnipha-sync.sh with --dry-run only (it
#   still checks origin/main and logs UP_TO_DATE or the planned build/deploy steps
#   without mutating builds or deploying to mb011). Create that empty flag file
#   manually when you are ready to opt in to unattended auto-deploy.
#
# Usage:
#   p3s-rescue/scripts/install-omnipha-sync-timer.sh [--uninstall] [--dry-run] [-h|--help]
#
# Options:
#   --uninstall  Stop/disable p3s-omnipha-sync.timer, remove the user units from
#                ~/.config/systemd/user/, and run systemctl --user daemon-reload.
#                Preserves ~/.config/sprintcx/omnipha-sync.enabled and sync logs.
#   --dry-run    Print planned copy/remove and systemctl --user actions without
#                modifying files or calling systemctl.
#   -h, --help   Show this help.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(cd -- "${SCRIPT_DIR}/../.." && pwd)
SOURCE_DIR="${P3S_SYSTEMD_SOURCE_DIR:-${REPO_ROOT}/p3s-rescue/systemd}"
USER_UNIT_DIR="${P3S_SYSTEMD_USER_DIR:-${HOME}/.config/systemd/user}"
SYSTEMCTL_CMD="${P3S_SYSTEMCTL_CMD:-systemctl}"
ENABLE_FLAG="${P3S_SYNC_ENABLE_FLAG:-${HOME}/.config/sprintcx/omnipha-sync.enabled}"

SERVICE_NAME="p3s-omnipha-sync.service"
TIMER_NAME="p3s-omnipha-sync.timer"
DEFAULT_EXEC="%h/github_repos/linux-samsung-s21-exynos2100/p3s-rescue/scripts/p3s-omnipha-sync-service.sh"
LOCAL_EXEC="${SCRIPT_DIR}/p3s-omnipha-sync-service.sh"

UNINSTALL=0
DRY_RUN=0

usage() {
	sed -n '2,24p' "$0"
}

while [ $# -gt 0 ]; do
	case "$1" in
	--uninstall) UNINSTALL=1; shift ;;
	--dry-run)   DRY_RUN=1; shift ;;
	-h|--help)   usage; exit 0 ;;
	*)           echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	esac
done

mode_banner() {
	if [ -e "${ENABLE_FLAG}" ]; then
		echo "MODE: auto-deploy enabled (${ENABLE_FLAG} exists)"
	else
		echo "MODE: dry-run only (create ${ENABLE_FLAG} to enable auto-deploy)"
	fi
}

if [ "${UNINSTALL}" -eq 1 ]; then
	if [ "${DRY_RUN}" -eq 1 ]; then
		echo "DRY-RUN: ${SYSTEMCTL_CMD} --user disable --now ${TIMER_NAME} (ignore if not loaded)"
		echo "DRY-RUN: rm -f ${USER_UNIT_DIR}/${SERVICE_NAME} ${USER_UNIT_DIR}/${TIMER_NAME}"
		echo "DRY-RUN: ${SYSTEMCTL_CMD} --user daemon-reload"
		mode_banner
		exit 0
	fi

	"${SYSTEMCTL_CMD}" --user disable --now "${TIMER_NAME}" >/dev/null 2>&1 || true
	rm -f "${USER_UNIT_DIR}/${SERVICE_NAME}" "${USER_UNIT_DIR}/${TIMER_NAME}"
	"${SYSTEMCTL_CMD}" --user daemon-reload
	echo "UNINSTALLED ${TIMER_NAME} from ${USER_UNIT_DIR}"
	mode_banner
	exit 0
fi

SRC_SERVICE="${SOURCE_DIR}/${SERVICE_NAME}"
SRC_TIMER="${SOURCE_DIR}/${TIMER_NAME}"
[ -f "${SRC_SERVICE}" ] || { echo "ERROR: missing unit file: ${SRC_SERVICE}" >&2; exit 1; }
[ -f "${SRC_TIMER}" ] || { echo "ERROR: missing unit file: ${SRC_TIMER}" >&2; exit 1; }
[ -x "${LOCAL_EXEC}" ] || { echo "ERROR: missing executable service wrapper: ${LOCAL_EXEC}" >&2; exit 1; }

DST_SERVICE="${USER_UNIT_DIR}/${SERVICE_NAME}"
DST_TIMER="${USER_UNIT_DIR}/${TIMER_NAME}"

if [ "${DRY_RUN}" -eq 1 ]; then
	echo "DRY-RUN: mkdir -p ${USER_UNIT_DIR}"
	echo "DRY-RUN: install -m 0644 ${SRC_SERVICE} ${DST_SERVICE}"
	echo "DRY-RUN: install -m 0644 ${SRC_TIMER} ${DST_TIMER}"
	if [ "${LOCAL_EXEC}" != "${HOME}/github_repos/linux-samsung-s21-exynos2100/p3s-rescue/scripts/p3s-omnipha-sync-service.sh" ]; then
		echo "DRY-RUN: rewrite ExecStart=${LOCAL_EXEC} in ${DST_SERVICE}"
	fi
	echo "DRY-RUN: ${SYSTEMCTL_CMD} --user daemon-reload"
	echo "DRY-RUN: ${SYSTEMCTL_CMD} --user enable --now ${TIMER_NAME}"
	mode_banner
	exit 0
fi

mkdir -p "${USER_UNIT_DIR}"
if [ "${LOCAL_EXEC}" = "${HOME}/github_repos/linux-samsung-s21-exynos2100/p3s-rescue/scripts/p3s-omnipha-sync-service.sh" ]; then
	install -m 0644 "${SRC_SERVICE}" "${DST_SERVICE}"
else
	TMP_SVC=$(mktemp "${USER_UNIT_DIR}/${SERVICE_NAME}.XXXXXX")
	trap 'rm -f "${TMP_SVC}"' EXIT
	awk -v def="${DEFAULT_EXEC}" -v loc="${LOCAL_EXEC}" '{
		if ($0 == "ExecStart=" def) {
			print "ExecStart=" loc
		} else {
			print
		}
	}' "${SRC_SERVICE}" > "${TMP_SVC}"
	chmod 0644 "${TMP_SVC}"
	mv -f "${TMP_SVC}" "${DST_SERVICE}"
	trap - EXIT
fi
install -m 0644 "${SRC_TIMER}" "${DST_TIMER}"

"${SYSTEMCTL_CMD}" --user daemon-reload
"${SYSTEMCTL_CMD}" --user enable --now "${TIMER_NAME}"

echo "INSTALLED ${TIMER_NAME} in ${USER_UNIT_DIR}"
mode_banner
