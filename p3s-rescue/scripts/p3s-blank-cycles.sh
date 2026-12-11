#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-blank-cycles.sh — Host-driven SSH blank/wake cycle acceptance harness
# for display gray-after-blank & DCS 0x28/0x29 verification on p3s / mb011 (#129).
#
# Executes repeatable display blank/wake cycles over SSH (optionally preceded
# by a long initial blank >600s) and checks per cycle:
#   - Blanked state: DRM connector dpms != On, bl_power=4, actual_brightness=0
#   - Wake state & latency: wlr-randr Enabled=yes, dpms=On, bl_power=0,
#     actual_brightness>0, time from wake command to dpms=On and
#     actual_brightness>0 against --wake-threshold-ms (default: 3000 ms)
#   - Compositor/shell liveness: /usr/bin/keel and /usr/libexec/deck still running
#   - Interrupt counters: s6sy761 touch IRQ (same source as p3s-touch-accept.sh;
#     no physical touch => UNTESTED, never claimed as PASS/FAIL) and
#     s2mps23-pwrkey PMIC IRQ (synthetic uinput KEY_POWER is clearly separated
#     and never claimed to exercise PMIC hardware)
#   - Kernel health: new exynos-dsim-backlight messages (DCS 0x28/0x29 warnings,
#     INTSRC errors, FIFO timeouts => DCS_ERROR)
# After all cycles:
#   - boot_id unchanged, pstore delta 0, zero new keel/deck coredumps
#   - Restores awake display on every exit path (EXIT/INT/TERM/HUP)
#   - Streams host + remote logs continuously so partial progress survives SSH drops
#
# Usage:
#   p3s-rescue/scripts/p3s-blank-cycles.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run                Validate options & print plan without SSH (default)
#   --run                    Execute blank/wake cycle acceptance over SSH
#   --host [USER@]HOST       Target SSH host (default: 192.168.178.155)
#   --user USER              SSH user if target omits USER@ (default: rescue)
#   --port PORT              SSH port (default: 22)
#   --identity KEY           SSH private key path
#   --known-hosts PATH       Custom known_hosts file for SSH verification
#   --log FILE               Write streamed host log to FILE
#   --cycles N               Short cycles to run (1..200, default: 20)
#   --blank-secs N           Blank hold duration per cycle (1..900, default: 3)
#   --first-blank-secs N     Optional initial long blank duration (0..3600, default: 0)
#   --wake                   Wake via wlr-randr --output <out> --on (default)
#   --wake-power-key         Wake by injecting synthetic KEY_POWER (0x74) via
#                            temporary /dev/uinput device (python3 as root)
#   --wake-threshold-ms N    Max allowed wake latency in ms (100..60000, default: 3000)
#   --wake-poll-ms N         Max wake poll timeout in ms (500..60000, default: 6000)
#   -h, --help               Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK or BLANK_CYCLES_OK (BLANK_CYCLES_RESULT=PASS)
#   1 = BLANK_CYCLES_FAIL (SSH, preflight, wake failure, keel/deck stop/coredump,
#       boot_id drift, pstore growth, incomplete cycles, marker error)
#   2 = invalid CLI usage
#   3 = BLANK_CYCLES_SYNC_FAIL (BLANK_CYCLES_RESULT=SYNC_FAIL: dpms/bl_power/DBV0
#       not reached during blank)
#   4 = BLANK_CYCLES_SLOW_WAKE (BLANK_CYCLES_RESULT=SLOW_WAKE: wake exceeded
#       --wake-threshold-ms)
#   5 = BLANK_CYCLES_DCS_ERROR (BLANK_CYCLES_RESULT=DCS_ERROR: new kernel DSIM
#       DCS 0x28/0x29 warning, INTSRC error, or FIFO timeout)

set -euo pipefail

# Pure classifier shared identically between remote payload (via `declare -f`)
# and host-only unit tests (`P3S_BLANK_CYCLES_SOURCE_ONLY=1`).
p3s_blank_cycles_classify_facts() {
	local boot_match="${1:-0}"
	local pstore_delta="${2:-999}"
	local coredump_delta="${3:-999}"
	local dcs_err_count="${4:-0}"
	local baseline_awake_ok="${5:-0}"
	local wake_fail_count="${6:-0}"
	local session_fail_count="${7:-0}"
	local sync_fail_count="${8:-0}"
	local slow_wake_count="${9:-0}"
	local cycles_completed="${10:-0}"
	local cycles_expected="${11:-1}"
	local wake_mode="${12:-wlr-randr}"
	local max_dpms_ms="${13:--1}"
	local max_br_ms="${14:--1}"
	local threshold_ms="${15:-3000}"
	local touch_status="${16:-UNTESTED}"
	local pwrkey_status="${17:-UNTESTED}"

	local val=""
	for val in "${pstore_delta}" "${coredump_delta}"; do
		case "${val}" in
		''|*[!0-9-]*)
			echo "BLANK_CYCLES_RESULT=FAIL stage=post_meta reason=invalid_delta val=${val}"
			return 0
			;;
		esac
	done
	for val in "${dcs_err_count}" "${wake_fail_count}" "${session_fail_count}" "${sync_fail_count}" "${slow_wake_count}" "${cycles_completed}" "${cycles_expected}"; do
		case "${val}" in
		''|*[!0-9]*)
			echo "BLANK_CYCLES_RESULT=FAIL stage=verify reason=invalid_counter val=${val}"
			return 0
			;;
		esac
	done

	if [ "${boot_match}" != "1" ]; then
		echo "BLANK_CYCLES_RESULT=FAIL stage=boot_id reason=boot_id_changed"
		return 0
	fi
	if [ "${pstore_delta}" -ne 0 ]; then
		echo "BLANK_CYCLES_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=${pstore_delta}"
		return 0
	fi
	if [ "${coredump_delta}" -ne 0 ]; then
		echo "BLANK_CYCLES_RESULT=FAIL stage=coredump reason=new_keel_or_deck_coredump coredump_delta=${coredump_delta}"
		return 0
	fi
	if [ "${dcs_err_count}" -gt 0 ]; then
		echo "BLANK_CYCLES_RESULT=DCS_ERROR stage=dmesg reason=exynos_dsim_dcs_error dcs_err_count=${dcs_err_count} cycles=${cycles_completed}"
		return 0
	fi
	if [ "${baseline_awake_ok}" != "1" ]; then
		echo "BLANK_CYCLES_RESULT=FAIL stage=preflight reason=baseline_not_awake"
		return 0
	fi
	if [ "${session_fail_count}" -gt 0 ]; then
		echo "BLANK_CYCLES_RESULT=FAIL stage=session reason=keel_or_deck_not_running session_fail_count=${session_fail_count}"
		return 0
	fi
	if [ "${wake_fail_count}" -gt 0 ]; then
		echo "BLANK_CYCLES_RESULT=FAIL stage=wake reason=display_failed_to_wake wake_fail_count=${wake_fail_count} cycles=${cycles_completed}"
		return 0
	fi
	if [ "${cycles_expected}" -le 0 ] || [ "${cycles_completed}" -ne "${cycles_expected}" ]; then
		echo "BLANK_CYCLES_RESULT=FAIL stage=cycles reason=incomplete_cycles completed=${cycles_completed} expected=${cycles_expected}"
		return 0
	fi
	if [ "${sync_fail_count}" -gt 0 ]; then
		echo "BLANK_CYCLES_RESULT=SYNC_FAIL stage=blank_sync reason=dbv0_or_dpms_off_not_reached sync_fail_count=${sync_fail_count} cycles=${cycles_completed}"
		return 0
	fi
	if [ "${slow_wake_count}" -gt 0 ]; then
		echo "BLANK_CYCLES_RESULT=SLOW_WAKE stage=wake reason=wake_exceeded_threshold slow_wake_count=${slow_wake_count} max_dpms_ms=${max_dpms_ms} max_br_ms=${max_br_ms} threshold_ms=${threshold_ms} wake_mode=${wake_mode}"
		return 0
	fi

	echo "BLANK_CYCLES_RESULT=PASS reason=all_cycles_awake_and_clean cycles=${cycles_completed} wake_mode=${wake_mode} max_dpms_ms=${max_dpms_ms} max_br_ms=${max_br_ms} threshold_ms=${threshold_ms} physical_touch=${touch_status} physical_pwrkey=${pwrkey_status}"
	return 0
}

