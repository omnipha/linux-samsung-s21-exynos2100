#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# test-omnipha-headless-e2e.sh — Run packaged Omnipha (keel+deck+rudder)
# headless Wayland E2E verification from staged .deb packages inside the
# Debian 13 (trixie) arm64 chroot (#70, rudder#10).
#
# Phase A: Start keel (1 headless output) -> disable output (0 enabled outputs)
#          -> start rudder -> invoke sm.puri.OSK0.SetVisible(true) while 0
#          outputs are enabled -> re-enable output -> SetVisible(true) -> assert
#          rudder stays alive, Visible == "b true", and zero CRITICAL / Broken
#          pipe / configure timeout / client communication errors occurred.
# Phase B: Start keel (2 headless outputs) + deck --unlocked + rudder -> cycle
#          both outputs OFF (0 outputs) and ON N times, calling
#          sm.puri.OSK0.SetVisible(true) during the 0-output window -> verify
#          SetVisible true/false/true toggle, continuous liveness across every
#          cycle, and zero CRITICAL / Broken pipe / configure timeout / client
#          communication errors across all logs.
#
# Usage:
#   p3s-rescue/scripts/test-omnipha-headless-e2e.sh --debs-dir PATH [--cycles N]
#     [--chroot PATH] [--log-dir PATH]
#
# Options:
#   --debs-dir PATH    Directory containing packaged keel/deck/rudder .deb files
#   --cycles N         Number of 2-output off/on cycles in Phase B (default: 7)
#   --chroot PATH      Debian 13 arm64 chroot directory
#                      (default: ${P3S_DATA_ROOT:-/home/user/phone-second-life-data}/mb011/build/omnipha-chroot)
#   --log-dir PATH     Optional directory to save component logs (keel/deck/rudder)
#   -h, --help         Show this help

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=p3s-data-root.sh
. "${SCRIPT_DIR}/p3s-data-root.sh"

DEBS_DIR="${P3S_OMNIPHA_DEBS_DIR:-}"
CYCLES=7
CHROOT_DIR="${P3S_CHROOT_DIR:-$(p3s_mb011_path "build/omnipha-chroot")}"
CHROOT_EXPLICIT=0
DEBS_EXPLICIT=0
[ -n "${DEBS_DIR}" ] && DEBS_EXPLICIT=1
[ -n "${P3S_CHROOT_DIR:-}" ] && CHROOT_EXPLICIT=1
LOG_DIR=""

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
	--debs-dir) require_arg $# "$1"; DEBS_DIR="$2"; DEBS_EXPLICIT=1; shift 2 ;;
	--cycles)   require_arg $# "$1"; CYCLES="$2"; shift 2 ;;
	--chroot)   require_arg $# "$1"; CHROOT_DIR="$2"; CHROOT_EXPLICIT=1; shift 2 ;;
	--log-dir)  require_arg $# "$1"; LOG_DIR="$2"; shift 2 ;;
	-h|--help)  usage; exit 0 ;;
	*)          echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	esac
done

case "${CYCLES}" in
	''|*[!0-9]*) echo "ERROR: invalid --cycles value '${CYCLES}'" >&2; exit 2 ;;
esac
[ "${CYCLES}" -ge 1 ] || { echo "ERROR: --cycles must be >= 1 (got ${CYCLES})" >&2; exit 2; }
if [ -z "${DEBS_DIR}" ]; then
	DEFAULT_DEBS="$(p3s_mb011_path "build/omnipha-debs")"
	if [ -d "${DEFAULT_DEBS}" ] && [ -d "${CHROOT_DIR}" ]; then
		DEBS_DIR="${DEFAULT_DEBS}"
	else
		echo "SKIP: missing --debs-dir or host chroot (${CHROOT_DIR})"
		exit 0
	fi
fi
if [ "${DEBS_EXPLICIT}" -eq 1 ] && [ ! -d "${DEBS_DIR}" ]; then
	echo "ERROR: --debs-dir does not exist: ${DEBS_DIR}" >&2
	exit 1
fi
if [ ! -d "${CHROOT_DIR}" ]; then
	if [ "${CHROOT_EXPLICIT}" -eq 1 ]; then
		echo "ERROR: chroot directory not found: ${CHROOT_DIR}" >&2
		exit 1
	fi
	echo "SKIP: missing arm64 chroot directory (${CHROOT_DIR})"
	exit 0