if [ "${P3S_BLANK_CYCLES_SOURCE_ONLY:-0}" = "1" ]; then
	# shellcheck disable=SC2317
	return 0 2>/dev/null || exit 0
fi

# shellcheck source=p3s-data-root.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/p3s-data-root.sh"

DEFAULT_LOG_DIR="$(p3s_mb011_path "build/display129-logs")"
LOG_DIR="${P3S_BLANK_CYCLES_LOG_DIR:-${DEFAULT_LOG_DIR}}"
TARGET_ARG="${P3S_SSH_HOST:-192.168.178.155}"
TARGET_SET=0
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
MODE="dry-run"
CYCLES="${P3S_BLANK_CYCLES:-20}"
BLANK_SECS="${P3S_BLANK_SECS:-3}"
FIRST_BLANK_SECS="${P3S_FIRST_BLANK_SECS:-0}"
WAKE_MODE="${P3S_BLANK_WAKE_MODE:-wlr-randr}"
WAKE_THRESHOLD_MS="${P3S_BLANK_WAKE_THRESHOLD_MS:-3000}"
WAKE_POLL_MS="${P3S_BLANK_WAKE_POLL_MS:-6000}"
LOG_FILE=""

usage() {
	sed -n '2,57p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

check_uint_range() {
	local flag="$1" val="$2" min="$3" max="$4"
	case "${val}" in
	''|*[!0-9]*)
		echo "ERROR: invalid ${flag}: ${val}" >&2
		exit 2
		;;
	esac
	if [ "${val}" -lt "${min}" ] || [ "${val}" -gt "${max}" ]; then
		echo "ERROR: ${flag} must be between ${min} and ${max} (got ${val})" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run)           MODE="dry-run"; shift ;;
	--run)               MODE="run"; shift ;;
	--host)              require_arg $# "$1"; TARGET_ARG="$2"; TARGET_SET=1; shift 2 ;;
	--user)              require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)              require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)          require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts)       require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--log)               require_arg $# "$1"; LOG_FILE="$2"; shift 2 ;;
	--cycles)            require_arg $# "$1"; CYCLES="$2"; shift 2 ;;
	--blank-secs)        require_arg $# "$1"; BLANK_SECS="$2"; shift 2 ;;
	--first-blank-secs)  require_arg $# "$1"; FIRST_BLANK_SECS="$2"; shift 2 ;;
	--wake)              WAKE_MODE="wlr-randr"; shift ;;
	--wake=wlr-randr)    WAKE_MODE="wlr-randr"; shift ;;
	--wake=power-key)    WAKE_MODE="power-key"; shift ;;
	--wake-power-key)    WAKE_MODE="power-key"; shift ;;
	--wake=*)            echo "ERROR: invalid --wake mode: ${1#--wake=}" >&2; exit 2 ;;
	--wake-threshold-ms) require_arg $# "$1"; WAKE_THRESHOLD_MS="$2"; shift 2 ;;
	--wake-poll-ms)      require_arg $# "$1"; WAKE_POLL_MS="$2"; shift 2 ;;
	-h|--help)           usage; exit 0 ;;
	--)                  shift; break ;;
	-*)                  echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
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

check_uint_range "--port" "${SSH_PORT}" 1 65535
check_uint_range "--cycles" "${CYCLES}" 1 200
check_uint_range "--blank-secs" "${BLANK_SECS}" 1 900
check_uint_range "--first-blank-secs" "${FIRST_BLANK_SECS}" 0 3600
check_uint_range "--wake-threshold-ms" "${WAKE_THRESHOLD_MS}" 100 60000
check_uint_range "--wake-poll-ms" "${WAKE_POLL_MS}" 500 60000

case "${WAKE_MODE}" in
wlr-randr|power-key) ;;
*)
	echo "ERROR: invalid WAKE_MODE=${WAKE_MODE}" >&2
	exit 2
	;;
esac

if [ "${WAKE_POLL_MS}" -lt "${WAKE_THRESHOLD_MS}" ]; then
	WAKE_POLL_MS="${WAKE_THRESHOLD_MS}"
fi

if [[ "${TARGET_ARG}" == *@* ]]; then
	SSH_TARGET="${TARGET_ARG}"
else
	SSH_TARGET="${SSH_USER}@${TARGET_ARG}"
fi

RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
if [ -z "${LOG_FILE}" ]; then
	LOG_FILE="${LOG_DIR}/blank-cycles-${RUN_STAMP}.log"
fi

if [ "${MODE}" = "dry-run" ]; then
	echo "PLAN: ssh ${SSH_TARGET} blank/wake cycle acceptance (#129)"
	if [ "${FIRST_BLANK_SECS}" -gt 0 ]; then
		echo "PLAN: initial long blank (${FIRST_BLANK_SECS}s) followed by ${CYCLES} short cycles (${BLANK_SECS}s each)"
	else
		echo "PLAN: ${CYCLES} blank/wake cycles (${BLANK_SECS}s each)"
	fi
	echo "PLAN: wake_mode=${WAKE_MODE} wake_threshold_ms=${WAKE_THRESHOLD_MS} wake_poll_ms=${WAKE_POLL_MS}"
	echo "PLAN: per-cycle checks: dpms/bl_power/actual_brightness, wake latencies, keel+deck liveness, s6sy761/s2mps23-pwrkey IRQ counters, new exynos-dsim-backlight messages"
	echo "PLAN: post-check: boot_id unchanged, pstore delta=0, zero new keel/deck coredumps, display restored awake"
	echo "PLAN: stream durable log to ${LOG_FILE} (plus remote /var/tmp backup)"
	echo "DRY_RUN_OK target=${SSH_TARGET} cycles=${CYCLES} blank_secs=${BLANK_SECS} first_blank_secs=${FIRST_BLANK_SECS} wake_mode=${WAKE_MODE} wake_threshold_ms=${WAKE_THRESHOLD_MS}"
	exit 0
fi

SSH_OPTS=(
	-p "${SSH_PORT}"
	-o BatchMode=yes
	-o ConnectTimeout=10
	-o ServerAliveInterval=30
	-o ServerAliveCountMax=6
	-o StrictHostKeyChecking=accept-new
)
if [ -n "${SSH_IDENTITY}" ]; then
	SSH_OPTS+=(-i "${SSH_IDENTITY}" -o IdentitiesOnly=yes)
fi
if [ -n "${KNOWN_HOSTS}" ]; then
	SSH_OPTS+=(-o "UserKnownHostsFile=${KNOWN_HOSTS}")
fi

mkdir -p "$(dirname -- "${LOG_FILE}")"

CLASSIFY_FN=$(declare -f p3s_blank_cycles_classify_facts)
REMOTE_PAYLOAD=$(cat <<EOF
set -euo pipefail
export PATH="\${PATH}:/sbin:/usr/sbin"
CYCLES=${CYCLES}
BLANK_SECS=${BLANK_SECS}
FIRST_BLANK_SECS=${FIRST_BLANK_SECS}
WAKE_MODE="${WAKE_MODE}"
WAKE_THRESHOLD_MS=${WAKE_THRESHOLD_MS}
WAKE_POLL_MS=${WAKE_POLL_MS}
RUN_STAMP="${RUN_STAMP}"
SYS_ROOT="\${P3S_TEST_SYS_ROOT:-}"
PROC_DIR="\${P3S_TEST_PROC_DIR:-/proc}"
UINPUT_DEV="\${P3S_TEST_UINPUT_DEV:-/dev/uinput}"
WAKE_CMD="\${P3S_BLANK_WAKE_CMD:-}"
REMOTE_LOG_DIR="\${P3S_TEST_REMOTE_LOG_DIR:-/var/tmp}"
${CLASSIFY_FN}
EOF
cat <<'REMOTE_EOF'

RT_DIR=""
WL_DISP=""
WL_OUT=""
DPMS_PATH=""
BL_DIR=""
DMESG_SEEN_FILE=""
DMESG_FILTER_PY=""
REMOTE_LOG=""

log_line() {
	printf '%s\n' "$*"
	if [ -n "${REMOTE_LOG}" ]; then
		printf '%s\n' "$*" >> "${REMOTE_LOG}" 2>/dev/null || true
	fi
}

cleanup_restore() {
	set +e
	if [ -n "${RT_DIR}" ] && [ -n "${WL_DISP}" ] && [ -n "${WL_OUT}" ] && command -v wlr-randr >/dev/null 2>&1; then
		XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
	fi
	if [ -n "${DMESG_SEEN_FILE}" ] && [ -f "${DMESG_SEEN_FILE}" ]; then
		rm -f "${DMESG_SEEN_FILE}" 2>/dev/null || true
	fi
	if [ -n "${DMESG_FILTER_PY}" ] && [ -f "${DMESG_FILTER_PY}" ]; then
		rm -f "${DMESG_FILTER_PY}" 2>/dev/null || true
	fi
}
trap cleanup_restore EXIT INT TERM HUP

run_priv() {
	if [ -n "${SYS_ROOT}" ] || [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
		"$@"
	else
		sudo -n "$@"
	fi
}

read_one() {
	if [ -r "$1" ]; then
		tr -d '[:space:]' < "$1"
	else
		echo "missing"
	fi
}

touch_irq_sum() {
	# Match exact touch IRQ source used by p3s-touch-accept.sh
	if [ -r "${SYS_ROOT}/proc/interrupts" ]; then
		awk '/s6sy761/ { s=0; for (i=2; i<=NF; i++) if ($i ~ /^[0-9]+$/) s+=$i; else break; print s; found=1; exit } END { if (!found) print -1 }' "${SYS_ROOT}/proc/interrupts" 2>/dev/null
	else
		echo -1
	fi
}

pwrkey_irq_sum() {
	if [ -r "${SYS_ROOT}/proc/interrupts" ]; then
		awk '/s2mps23-pwrkey|pwrkey/ { s=0; for (i=2; i<=NF; i++) if ($i ~ /^[0-9]+$/) s+=$i; else break; sum+=s; found=1 } END { if (!found) print -1; else print sum+0 }' "${SYS_ROOT}/proc/interrupts" 2>/dev/null
	else
		echo -1
	fi
}

find_session_pids() {
	if [ -n "${SYS_ROOT}" ] && [ -r "${SYS_ROOT}/session_pids" ]; then
		cat "${SYS_ROOT}/session_pids"
		return 0
	fi
	local keel_pid="" deck_pid="" proc_exe="" exe="" pid=""
	for proc_exe in "${PROC_DIR}"/[0-9]*/exe; do
		[ -e "${proc_exe}" ] || continue
		exe=$(readlink -f "${proc_exe}" 2>/dev/null || sudo -n readlink -f "${proc_exe}" 2>/dev/null || true)
		pid=${proc_exe#"${PROC_DIR}/"}
		pid=${pid%/exe}
		case "${exe}" in
		/usr/bin/keel)     keel_pid="${pid}" ;;
		/usr/libexec/deck) deck_pid="${pid}" ;;
		esac
	done
	printf '%s %s\n' "${keel_pid:-none}" "${deck_pid:-none}"
}

inject_uinput_power_key_and_poll() {
	local dpms_path="$1" abr_path="$2" poll_ms="$3" threshold_ms="$4"
	run_priv python3 - "${UINPUT_DEV}" "${dpms_path}" "${abr_path}" "${poll_ms}" "${threshold_ms}" <<'PYEOF'
import fcntl, os, struct, sys, time

dev, dpms_path, abr_path, poll_ms, _ = (
    sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
)

def _IOC(d, t, nr, sz): return (d << 30) | (sz << 16) | (ord(t) << 8) | nr
def _IOW(t, nr, sz): return _IOC(1, t, nr, sz)

UI_DEV_CREATE = _IOC(0, 'U', 1, 0)
UI_DEV_DESTROY = _IOC(0, 'U', 2, 0)
UI_DEV_SETUP = _IOW('U', 3, 92)
UI_SET_EVBIT = _IOW('U', 100, 4)
UI_SET_KEYBIT = _IOW('U', 101, 4)
KEY_POWER = 0x74  # 116

def read_s(p):
    try:
        with open(p, "r", encoding="ascii", errors="ignore") as f:
            return f.read().strip()
    except OSError:
        return ""

fd = os.open(dev, os.O_WRONLY | os.O_NONBLOCK)
dpms_ms = -1
br_ms = -1
try:
    fcntl.ioctl(fd, UI_SET_EVBIT, 0x00)
    fcntl.ioctl(fd, UI_SET_EVBIT, 0x01)
    fcntl.ioctl(fd, UI_SET_KEYBIT, KEY_POWER)
    fcntl.ioctl(fd, UI_DEV_SETUP, struct.pack("<HHHH80sI", 0x06, 0x1234, 0x567a, 1, b"p3s-wake-pwrkey", 0))
    fcntl.ioctl(fd, UI_DEV_CREATE)
    time.sleep(0.15)
    def emit(t, c, v):
        os.write(fd, struct.pack("<qqHHi", 0, 0, t, c, v))
    t0 = time.monotonic_ns()
    emit(0x01, KEY_POWER, 1)
    emit(0x00, 0, 0)
    time.sleep(0.05)
    emit(0x01, KEY_POWER, 0)
    emit(0x00, 0, 0)

    deadline = t0 + poll_ms * 1_000_000
    while True:
        elapsed_ms = (time.monotonic_ns() - t0) // 1_000_000
        if dpms_ms < 0 and read_s(dpms_path) == "On":
            dpms_ms = elapsed_ms
        if br_ms < 0:
            abr_s = read_s(abr_path)
            if abr_s.isdigit() and int(abr_s) > 0:
                br_ms = elapsed_ms
        if dpms_ms >= 0 and br_ms >= 0:
            break
        if time.monotonic_ns() >= deadline:
            break
        time.sleep(0.02)
finally:
    try:
        fcntl.ioctl(fd, UI_DEV_DESTROY)
    finally:
        os.close(fd)

print(f"{dpms_ms} {br_ms}")
PYEOF
}

poll_wake_sysfs() {
	local dpms_path="$1" abr_path="$2" poll_ms="$3" t0_ns="$4"
	python3 - "${dpms_path}" "${abr_path}" "${poll_ms}" "${t0_ns}" <<'PYEOF'
import sys, time

dpms_path, abr_path, poll_ms, t0_ns = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])