fi

mapfile -t DEB_FILES < <(find "${DEBS_DIR}" -maxdepth 1 -type f -name '*.deb' ! -name '*-dbgsym_*' ! -name '*-dev_*' ! -name '*-doc_*' | sort)
[ "${#DEB_FILES[@]}" -gt 0 ] || { echo "ERROR: no runtime .deb packages found in ${DEBS_DIR}" >&2; exit 1; }

if [ -n "${LOG_DIR}" ]; then
	mkdir -p "${LOG_DIR}"
fi

MOUNTED_PROC=0
MOUNTED_SYS=0
MOUNTED_DEVPTS=0
WORK_HOST=""

cleanup() {
	local rc=$?
	if [ -n "${WORK_HOST}" ] && [ -d "${WORK_HOST}" ]; then
		sudo -n rm -rf "${WORK_HOST}" 2>/dev/null || true
	fi
	if [ "${MOUNTED_DEVPTS}" -eq 1 ]; then
		sudo -n umount -lf "${CHROOT_DIR}/dev/pts" 2>/dev/null || true
	fi
	if [ "${MOUNTED_SYS}" -eq 1 ]; then
		sudo -n umount -lf "${CHROOT_DIR}/sys" 2>/dev/null || true
	fi
	if [ "${MOUNTED_PROC}" -eq 1 ]; then
		sudo -n umount -lf "${CHROOT_DIR}/proc" 2>/dev/null || true
	fi
	return "${rc}"
}
trap cleanup EXIT

sudo -n mkdir -p "${CHROOT_DIR}/build"
WORK_HOST=$(sudo -n mktemp -d "${CHROOT_DIR}/build/omnipha-headless-e2e.XXXXXX")
WORK_REL="/build/$(basename "${WORK_HOST}")"

sudo -n mkdir -p "${WORK_HOST}/debs" "${WORK_HOST}/root" "${WORK_HOST}/run" "${WORK_HOST}/home"
for deb in "${DEB_FILES[@]}"; do
	sudo -n cp -f "${deb}" "${WORK_HOST}/debs/"
done

cat <<'EOF' | sudo -n tee "${WORK_HOST}/run_inner.sh" >/dev/null
#!/bin/bash
set -euo pipefail

WORK_REL="$1"
CYCLES="$2"
DEBS_LABEL="$3"
ROOT="${WORK_REL}/root"
RUN="${WORK_REL}/run"
HOME_DIR="${WORK_REL}/home"

export HOME="${HOME_DIR}"
export XDG_RUNTIME_DIR="${RUN}"
export GSETTINGS_SCHEMA_DIR="${WORK_REL}/schemas"
export GSETTINGS_BACKEND=memory
export XDG_DATA_DIRS="${ROOT}/usr/share:/usr/local/share:/usr/share"

KEEL_WL=$(find "${ROOT}/usr/lib" -name 'libwayland-server.so*' 2>/dev/null | head -n1 || true)
KEEL_PRIV=""
if [ -n "${KEEL_WL}" ]; then
	KEEL_PRIV=$(dirname "${KEEL_WL}")
fi
export LD_LIBRARY_PATH="${KEEL_PRIV:+${KEEL_PRIV}:}${ROOT}/usr/lib/aarch64-linux-gnu:${ROOT}/usr/lib"

KEEL_BIN="${ROOT}/usr/bin/keel"
DECK_BIN="${ROOT}/usr/libexec/deck"
RUDDER_BIN="${ROOT}/usr/bin/rudder"
for bin in "${KEEL_BIN}" "${DECK_BIN}" "${RUDDER_BIN}"; do
	[ -x "${bin}" ] || { echo "ERROR: expected extracted binary missing/not executable: ${bin}" >&2; exit 1; }
done

count_match() {
	local pat="$1" file="$2"
	local n
	n=$(grep -c -- "${pat}" "${file}" 2>/dev/null || true)
	echo "${n:-0}"
}