def read_s(p):
    try:
        with open(p, "r", encoding="ascii", errors="ignore") as f:
            return f.read().strip()
    except OSError:
        return ""

dpms_ms = -1
br_ms = -1
deadline = time.monotonic_ns() + poll_ms * 1_000_000
while True:
    elapsed_ms = (time.monotonic_ns() - t0_ns) // 1_000_000
    if dpms_ms < 0 and read_s(dpms_path) == "On":
        dpms_ms = elapsed_ms
    if br_ms < 0:
        abr_s = read_s(abr_path)
        if abr_s.isdigit() and int(abr_s) > 0:
            br_ms = elapsed_ms
    if dpms_ms >= 0 and br_ms >= 0:
        break
    if time.monotonic_ns() >= deadline:
        break
    time.sleep(0.02)

print(f"{dpms_ms} {br_ms}")
PYEOF
}

count_coredump_files() {
	if [ -d "${SYS_ROOT}/var/lib/systemd/coredump" ]; then
		{ run_priv find "${SYS_ROOT}/var/lib/systemd/coredump" -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]'
	else
		echo 0
	fi
}

count_journal_coredumps_since() {
	local since_utc="$1"
	if ! command -v journalctl >/dev/null 2>&1; then
		echo 0
		return 0
	fi
	local lines
	lines=$(run_priv journalctl _COMM=systemd-coredump --since "${since_utc}" --no-pager 2>/dev/null | grep -iE 'keel|deck' || true)
	if [ -z "${lines}" ]; then
		echo 0
	else
		printf '%s\n' "${lines}" | wc -l | tr -d '[:space:]'
	fi
}

STAGE="preflight"
mkdir -p "${REMOTE_LOG_DIR}" 2>/dev/null || true
REMOTE_LOG="${REMOTE_LOG_DIR}/p3s-blank-cycles-${RUN_STAMP}.log"
: > "${REMOTE_LOG}" 2>/dev/null || REMOTE_LOG=""