echo "=== Phase A: ${DEBS_LABEL} packaged rudder 0-output startup -> output enable -> SetVisible ==="
KEEL0_LOG="${RUN}/keel0.log"
RUDDER0_LOG="${RUN}/rudder0.log"
export WAYLAND_DISPLAY=wayland-0
export WLR_BACKENDS=headless
export WLR_HEADLESS_OUTPUTS=1
export WLR_RENDERER=pixman

KEEL0_PID=""
RUDDER0_PID=""
KEEL_PID=""
DECK_PID=""
RUDDER_PID=""
cleanup_procs() {
	kill "${RUDDER0_PID}" "${KEEL0_PID}" "${RUDDER_PID}" "${DECK_PID}" "${KEEL_PID}" 2>/dev/null || true
	wait "${RUDDER0_PID}" "${KEEL0_PID}" "${RUDDER_PID}" "${DECK_PID}" "${KEEL_PID}" 2>/dev/null || true
}
trap cleanup_procs EXIT

"${KEEL_BIN}" >"${KEEL0_LOG}" 2>&1 &
KEEL0_PID=$!
for _i in $(seq 1 40); do
	[ -S "${RUN}/wayland-0" ] && break
	sleep 0.25
done
[ -S "${RUN}/wayland-0" ] || { echo "NO WAYLAND SOCKET (Phase A)"; cat "${KEEL0_LOG}"; exit 1; }
sleep 1
wlr-randr --output HEADLESS-1 --off
sleep 0.5
ENABLED0=$(wlr-randr | grep -c 'Enabled: yes' || true)
echo "PhaseA outputs_before_rudder: ${ENABLED0} enabled"
[ "${ENABLED0}" -eq 0 ] || { echo "ERROR: expected 0 enabled outputs before rudder startup, got ${ENABLED0}"; exit 1; }

"${RUDDER_BIN}" >"${RUDDER0_LOG}" 2>&1 &
RUDDER0_PID=$!
sleep 2
kill -0 "${RUDDER0_PID}" || { echo "rudder died at 0-output startup"; cat "${RUDDER0_LOG}"; exit 1; }
gdbus call --session -d sm.puri.OSK0 -o /sm/puri/OSK0 -m sm.puri.OSK0.SetVisible true >/dev/null || true
sleep 0.5
kill -0 "${RUDDER0_PID}" || { echo "rudder died on SetVisible during 0-output"; cat "${RUDDER0_LOG}"; exit 1; }
echo "PhaseA zero_output_startup: rudder=ok"

wlr-randr --output HEADLESS-1 --on
sleep 1.5
gdbus call --session -d sm.puri.OSK0 -o /sm/puri/OSK0 -m sm.puri.OSK0.SetVisible true >/dev/null
sleep 1
VIS0=$(busctl --user get-property sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 Visible || true)
echo "PhaseA after_output_on_Visible: ${VIS0}"

kill "${RUDDER0_PID}" 2>/dev/null || true
wait "${RUDDER0_PID}" 2>/dev/null || true
RUDDER0_PID=""
kill "${KEEL0_PID}" 2>/dev/null || true
wait "${KEEL0_PID}" 2>/dev/null || true
KEEL0_PID=""
rm -f "${RUN}/wayland-0" "${RUN}/wayland-0.lock"

K0C=$(count_match "CRITICAL" "${KEEL0_LOG}")
R0C=$(count_match "CRITICAL" "${RUDDER0_LOG}")
R0BP=$(count_match "Broken pipe" "${RUDDER0_LOG}")
K0CTO=$(count_match "configures pending" "${KEEL0_LOG}")
K0CC=$(count_match "error in client communication" "${KEEL0_LOG}")
if [ "${VIS0}" != "b true" ] || [ "${K0C}" -ne 0 ] || [ "${R0C}" -ne 0 ] || [ "${R0BP}" -ne 0 ] || [ "${K0CTO}" -ne 0 ] || [ "${K0CC}" -ne 0 ]; then
	echo "PHASE_A_FAIL VIS0='${VIS0}' K0C=${K0C} R0C=${R0C} R0BP=${R0BP} K0CTO=${K0CTO} K0CC=${K0CC}"
	echo "=== KEEL0 LOG ==="; cat "${KEEL0_LOG}"
	echo "=== RUDDER0 LOG ==="; cat "${RUDDER0_LOG}"
	exit 1
fi

echo "=== Phase B: ${DEBS_LABEL} packaged keel+deck+rudder ${CYCLES}-cycle 2-output off(0 outputs)/on ==="
KEEL_LOG="${RUN}/keel.log"
DECK_LOG="${RUN}/deck.log"
RUDDER_LOG="${RUN}/rudder.log"
export WLR_HEADLESS_OUTPUTS=2

"${KEEL_BIN}" >"${KEEL_LOG}" 2>&1 &
KEEL_PID=$!
for _i in $(seq 1 40); do
	[ -S "${RUN}/wayland-0" ] && break
	sleep 0.25
done
[ -S "${RUN}/wayland-0" ] || { echo "NO WAYLAND SOCKET (Phase B)"; cat "${KEEL_LOG}"; exit 1; }

"${DECK_BIN}" --unlocked >"${DECK_LOG}" 2>&1 &
DECK_PID=$!
"${RUDDER_BIN}" >"${RUDDER_LOG}" 2>&1 &
RUDDER_PID=$!
sleep 3

status_line() {
	local k=dead d=dead r=dead
	kill -0 "${KEEL_PID}" 2>/dev/null && k=ok
	kill -0 "${DECK_PID}" 2>/dev/null && d=ok
	kill -0 "${RUDDER_PID}" 2>/dev/null && r=ok
	echo "keel=${k} deck=${d} rudder=${r}"
}

DEAD_DURING_CYCLE=0
check_alive_step() {
	local label="$1" st
	st=$(status_line)
	echo "${label}: ${st}"
	case "${st}" in
		*dead*) DEAD_DURING_CYCLE=1 ;;
	esac
}

check_alive_step "initial"
SETVIS_CYCLE=$(( (CYCLES + 1) / 2 ))
for c in $(seq 1 "${CYCLES}"); do
	wlr-randr --output HEADLESS-1 --off --output HEADLESS-2 --off
	sleep 0.8
	check_alive_step "cycle${c}_after_off(0_outputs)"
	if [ "${c}" -eq "${SETVIS_CYCLE}" ]; then
		gdbus call --session -d sm.puri.OSK0 -o /sm/puri/OSK0 -m sm.puri.OSK0.SetVisible true >/dev/null || true
		sleep 0.4
	fi
	wlr-randr --output HEADLESS-1 --on --output HEADLESS-2 --on
	sleep 1.2
	check_alive_step "cycle${c}_after_on"
done

gdbus call --session -d sm.puri.OSK0 -o /sm/puri/OSK0 -m sm.puri.OSK0.SetVisible true >/dev/null || true
sleep 1
VIS_TRUE=$(busctl --user get-property sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 Visible || true)
gdbus call --session -d sm.puri.OSK0 -o /sm/puri/OSK0 -m sm.puri.OSK0.SetVisible false >/dev/null || true
sleep 0.5
VIS_FALSE=$(busctl --user get-property sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 Visible || true)
gdbus call --session -d sm.puri.OSK0 -o /sm/puri/OSK0 -m sm.puri.OSK0.SetVisible true >/dev/null || true
sleep 1
VIS_RETRUE=$(busctl --user get-property sm.puri.OSK0 /sm/puri/OSK0 sm.puri.OSK0 Visible || true)

echo "VIS_TOGGLE: ${VIS_TRUE} -> ${VIS_FALSE} -> ${VIS_RETRUE}"
FIN="keel=$(kill -0 "${KEEL_PID}" 2>/dev/null && echo ok || echo dead) rudder=$(kill -0 "${RUDDER_PID}" 2>/dev/null && echo ok || echo dead) deck=$(kill -0 "${DECK_PID}" 2>/dev/null && echo ok || echo dead)"
echo "FINAL_STATUS: ${FIN}"

KC=$(count_match "CRITICAL" "${KEEL_LOG}")
DC=$(count_match "CRITICAL" "${DECK_LOG}")
RC=$(count_match "CRITICAL" "${RUDDER_LOG}")
RBP=$(count_match "Broken pipe" "${RUDDER_LOG}")
DBP=$(count_match "Broken pipe" "${DECK_LOG}")
KCTO=$(count_match "configures pending" "${KEEL_LOG}")
KCC=$(count_match "error in client communication" "${KEEL_LOG}")