BOOT_BEFORE=$(cat "${SYS_ROOT}/proc/sys/kernel/random/boot_id")
PSTORE_BEFORE=$({ run_priv find "${SYS_ROOT}/sys/fs/pstore" -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')
COREDUMP_FILES_BEFORE=$(count_coredump_files)
UPTIME_SECS=$(awk '{print int($1)}' "${SYS_ROOT}/proc/uptime")
TEST_START_UTC=$(date -u +%Y-%m-%d\ %H:%M:%S)
log_line "META_BEFORE: kernel=$(uname -r) uptime=${UPTIME_SECS}s boot_before=${BOOT_BEFORE} pstore_before=${PSTORE_BEFORE} coredump_files_before=${COREDUMP_FILES_BEFORE} start_utc=${TEST_START_UTC} remote_log=${REMOTE_LOG:-none}"

for p in "${SYS_ROOT}"/sys/class/drm/card*-*/dpms; do
	[ -e "$p" ] || continue
	if [ "$(read_one "$(dirname -- "$p")/status")" = "connected" ]; then
		DPMS_PATH="$p"
		break
	fi
done
if [ -z "${DPMS_PATH}" ]; then
	log_line "BLANK_CYCLES_ERR stage=${STAGE} rc=1: no connected DRM connector dpms sysfs node"
	exit 1
fi

BL_DIR="${SYS_ROOT}/sys/class/backlight/s6e3had-backlight"
if [ ! -d "${BL_DIR}" ]; then
	log_line "BLANK_CYCLES_ERR stage=${STAGE} rc=1: missing ${BL_DIR}"
	exit 1
fi

UID_NUM=$(id -u rescue 2>/dev/null || id -u)
RT_DIR="${SYS_ROOT}/run/user/${UID_NUM}"
for s in "${RT_DIR}"/wayland-[0-9]*; do
	[ -S "$s" ] || continue
	WL_DISP=$(basename -- "$s")
	break
done
if [ -z "${WL_DISP}" ]; then
	log_line "BLANK_CYCLES_ERR stage=${STAGE} rc=1: no Wayland socket under ${RT_DIR}"
	exit 1
fi
if ! command -v wlr-randr >/dev/null 2>&1; then
	log_line "BLANK_CYCLES_ERR stage=${STAGE} rc=1: wlr-randr missing"
	exit 1
fi
WLR_OUT=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
WL_OUT=$(awk '/^[^[:space:]]/ { print $1; exit }' <<< "${WLR_OUT}")
if [ -z "${WL_OUT}" ]; then
	log_line "BLANK_CYCLES_ERR stage=${STAGE} rc=1: no output reported by wlr-randr"
	exit 1
fi

if [ "${WAKE_MODE}" = "power-key" ] && [ -z "${WAKE_CMD}" ] && [ ! -e "${UINPUT_DEV}" ]; then
	log_line "BLANK_CYCLES_ERR stage=${STAGE} rc=1: --wake-power-key requires ${UINPUT_DEV}"
	exit 1
fi

# Capture baseline dmesg lines from exynos-dsim-backlight so only NEW messages count.
DMESG_SEEN_FILE=$(mktemp /tmp/p3s-dmsg-seen.XXXXXX)
DMESG_FILTER_PY=$(mktemp /tmp/p3s-dmesg-filter.XXXXXX.py)
cat > "${DMESG_FILTER_PY}" <<'PYEOF'
import re, sys

seen_path, out_path = sys.argv[1], sys.argv[2]
init_mode = (len(sys.argv) > 3 and sys.argv[3] == "--init")
lines = sys.stdin.read().splitlines()

# Ignore known benign boot banner even if timestamp formatting varies
BENIGN_RE = re.compile(r'Exynos DSIM0 DCS 0x51(?:\s*\+\s*0x28/0x29)?\s+backlight ready')
WATCH_RE = re.compile(r'exynos-dsim-backlight|DCS\s+0x(?:28|29|51)|DSIM0\s+.*(?:timeout|error)|INTSRC=|FIFOCTRL=', re.IGNORECASE)

if init_mode:
    with open(seen_path, "w", encoding="utf-8") as fh:
        for ln in lines:
            if WATCH_RE.search(ln):
                fh.write(ln + "\n")
    sys.exit(0)

try:
    with open(seen_path, "r", encoding="utf-8") as fh:
        seen = set(fh.read().splitlines())
except OSError:
    seen = set()

new_errs = []
for ln in lines:
    if not WATCH_RE.search(ln):
        continue
    if ln in seen:
        continue
    seen.add(ln)
    if not BENIGN_RE.search(ln):
        new_errs.append(ln)

with open(seen_path, "w", encoding="utf-8") as fh:
    for ln in sorted(seen):
        fh.write(ln + "\n")

with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(str(len(new_errs)) + "\n")

for ln in new_errs:
    print(f"DMESG_DCS_NEW_ERROR: {ln}")
PYEOF

INIT_DMESG=$(run_priv dmesg 2>/dev/null || true)
python3 "${DMESG_FILTER_PY}" "${DMESG_SEEN_FILE}" /dev/null --init <<< "${INIT_DMESG}"

STAGE="ensure_awake"
ENABLED_INIT=$(awk '/Enabled:/ { print tolower($2); exit }' <<< "${WLR_OUT}")
if [ "${ENABLED_INIT}" != "yes" ]; then
	XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
	sleep 1
fi
WLR_AWAKE=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
ENABLED_BASE=$(awk '/Enabled:/ { print tolower($2); exit }' <<< "${WLR_AWAKE}")
DPMS_BASE=$(read_one "${DPMS_PATH}")
BL_BASE=$(read_one "${BL_DIR}/bl_power")
ABR_BASE=$(read_one "${BL_DIR}/actual_brightness")

read -r BASE_KEEL_PID BASE_DECK_PID <<< "$(find_session_pids)"
BASE_SESSION_OK=0
if [ "${BASE_KEEL_PID}" != "none" ] && [ "${BASE_DECK_PID}" != "none" ]; then
	BASE_SESSION_OK=1
fi

BASELINE_AWAKE_OK=0
if [ "${ENABLED_BASE}" = "yes" ] && [ "${DPMS_BASE}" = "On" ] && [ "${BL_BASE}" = "0" ]; then
	case "${ABR_BASE}" in
	''|*[!0-9]*) ;;
	*) [ "${ABR_BASE}" -gt 0 ] && BASELINE_AWAKE_OK=1 ;;
	esac
fi