echo "KEEL_CRITICAL_COUNT=${KC} DECK_CRITICAL_COUNT=${DC} RUDDER_CRITICAL_COUNT=${RC} RUDDER_BROKEN_PIPE=${RBP} DECK_BROKEN_PIPE=${DBP} KEEL_CFG_TIMEOUT=${KCTO} KEEL_CLIENT_ERR=${KCC}"

if [ "${DEAD_DURING_CYCLE}" -ne 0 ] || \
   ! kill -0 "${KEEL_PID}" 2>/dev/null || \
   ! kill -0 "${DECK_PID}" 2>/dev/null || \
   ! kill -0 "${RUDDER_PID}" 2>/dev/null || \
   [ "${VIS_TRUE}" != "b true" ] || \
   [ "${VIS_FALSE}" != "b false" ] || \
   [ "${VIS_RETRUE}" != "b true" ] || \
   [ "${KC}" -ne 0 ] || [ "${DC}" -ne 0 ] || [ "${RC}" -ne 0 ] || \
   [ "${RBP}" -ne 0 ] || [ "${DBP}" -ne 0 ] || \
   [ "${KCTO}" -ne 0 ] || [ "${KCC}" -ne 0 ]; then
	echo "=== KEEL LOG ==="; cat "${KEEL_LOG}"
	echo "=== DECK LOG ==="; cat "${DECK_LOG}"
	echo "=== RUDDER LOG ==="; cat "${RUDDER_LOG}"
	exit 1
fi

echo "HEADLESS_E2E_PASS debs=${DEBS_LABEL} cycles=${CYCLES}"
EOF
sudo -n chmod +x "${WORK_HOST}/run_inner.sh"

if ! mountpoint -q "${CHROOT_DIR}/proc" 2>/dev/null; then
	sudo -n mount --bind /proc "${CHROOT_DIR}/proc"
	MOUNTED_PROC=1
fi
if ! mountpoint -q "${CHROOT_DIR}/sys" 2>/dev/null; then
	sudo -n mount --bind /sys "${CHROOT_DIR}/sys"
	MOUNTED_SYS=1
fi
if ! mountpoint -q "${CHROOT_DIR}/dev/pts" 2>/dev/null; then
	sudo -n mount --bind /dev/pts "${CHROOT_DIR}/dev/pts"
	MOUNTED_DEVPTS=1
fi

DEBS_LABEL=$(basename "${DEBS_DIR}")
set +e
sudo -n chroot "${CHROOT_DIR}" /bin/bash -lc '
	set -euo pipefail
	WORK_REL="$1"
	CYCLES="$2"
	DEBS_LABEL="$3"
	ROOT="${WORK_REL}/root"
	RUN="${WORK_REL}/run"
	SCHEMAS="${WORK_REL}/schemas"
	chmod 0700 "${RUN}"
	for d in "${WORK_REL}"/debs/*.deb; do
		dpkg-deb -x "${d}" "${ROOT}"
	done
	mkdir -p "${SCHEMAS}"
	cp -a /usr/share/glib-2.0/schemas/*.xml "${SCHEMAS}/" 2>/dev/null || true
	cp -a "${ROOT}/usr/share/glib-2.0/schemas/"*.xml "${SCHEMAS}/" 2>/dev/null || true
	cp -a "${ROOT}/usr/share/glib-2.0/schemas/"*.gschema.override "${SCHEMAS}/" 2>/dev/null || true
	glib-compile-schemas "${SCHEMAS}"
	dbus-run-session -- "${WORK_REL}/run_inner.sh" "${WORK_REL}" "${CYCLES}" "${DEBS_LABEL}"
' _ "${WORK_REL}" "${CYCLES}" "${DEBS_LABEL}"
CHROOT_RC=$?
set -e

if [ -n "${LOG_DIR}" ]; then
	for lf in keel0.log rudder0.log keel.log deck.log rudder.log; do
		if sudo -n test -f "${WORK_HOST}/run/${lf}"; then
			sudo -n cp -f "${WORK_HOST}/run/${lf}" "${LOG_DIR}/${DEBS_LABEL}-${lf}"
			sudo -n chown "$(id -u):$(id -g)" "${LOG_DIR}/${DEBS_LABEL}-${lf}"
		fi
	done
fi

exit "${CHROOT_RC}"