TOUCH_IRQ_RUN_START=$(touch_irq_sum)
PWRKEY_IRQ_RUN_START=$(pwrkey_irq_sum)
log_line "BASELINE: output=${WL_OUT} enabled=${ENABLED_BASE:-unknown} dpms=${DPMS_BASE} bl_power=${BL_BASE} actual_brightness=${ABR_BASE} awake_ok=${BASELINE_AWAKE_OK} keel_pid=${BASE_KEEL_PID} deck_pid=${BASE_DECK_PID} session_ok=${BASE_SESSION_OK} touch_irq_start=${TOUCH_IRQ_RUN_START} pwrkey_irq_start=${PWRKEY_IRQ_RUN_START}"

DCS_ERR_COUNT=0
WAKE_FAIL_COUNT=0
SESSION_FAIL_COUNT=0
SYNC_FAIL_COUNT=0
SLOW_WAKE_COUNT=0
CYCLES_COMPLETED=0
MAX_DPMS_MS=-1
MAX_BR_MS=-1
TOUCH_OBSERVED=0
TOUCH_MISSING=0
PWRKEY_OBSERVED=0
PWRKEY_MISSING=0
[ "${BASE_SESSION_OK}" -eq 0 ] && SESSION_FAIL_COUNT=$((SESSION_FAIL_COUNT + 1))

run_one_cycle() {
	local cyc_label="$1" cyc_kind="$2" hold_secs="$3"
	local rem=0 step=0

	XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --off >/dev/null 2>&1 || true

	if [ "${hold_secs}" -le 30 ]; then
		sleep "${hold_secs}"
	else
		rem="${hold_secs}"
		while [ "${rem}" -gt 0 ]; do
			step=30
			[ "${rem}" -lt 30 ] && step="${rem}"
			sleep "${step}"
			rem=$((rem - step))
			log_line "# BLANK_HOLD cycle=${cyc_label} kind=${cyc_kind} remaining_s=${rem}"
		done
	fi

	local b_dpms b_bl b_abr blank_sync_ok=0
	b_dpms=$(read_one "${DPMS_PATH}")
	b_bl=$(read_one "${BL_DIR}/bl_power")
	b_abr=$(read_one "${BL_DIR}/actual_brightness")
	if [ "${b_dpms}" != "On" ] && [ "${b_bl}" = "4" ] && [ "${b_abr}" = "0" ]; then
		blank_sync_ok=1
	else
		SYNC_FAIL_COUNT=$((SYNC_FAIL_COUNT + 1))
	fi

	local t_irq_before p_irq_before wake_source="wlr_randr_on" dpms_ms=-1 br_ms=-1
	t_irq_before=$(touch_irq_sum)
	p_irq_before=$(pwrkey_irq_sum)

	if [ -n "${WAKE_CMD}" ]; then
		if [ "${WAKE_MODE}" = "power-key" ]; then
			wake_source="synthetic_uinput_key_power"
		fi
		local t0_ns
		t0_ns=$(python3 -c 'import time; print(time.monotonic_ns())')
		"${WAKE_CMD}" "${WL_OUT}" "${WAKE_MODE}" >/dev/null 2>&1 || true
		read -r dpms_ms br_ms <<< "$(poll_wake_sysfs "${DPMS_PATH}" "${BL_DIR}/actual_brightness" "${WAKE_POLL_MS}" "${t0_ns}")"
	elif [ "${WAKE_MODE}" = "power-key" ]; then
		wake_source="synthetic_uinput_key_power"
		read -r dpms_ms br_ms <<< "$(inject_uinput_power_key_and_poll "${DPMS_PATH}" "${BL_DIR}/actual_brightness" "${WAKE_POLL_MS}" "${WAKE_THRESHOLD_MS}")"
	else
		local t0_ns
		t0_ns=$(python3 -c 'import time; print(time.monotonic_ns())')
		XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
		read -r dpms_ms br_ms <<< "$(poll_wake_sysfs "${DPMS_PATH}" "${BL_DIR}/actual_brightness" "${WAKE_POLL_MS}" "${t0_ns}")"
	fi

	local wlr_now w_enabled w_dpms w_bl w_abr wake_ok=0
	wlr_now=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
	w_enabled=$(awk '/Enabled:/ { print tolower($2); exit }' <<< "${wlr_now}")
	w_dpms=$(read_one "${DPMS_PATH}")
	w_bl=$(read_one "${BL_DIR}/bl_power")
	w_abr=$(read_one "${BL_DIR}/actual_brightness")
	if [ "${w_enabled}" = "yes" ] && [ "${w_dpms}" = "On" ] && [ "${w_bl}" = "0" ]; then
		case "${w_abr}" in
		''|*[!0-9]*) ;;
		*) [ "${w_abr}" -gt 0 ] && wake_ok=1 ;;
		esac
	fi
	if [ "${wake_ok}" -ne 1 ]; then
		WAKE_FAIL_COUNT=$((WAKE_FAIL_COUNT + 1))
	fi

	local slow_wake=0
	if [ "${wake_ok}" -eq 1 ]; then
		if [ "${dpms_ms}" -lt 0 ] || [ "${br_ms}" -lt 0 ] \
		   || [ "${dpms_ms}" -gt "${WAKE_THRESHOLD_MS}" ] || [ "${br_ms}" -gt "${WAKE_THRESHOLD_MS}" ]; then
			slow_wake=1
			SLOW_WAKE_COUNT=$((SLOW_WAKE_COUNT + 1))
		fi
		[ "${dpms_ms}" -gt "${MAX_DPMS_MS}" ] && MAX_DPMS_MS="${dpms_ms}"
		[ "${br_ms}" -gt "${MAX_BR_MS}" ] && MAX_BR_MS="${br_ms}"
	fi

	local cur_keel cur_deck keel_running=0 deck_running=0 pids_unchanged=0
	read -r cur_keel cur_deck <<< "$(find_session_pids)"
	[ "${cur_keel}" != "none" ] && keel_running=1
	[ "${cur_deck}" != "none" ] && deck_running=1
	if [ "${keel_running}" -eq 1 ] && [ "${deck_running}" -eq 1 ] \
	   && [ "${cur_keel}" = "${BASE_KEEL_PID}" ] && [ "${cur_deck}" = "${BASE_DECK_PID}" ]; then
		pids_unchanged=1
	else
		SESSION_FAIL_COUNT=$((SESSION_FAIL_COUNT + 1))
	fi

	local t_irq_after p_irq_after t_delta="missing" p_delta="missing" t_status="MISSING" p_status="MISSING"
	t_irq_after=$(touch_irq_sum)
	p_irq_after=$(pwrkey_irq_sum)
	if [ "${t_irq_before}" -ge 0 ] && [ "${t_irq_after}" -ge 0 ]; then
		t_delta=$((t_irq_after - t_irq_before))
		if [ "${t_delta}" -gt 0 ]; then
			t_status="OBSERVED"
			TOUCH_OBSERVED=1
		else
			t_status="UNTESTED"
		fi
	else
		TOUCH_MISSING=1
	fi
	if [ "${p_irq_before}" -ge 0 ] && [ "${p_irq_after}" -ge 0 ]; then
		p_delta=$((p_irq_after - p_irq_before))
		if [ "${p_delta}" -gt 0 ]; then
			p_status="OBSERVED"
			PWRKEY_OBSERVED=1
		elif [ "${WAKE_MODE}" = "power-key" ]; then
			p_status="UNTESTED_SYNTHETIC_UINPUT"
		else
			p_status="UNTESTED"
		fi
	else
		PWRKEY_MISSING=1
	fi

	local cur_dmesg err_file new_dcs_errs=0 err_lines=""
	err_file=$(mktemp /tmp/p3s-dcs-err.XXXXXX)
	cur_dmesg=$(run_priv dmesg 2>/dev/null || true)
	err_lines=$(python3 "${DMESG_FILTER_PY}" "${DMESG_SEEN_FILE}" "${err_file}" <<< "${cur_dmesg}")
	new_dcs_errs=$(tr -d '[:space:]' < "${err_file}")
	rm -f "${err_file}"
	if [ -n "${err_lines}" ]; then
		while IFS= read -r eln; do
			log_line "${eln}"
		done <<< "${err_lines}"
	fi
	if [ "${new_dcs_errs}" -gt 0 ]; then
		DCS_ERR_COUNT=$((DCS_ERR_COUNT + new_dcs_errs))
	fi

	CYCLES_COMPLETED=$((CYCLES_COMPLETED + 1))
	log_line "CYCLE_RECORD: cycle=${cyc_label} kind=${cyc_kind} blank_s=${hold_secs} blank_dpms=${b_dpms} blank_bl=${b_bl} blank_abr=${b_abr} blank_sync_ok=${blank_sync_ok} wake_mode=${WAKE_MODE} wake_source=${wake_source} wake_enabled=${w_enabled:-unknown} wake_dpms=${w_dpms} wake_bl=${w_bl} wake_abr=${w_abr} dpms_ms=${dpms_ms} br_ms=${br_ms} wake_ok=${wake_ok} slow_wake=${slow_wake} keel_running=${keel_running} deck_running=${deck_running} pids_unchanged=${pids_unchanged} touch_irq_before=${t_irq_before} touch_irq_after=${t_irq_after} touch_irq_delta=${t_delta} physical_touch=${t_status} pwrkey_irq_before=${p_irq_before} pwrkey_irq_after=${p_irq_after} pwrkey_irq_delta=${p_delta} physical_pwrkey=${p_status} dcs_new_errs=${new_dcs_errs}"
}

STAGE="cycles"
CYCLES_EXPECTED="${CYCLES}"
if [ "${FIRST_BLANK_SECS}" -gt 0 ]; then
	CYCLES_EXPECTED=$((CYCLES_EXPECTED + 1))
	run_one_cycle "0" "long_blank" "${FIRST_BLANK_SECS}"
fi

c=1
while [ "${c}" -le "${CYCLES}" ]; do
	run_one_cycle "${c}" "short" "${BLANK_SECS}"
	c=$((c + 1))
done

rm -f "${DMESG_FILTER_PY}"
DMESG_FILTER_PY=""

STAGE="post_meta"
BOOT_AFTER=$(cat "${SYS_ROOT}/proc/sys/kernel/random/boot_id")
PSTORE_AFTER=$({ run_priv find "${SYS_ROOT}/sys/fs/pstore" -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')
COREDUMP_FILES_AFTER=$(count_coredump_files)
COREDUMP_FILES_DELTA=$((COREDUMP_FILES_AFTER - COREDUMP_FILES_BEFORE))
COREDUMP_JOURNAL_NEW=$(count_journal_coredumps_since "${TEST_START_UTC}")
COREDUMP_DELTA=$((COREDUMP_FILES_DELTA + COREDUMP_JOURNAL_NEW))

BOOT_MATCH=0
[ "${BOOT_BEFORE}" = "${BOOT_AFTER}" ] && BOOT_MATCH=1
PSTORE_DELTA=$((PSTORE_AFTER - PSTORE_BEFORE))

TOUCH_IRQ_RUN_END=$(touch_irq_sum)
PWRKEY_IRQ_RUN_END=$(pwrkey_irq_sum)
TOUCH_TOTAL_DELTA="missing"
PWR_TOTAL_DELTA="missing"
OVERALL_TOUCH_STATUS="UNTESTED"
OVERALL_PWR_STATUS="UNTESTED"

if [ "${TOUCH_IRQ_RUN_START}" -ge 0 ] && [ "${TOUCH_IRQ_RUN_END}" -ge 0 ]; then
	TOUCH_TOTAL_DELTA=$((TOUCH_IRQ_RUN_END - TOUCH_IRQ_RUN_START))
	[ "${TOUCH_TOTAL_DELTA}" -gt 0 ] && OVERALL_TOUCH_STATUS="OBSERVED"
elif [ "${TOUCH_MISSING}" -gt 0 ]; then
	OVERALL_TOUCH_STATUS="MISSING"
fi
if [ "${PWRKEY_IRQ_RUN_START}" -ge 0 ] && [ "${PWRKEY_IRQ_RUN_END}" -ge 0 ]; then
	PWR_TOTAL_DELTA=$((PWRKEY_IRQ_RUN_END - PWRKEY_IRQ_RUN_START))
	if [ "${PWR_TOTAL_DELTA}" -gt 0 ]; then
		OVERALL_PWR_STATUS="OBSERVED"
	elif [ "${WAKE_MODE}" = "power-key" ]; then
		OVERALL_PWR_STATUS="UNTESTED_SYNTHETIC_UINPUT"
	fi
elif [ "${PWRKEY_MISSING}" -gt 0 ]; then
	OVERALL_PWR_STATUS="MISSING"
fi

log_line "HARDWARE_IRQ_SUMMARY: wake_mode=${WAKE_MODE} touch_irq_total_delta=${TOUCH_TOTAL_DELTA} physical_touch=${OVERALL_TOUCH_STATUS} pwrkey_irq_total_delta=${PWR_TOTAL_DELTA} physical_pwrkey=${OVERALL_PWR_STATUS}"
log_line "META_AFTER: boot_after=${BOOT_AFTER} boot_match=${BOOT_MATCH} pstore_after=${PSTORE_AFTER} pstore_delta=${PSTORE_DELTA} coredump_files_delta=${COREDUMP_FILES_DELTA} coredump_journal_new=${COREDUMP_JOURNAL_NEW} coredump_delta=${COREDUMP_DELTA} cycles_completed=${CYCLES_COMPLETED} cycles_expected=${CYCLES_EXPECTED} dcs_err_count=${DCS_ERR_COUNT} wake_fail_count=${WAKE_FAIL_COUNT} session_fail_count=${SESSION_FAIL_COUNT} sync_fail_count=${SYNC_FAIL_COUNT} slow_wake_count=${SLOW_WAKE_COUNT} max_dpms_ms=${MAX_DPMS_MS} max_br_ms=${MAX_BR_MS}"

STAGE="verify"
FINAL_MARKER=$(p3s_blank_cycles_classify_facts \
	"${BOOT_MATCH}" "${PSTORE_DELTA}" "${COREDUMP_DELTA}" "${DCS_ERR_COUNT}" \
	"${BASELINE_AWAKE_OK}" "${WAKE_FAIL_COUNT}" "${SESSION_FAIL_COUNT}" \
	"${SYNC_FAIL_COUNT}" "${SLOW_WAKE_COUNT}" "${CYCLES_COMPLETED}" "${CYCLES_EXPECTED}" \
	"${WAKE_MODE}" "${MAX_DPMS_MS}" "${MAX_BR_MS}" "${WAKE_THRESHOLD_MS}" \
	"${OVERALL_TOUCH_STATUS}" "${OVERALL_PWR_STATUS}")
log_line "${FINAL_MARKER}"
REMOTE_EOF
)

{
	echo "### p3s-blank-cycles run (${RUN_STAMP})"
	echo "TARGET=${SSH_TARGET} cycles=${CYCLES} blank_secs=${BLANK_SECS} first_blank_secs=${FIRST_BLANK_SECS} wake_mode=${WAKE_MODE} wake_threshold_ms=${WAKE_THRESHOLD_MS}"
} | tee "${LOG_FILE}"

set +e
"${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" <<< "${REMOTE_PAYLOAD}" 2>&1 | tee -a "${LOG_FILE}"
REMOTE_RC=${PIPESTATUS[0]}
set -e

if [ "${REMOTE_RC}" -ne 0 ]; then
	if ! grep -q '^BLANK_CYCLES_ERR ' "${LOG_FILE}"; then
		echo "BLANK_CYCLES_ERR stage=remote_exec rc=${REMOTE_RC}" >> "${LOG_FILE}"
	fi
	ERR_STAGE=$(sed -n 's/^BLANK_CYCLES_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "BLANK_CYCLES_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

MARKER_COUNT=$(grep -c '^BLANK_CYCLES_RESULT=' "${LOG_FILE}" || true)
if [ "${MARKER_COUNT}" -eq 0 ]; then
	echo "BLANK_CYCLES_ERR stage=result_marker reason=missing_marker" >> "${LOG_FILE}"
	echo "BLANK_CYCLES_FAIL stage=result_marker reason=missing_marker log=${LOG_FILE}" >&2
	exit 1
fi
if [ "${MARKER_COUNT}" -gt 1 ]; then
	echo "BLANK_CYCLES_ERR stage=result_marker reason=duplicate_marker count=${MARKER_COUNT}" >> "${LOG_FILE}"
	echo "BLANK_CYCLES_FAIL stage=result_marker reason=duplicate_marker count=${MARKER_COUNT} log=${LOG_FILE}" >&2
	exit 1
fi

RESULT_LINE=$(grep '^BLANK_CYCLES_RESULT=' "${LOG_FILE}")
if ! [[ "${RESULT_LINE}" =~ ^BLANK_CYCLES_RESULT=(PASS|FAIL|SYNC_FAIL|SLOW_WAKE|DCS_ERROR)([[:space:]].*)?$ ]]; then
	echo "BLANK_CYCLES_ERR stage=result_marker reason=malformed_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
	echo "BLANK_CYCLES_FAIL stage=result_marker reason=malformed_marker log=${LOG_FILE}" >&2
	exit 1
fi
RESULT_KIND="${BASH_REMATCH[1]}"
RESULT_STAGE=$(sed -n 's/.*[[:space:]]stage=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)
RESULT_REASON=$(sed -n 's/.*[[:space:]]reason=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)

case "${RESULT_KIND}" in
PASS)
	if [ -z "${RESULT_REASON}" ]; then
		echo "BLANK_CYCLES_ERR stage=result_marker reason=missing_reason line=${RESULT_LINE}" >> "${LOG_FILE}"
		echo "BLANK_CYCLES_FAIL stage=result_marker reason=missing_reason log=${LOG_FILE}" >&2
		exit 1
	fi
	echo "BLANK_CYCLES_OK reason=${RESULT_REASON} log=${LOG_FILE}"
	exit 0
	;;
FAIL)
	echo "BLANK_CYCLES_FAIL stage=${RESULT_STAGE:-verify} reason=${RESULT_REASON:-failed} log=${LOG_FILE}" >&2
	exit 1
	;;
SYNC_FAIL)
	echo "BLANK_CYCLES_SYNC_FAIL stage=${RESULT_STAGE:-blank_sync} reason=${RESULT_REASON:-dbv0_not_reached} log=${LOG_FILE}" >&2
	exit 3
	;;
SLOW_WAKE)
	echo "BLANK_CYCLES_SLOW_WAKE stage=${RESULT_STAGE:-wake} reason=${RESULT_REASON:-slow_wake} log=${LOG_FILE}" >&2
	exit 4
	;;
DCS_ERROR)
	echo "BLANK_CYCLES_DCS_ERROR stage=${RESULT_STAGE:-dmesg} reason=${RESULT_REASON:-dcs_error} log=${LOG_FILE}" >&2
	exit 5
	;;
esac
