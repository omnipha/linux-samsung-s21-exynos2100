#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-pwrkey-latency.sh — Host-driven passive SSH latency observer for physical
# KEY_POWER wake after a long display blank on p3s / mb011 (#129).
#
# Blanks the panel via wlr-randr --off for --blank-secs (default 660s / 11 min),
# waits passively up to --press-timeout-secs (default 120s) for a physical press
# without injecting synthetic input, and measures exact CLOCK_MONOTONIC hops:
#   1. t_irq            (/proc/interrupts s2mps23-pwrkey delta)
#   2. t_input_event    (/dev/input/event* EVIOCSCLOCKID=CLOCK_MONOTONIC KEY_POWER)
#   3. t_logind/phosh/keel/sync journal lines (journalctl after READY_FOR_PRESS)
#   4. t_dpms_on        (/sys/class/drm/card*-*/dpms == On)
#   5. t_br_gt0         (/sys/class/backlight/s6e3had-backlight/actual_brightness > 0)
#
# Computes deltas: IRQ->input, input->dpms_On, dpms_On->brightness, verifies
# boot_id, pstore delta=0, keel/deck liveness and zero new coredumps, streams
# durable host + /var/tmp remote logs, and restores awake display on every exit.
#
# Usage:
#   p3s-rescue/scripts/p3s-pwrkey-latency.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run                     Validate options & print plan without SSH (default)
#   --run                         Execute blank + passive press observation over SSH
#   --host [USER@]HOST            Target SSH host (default: 192.168.178.155)
#   --user USER                   SSH user if target omits USER@ (default: rescue)
#   --port PORT                   SSH port (default: 22)
#   --identity KEY                SSH private key path
#   --known-hosts PATH            Custom known_hosts file for SSH verification
#   --log FILE                    Write streamed host log to FILE
#   --blank-secs N                Blank hold duration before press window (1..3600, default: 660)
#   --press-timeout-secs N        Wait window for physical KEY_POWER press (5..1800, default: 120)
#   --expect-press                Operator asserts a physical press occurs in window (classifies
#                                 missing IRQ+input as IRQ_MISSING instead of NO_PRESS)
#   --threshold-ms N              Set all three latency thresholds (50..60000, default: 1500)
#   --irq-input-threshold-ms N    Max IRQ->input latency in ms (50..60000, default: 1500)
#   --input-dpms-threshold-ms N   Max input->dpms On latency in ms (50..60000, default: 1500)
#   --dpms-br-threshold-ms N      Max dpms On->brightness>0 latency in ms (50..60000, default: 1500)
#   -h, --help                    Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK or PWRKEY_LATENCY_OK (PWRKEY_LATENCY_RESULT=PASS)
#   1 = PWRKEY_LATENCY_FAIL (SSH, preflight, restore, keel/deck crash/coredump,
#       boot_id drift, pstore growth, marker error)
#   2 = invalid CLI usage
#   3 = PWRKEY_LATENCY_NO_PRESS (PWRKEY_LATENCY_RESULT=NO_PRESS, UNTESTED, never PASS)
#   4 = PWRKEY_LATENCY_IRQ_MISSING (press seen in neither IRQ nor input, or input without IRQ)
#   5 = PWRKEY_LATENCY_INPUT_LATE (IRQ seen, input missing or IRQ->input > threshold)
#   6 = PWRKEY_LATENCY_WAKE_LATE (input seen, wake incomplete or input->dpms / dpms->br > threshold)

set -euo pipefail

# Pure classifier shared between remote payload (via `declare -f`) and
# host-only unit tests (`P3S_PWRKEY_SOURCE_ONLY=1`).
p3s_pwrkey_classify_facts() {
	local boot_match="${1:-0}"
	local pstore_delta="${2:-999}"
	local coredump_delta="${3:-999}"
	local session_ok="${4:-0}"
	local awake_restored="${5:-0}"
	local expect_press="${6:-0}"
	local irq_seen="${7:-0}"
	local input_seen="${8:-0}"
	local dpms_on_seen="${9:-0}"
	local br_gt0_seen="${10:-0}"
	local irq_to_input_ms="${11:--1}"
	local input_to_dpms_ms="${12:--1}"
	local dpms_to_br_ms="${13:--1}"
	local irq_input_thresh_ms="${14:-1500}"
	local input_dpms_thresh_ms="${15:-1500}"
	local dpms_br_thresh_ms="${16:-1500}"

	local val=""
	for val in "${pstore_delta}" "${coredump_delta}" "${irq_to_input_ms}" "${input_to_dpms_ms}" "${dpms_to_br_ms}"; do
		case "${val}" in
		''|*[!0-9-]*)
			echo "PWRKEY_LATENCY_RESULT=FAIL stage=verify reason=invalid_numeric val=${val}"
			return 0
			;;
		esac
	done

	if [ "${boot_match}" != "1" ]; then
		echo "PWRKEY_LATENCY_RESULT=FAIL stage=boot_id reason=boot_id_changed"
		return 0
	fi
	if [ "${pstore_delta}" -ne 0 ]; then
		echo "PWRKEY_LATENCY_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=${pstore_delta}"
		return 0
	fi
	if [ "${coredump_delta}" -ne 0 ]; then
		echo "PWRKEY_LATENCY_RESULT=FAIL stage=coredump reason=new_keel_or_deck_coredump coredump_delta=${coredump_delta}"
		return 0
	fi
	if [ "${session_ok}" != "1" ]; then
		echo "PWRKEY_LATENCY_RESULT=FAIL stage=session reason=keel_or_deck_not_running"
		return 0
	fi
	if [ "${awake_restored}" != "1" ]; then
		echo "PWRKEY_LATENCY_RESULT=FAIL stage=restore reason=display_not_restored_awake"
		return 0
	fi

	if [ "${irq_seen}" = "0" ] && [ "${input_seen}" = "0" ]; then
		if [ "${expect_press}" = "1" ]; then
			echo "PWRKEY_LATENCY_RESULT=IRQ_MISSING reason=press_expected_neither_irq_nor_input_seen"
		else
			echo "PWRKEY_LATENCY_RESULT=NO_PRESS status=UNTESTED reason=no_physical_press_observed"
		fi
		return 0
	fi

	if [ "${irq_seen}" = "0" ] && [ "${input_seen}" = "1" ]; then
		echo "PWRKEY_LATENCY_RESULT=IRQ_MISSING reason=input_seen_without_pwrkey_irq"
		return 0
	fi

	if [ "${irq_seen}" = "1" ] && [ "${input_seen}" = "0" ]; then
		echo "PWRKEY_LATENCY_RESULT=INPUT_LATE reason=irq_seen_no_input_event irq_to_input_ms=-1 threshold_ms=${irq_input_thresh_ms}"
		return 0
	fi

	if [ "${irq_to_input_ms}" -lt 0 ] || [ "${irq_to_input_ms}" -gt "${irq_input_thresh_ms}" ]; then
		echo "PWRKEY_LATENCY_RESULT=INPUT_LATE reason=irq_to_input_exceeded_threshold irq_to_input_ms=${irq_to_input_ms} threshold_ms=${irq_input_thresh_ms}"
		return 0
	fi

	if [ "${dpms_on_seen}" != "1" ] || [ "${br_gt0_seen}" != "1" ] || [ "${input_to_dpms_ms}" -lt 0 ] || [ "${dpms_to_br_ms}" -lt 0 ]; then
		echo "PWRKEY_LATENCY_RESULT=WAKE_LATE reason=wake_incomplete_after_input input_to_dpms_ms=${input_to_dpms_ms} dpms_to_br_ms=${dpms_to_br_ms} input_dpms_thresh_ms=${input_dpms_thresh_ms} dpms_br_thresh_ms=${dpms_br_thresh_ms}"
		return 0
	fi

	if [ "${input_to_dpms_ms}" -gt "${input_dpms_thresh_ms}" ] || [ "${dpms_to_br_ms}" -gt "${dpms_br_thresh_ms}" ]; then
		echo "PWRKEY_LATENCY_RESULT=WAKE_LATE reason=wake_exceeded_threshold irq_to_input_ms=${irq_to_input_ms} input_to_dpms_ms=${input_to_dpms_ms} dpms_to_br_ms=${dpms_to_br_ms} input_dpms_thresh_ms=${input_dpms_thresh_ms} dpms_br_thresh_ms=${dpms_br_thresh_ms}"
		return 0
	fi

	echo "PWRKEY_LATENCY_RESULT=PASS reason=physical_pwrkey_wake_within_thresholds irq_to_input_ms=${irq_to_input_ms} input_to_dpms_ms=${input_to_dpms_ms} dpms_to_br_ms=${dpms_to_br_ms}"
	return 0
}

if [ "${P3S_PWRKEY_SOURCE_ONLY:-0}" = "1" ]; then
	# shellcheck disable=SC2317
	return 0 2>/dev/null || exit 0
fi

DEFAULT_LOG_DIR="/home/gregor/phone-second-life-data/mb011/build/display129-logs"
LOG_DIR="${P3S_PWRKEY_LOG_DIR:-${DEFAULT_LOG_DIR}}"
TARGET_ARG="${P3S_SSH_HOST:-192.168.178.155}"
TARGET_SET=0
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
MODE="dry-run"
BLANK_SECS="${P3S_PWRKEY_BLANK_SECS:-660}"
PRESS_TIMEOUT_SECS="${P3S_PWRKEY_TIMEOUT_SECS:-120}"
EXPECT_PRESS="${P3S_PWRKEY_EXPECT_PRESS:-0}"
IRQ_INPUT_THRESH_MS="${P3S_PWRKEY_IRQ_INPUT_MS:-1500}"
INPUT_DPMS_THRESH_MS="${P3S_PWRKEY_INPUT_DPMS_MS:-1500}"
DPMS_BR_THRESH_MS="${P3S_PWRKEY_DPMS_BR_MS:-1500}"
LOG_FILE=""

usage() {
	sed -n '2,55p' "$0"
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
	--dry-run)                   MODE="dry-run"; shift ;;
	--run)                       MODE="run"; shift ;;
	--host)                      require_arg $# "$1"; TARGET_ARG="$2"; TARGET_SET=1; shift 2 ;;
	--user)                      require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)                      require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)                  require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts)               require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--log)                       require_arg $# "$1"; LOG_FILE="$2"; shift 2 ;;
	--blank-secs)                require_arg $# "$1"; BLANK_SECS="$2"; shift 2 ;;
	--press-timeout-secs)        require_arg $# "$1"; PRESS_TIMEOUT_SECS="$2"; shift 2 ;;
	--expect-press)              EXPECT_PRESS=1; shift ;;
	--threshold-ms)              require_arg $# "$1"; IRQ_INPUT_THRESH_MS="$2"; INPUT_DPMS_THRESH_MS="$2"; DPMS_BR_THRESH_MS="$2"; shift 2 ;;
	--irq-input-threshold-ms)    require_arg $# "$1"; IRQ_INPUT_THRESH_MS="$2"; shift 2 ;;
	--input-dpms-threshold-ms)   require_arg $# "$1"; INPUT_DPMS_THRESH_MS="$2"; shift 2 ;;
	--dpms-br-threshold-ms)      require_arg $# "$1"; DPMS_BR_THRESH_MS="$2"; shift 2 ;;
	-h|--help)                   usage; exit 0 ;;
	--)                          shift; break ;;
	-*)                          echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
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
check_uint_range "--blank-secs" "${BLANK_SECS}" 1 3600
check_uint_range "--press-timeout-secs" "${PRESS_TIMEOUT_SECS}" 5 1800
check_uint_range "--irq-input-threshold-ms" "${IRQ_INPUT_THRESH_MS}" 50 60000
check_uint_range "--input-dpms-threshold-ms" "${INPUT_DPMS_THRESH_MS}" 50 60000
check_uint_range "--dpms-br-threshold-ms" "${DPMS_BR_THRESH_MS}" 50 60000

if [[ "${TARGET_ARG}" == *@* ]]; then
	SSH_TARGET="${TARGET_ARG}"
else
	SSH_TARGET="${SSH_USER}@${TARGET_ARG}"
fi

RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
if [ -z "${LOG_FILE}" ]; then
	LOG_FILE="${LOG_DIR}/pwrkey-latency-${RUN_STAMP}.log"
fi

if [ "${MODE}" = "dry-run" ]; then
	echo "PLAN: ssh ${SSH_TARGET} passive physical KEY_POWER wake latency observer (#129)"
	echo "PLAN: blank display (wlr-randr --off) -> hold ${BLANK_SECS}s -> listen passively up to ${PRESS_TIMEOUT_SECS}s for physical KEY_POWER"
	echo "PLAN: measure t_irq (/proc/interrupts s2mps23-pwrkey), t_input_event (evdev CLOCK_MONOTONIC), journalctl (logind/deck/keel/dpms-sync), t_dpms_on, t_actual_brightness>0"
	echo "PLAN: thresholds ms: irq->input=${IRQ_INPUT_THRESH_MS} input->dpms=${INPUT_DPMS_THRESH_MS} dpms->br=${DPMS_BR_THRESH_MS} expect_press=${EXPECT_PRESS}"
	echo "PLAN: stream durable log to ${LOG_FILE} (plus remote /var/tmp backup); restore awake display on every exit"
	echo "DRY_RUN_OK target=${SSH_TARGET} blank_secs=${BLANK_SECS} press_timeout_secs=${PRESS_TIMEOUT_SECS} expect_press=${EXPECT_PRESS} irq_input_ms=${IRQ_INPUT_THRESH_MS} input_dpms_ms=${INPUT_DPMS_THRESH_MS} dpms_br_ms=${DPMS_BR_THRESH_MS}"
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

CLASSIFY_FN=$(declare -f p3s_pwrkey_classify_facts)
REMOTE_PAYLOAD=$(cat <<EOF
set -euo pipefail
export PATH="\${PATH}:/sbin:/usr/sbin"
BLANK_SECS=${BLANK_SECS}
PRESS_TIMEOUT_SECS=${PRESS_TIMEOUT_SECS}
EXPECT_PRESS=${EXPECT_PRESS}
IRQ_INPUT_THRESH_MS=${IRQ_INPUT_THRESH_MS}
INPUT_DPMS_THRESH_MS=${INPUT_DPMS_THRESH_MS}
DPMS_BR_THRESH_MS=${DPMS_BR_THRESH_MS}
RUN_STAMP="${RUN_STAMP}"
SYS_ROOT="\${P3S_TEST_SYS_ROOT:-}"
PROC_DIR="\${P3S_TEST_PROC_DIR:-/proc}"
TEST_INPUT_DEV="\${P3S_TEST_INPUT_DEV:-}"
REMOTE_LOG_DIR="\${P3S_TEST_REMOTE_LOG_DIR:-/var/tmp}"
${CLASSIFY_FN}
EOF
cat <<'REMOTE_EOF'

RT_DIR=""
WL_DISP=""
WL_OUT=""
DPMS_PATH=""
BL_DIR=""
REMOTE_LOG=""
OBS_OUT_FILE=""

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
	if [ -n "${OBS_OUT_FILE}" ] && [ -f "${OBS_OUT_FILE}" ]; then
		rm -f "${OBS_OUT_FILE}" 2>/dev/null || true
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

find_pwrkey_input_dev() {
	if [ -n "${TEST_INPUT_DEV}" ]; then
		echo "${TEST_INPUT_DEV}"
		return 0
	fi
	local d="" ev="" name="" phys=""
	for d in "${SYS_ROOT}"/sys/class/input/event*; do
		[ -d "${d}" ] || continue
		name=$(tr -d '\r\n' < "${d}/device/name" 2>/dev/null || true)
		phys=$(tr -d '\r\n' < "${d}/device/phys" 2>/dev/null || true)
		case "${name}:${phys}" in
		*s2mps23*|*pmic-keys*|*pwrkey*)
			ev=$(basename -- "${d}")
			if [ -e "${SYS_ROOT}/dev/input/${ev}" ]; then
				echo "${SYS_ROOT}/dev/input/${ev}"
				return 0
			fi
			;;
		esac
	done
	return 1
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
	lines=$(run_priv journalctl _COMM=systemd-coredump --since "${since_utc}" --no-pager 2>/dev/null | grep -i 'dumped core' | grep -iE 'keel|deck' || true)
	if [ -z "${lines}" ]; then
		echo 0
	else
		printf '%s\n' "${lines}" | wc -l | tr -d '[:space:]'
	fi
}

STAGE="preflight"
mkdir -p "${REMOTE_LOG_DIR}" 2>/dev/null || true
REMOTE_LOG="${REMOTE_LOG_DIR}/p3s-pwrkey-latency-${RUN_STAMP}.log"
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
	log_line "PWRKEY_ERR stage=${STAGE} rc=1: no connected DRM connector dpms sysfs node"
	exit 1
fi

BL_DIR="${SYS_ROOT}/sys/class/backlight/s6e3had-backlight"
if [ ! -d "${BL_DIR}" ]; then
	log_line "PWRKEY_ERR stage=${STAGE} rc=1: missing ${BL_DIR}"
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
	log_line "PWRKEY_ERR stage=${STAGE} rc=1: no Wayland socket under ${RT_DIR}"
	exit 1
fi
if ! command -v wlr-randr >/dev/null 2>&1; then
	log_line "PWRKEY_ERR stage=${STAGE} rc=1: wlr-randr missing"
	exit 1
fi
WLR_OUT=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
WL_OUT=$(awk '/^[^[:space:]]/ { print $1; exit }' <<< "${WLR_OUT}")
if [ -z "${WL_OUT}" ]; then
	log_line "PWRKEY_ERR stage=${STAGE} rc=1: no output reported by wlr-randr"
	exit 1
fi

INPUT_DEV=$(find_pwrkey_input_dev || true)
if [ -z "${INPUT_DEV}" ] || [ ! -e "${INPUT_DEV}" ]; then
	log_line "PWRKEY_ERR stage=${STAGE} rc=1: s2mps23-pwrkey /dev/input/event* not found"
	exit 1
fi

IRQ_INIT=$(pwrkey_irq_sum)
if [ "${IRQ_INIT}" -lt 0 ]; then
	log_line "PWRKEY_ERR stage=${STAGE} rc=1: s2mps23-pwrkey IRQ line missing from ${SYS_ROOT}/proc/interrupts"
	exit 1
fi

read -r BASE_KEEL_PID BASE_DECK_PID <<< "$(find_session_pids)"
log_line "BASELINE: output=${WL_OUT} input_dev=${INPUT_DEV} irq_init=${IRQ_INIT} keel_pid=${BASE_KEEL_PID} deck_pid=${BASE_DECK_PID}"

STAGE="blank_hold"
XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --off >/dev/null 2>&1 || true
rem="${BLANK_SECS}"
if [ "${rem}" -le 30 ]; then
	sleep "${rem}"
else
	while [ "${rem}" -gt 0 ]; do
		step=30
		[ "${rem}" -lt 30 ] && step="${rem}"
		sleep "${step}"
		rem=$((rem - step))
		log_line "# BLANK_HOLD remaining_s=${rem}"
	done
fi

BLANK_DPMS=$(read_one "${DPMS_PATH}")
BLANK_BL=$(read_one "${BL_DIR}/bl_power")
BLANK_ABR=$(read_one "${BL_DIR}/actual_brightness")
IRQ_PRE_WINDOW=$(pwrkey_irq_sum)
READY_UTC=$(date -u +%Y-%m-%d\ %H:%M:%S)
log_line "BLANK_STATE: blank_secs=${BLANK_SECS} dpms=${BLANK_DPMS} bl_power=${BLANK_BL} actual_brightness=${BLANK_ABR} irq_before=${IRQ_PRE_WINDOW} ready_utc=${READY_UTC}"

STAGE="observe_press"
OBS_OUT_FILE=$(mktemp /tmp/p3s-pwrkey-obs.XXXXXX)

run_priv python3 - "${INPUT_DEV}" "${SYS_ROOT}/proc/interrupts" "${DPMS_PATH}" "${BL_DIR}/actual_brightness" "${PRESS_TIMEOUT_SECS}" "${IRQ_PRE_WINDOW}" "${OBS_OUT_FILE}" <<'PYEOF' | while IFS= read -r py_ln; do log_line "${py_ln}"; done
import fcntl, os, struct, sys, time

input_dev, irq_path, dpms_path, abr_path, timeout_s, irq_before, out_path = (
    sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5]), int(sys.argv[6]), sys.argv[7]
)

EVIOCSCLOCKID = 0x400445a0  # _IOW('E', 0xa0, int)
EV_KEY = 0x01
KEY_POWER = 116
EVENT_SZ = 24

def read_irq_sum():
    try:
        with open(irq_path, "r", encoding="ascii", errors="ignore") as f:
            total = 0
            found = False
            for line in f:
                if "s2mps23-pwrkey" in line or "pwrkey" in line:
                    found = True
                    for tok in line.split()[1:]:
                        if tok.isdigit():
                            total += int(tok)
                        else:
                            break
            return total if found else -1
    except OSError:
        return -1

def read_s(p):
    try:
        with open(p, "r", encoding="ascii", errors="ignore") as f:
            return f.read().strip()
    except OSError:
        return ""

fd = os.open(input_dev, os.O_RDONLY | os.O_NONBLOCK)
try:
    try:
        fcntl.ioctl(fd, EVIOCSCLOCKID, struct.pack("i", time.CLOCK_MONOTONIC))
    except OSError:
        pass

    # Drain any buffered stale events prior to announcement
    while True:
        try:
            chunk = os.read(fd, EVENT_SZ * 16)
            if not chunk:
                break
        except BlockingIOError:
            break

    irq_base = read_irq_sum()
    if irq_base < 0:
        irq_base = irq_before

    print(f"READY_FOR_PRESS: press physical KEY_POWER once within {timeout_s}s (irq_base={irq_base})", flush=True)

    t_irq_ns = None
    irq_after = irq_base
    t_input_ns = None
    t_input_read_ns = None
    t_dpms_on_ns = None
    t_br_gt0_ns = None
    wake_grace_deadline_ns = None
    end_deadline_ns = time.monotonic_ns() + timeout_s * 1_000_000_000
    ev_buf = b""

    while True:
        now_ns = time.monotonic_ns()

        if t_irq_ns is None:
            cur_irq = read_irq_sum()
            if cur_irq > irq_base:
                t_irq_ns = now_ns
                irq_after = cur_irq
                if wake_grace_deadline_ns is None:
                    wake_grace_deadline_ns = now_ns + 10_000_000_000

        while True:
            try:
                chunk = os.read(fd, EVENT_SZ * 16)
                if not chunk:
                    break
                ev_buf += chunk
            except BlockingIOError:
                break

        while len(ev_buf) >= EVENT_SZ:
            sec, usec, ev_type, ev_code, ev_val = struct.unpack("<qqHHi", ev_buf[:EVENT_SZ])
            ev_buf = ev_buf[EVENT_SZ:]
            if ev_type == EV_KEY and ev_code == KEY_POWER and ev_val == 1 and t_input_ns is None:
                ev_ns = sec * 1_000_000_000 + usec * 1_000
                t_input_ns = ev_ns if ev_ns > 0 else time.monotonic_ns()
                t_input_read_ns = time.monotonic_ns()
                wake_grace_deadline_ns = t_input_read_ns + 10_000_000_000

        if t_dpms_on_ns is None and read_s(dpms_path) == "On":
            t_dpms_on_ns = time.monotonic_ns()

        if t_br_gt0_ns is None:
            abr = read_s(abr_path)
            if abr.isdigit() and int(abr) > 0:
                t_br_gt0_ns = time.monotonic_ns()

        if t_input_ns is not None and t_dpms_on_ns is not None and t_br_gt0_ns is not None:
            # Capture trailing irq counter increment if read slightly after wake
            final_irq = read_irq_sum()
            if final_irq > irq_after:
                irq_after = final_irq
            break

        limit_ns = end_deadline_ns
        if wake_grace_deadline_ns is not None and wake_grace_deadline_ns > limit_ns:
            limit_ns = wake_grace_deadline_ns
        if time.monotonic_ns() >= limit_ns:
            break
        if wake_grace_deadline_ns is not None and time.monotonic_ns() >= wake_grace_deadline_ns and (t_irq_ns is not None or t_input_ns is not None):
            break

        time.sleep(0.005)
finally:
    os.close(fd)

irq_seen = 1 if t_irq_ns is not None else 0
input_seen = 1 if t_input_ns is not None else 0
dpms_on_seen = 1 if t_dpms_on_ns is not None else 0
br_gt0_seen = 1 if t_br_gt0_ns is not None else 0

raw_irq_input_ms = -1
irq_to_input_ms = -1
if t_irq_ns is not None and t_input_ns is not None:
    raw_irq_input_ms = (t_input_ns - t_irq_ns) // 1_000_000
    # IRQ thread emits input_event before userspace 5ms /proc/interrupts poll sees it.
    irq_to_input_ms = max(0, raw_irq_input_ms)

raw_input_dpms_ms = -1
input_to_dpms_ms = -1
if t_input_ns is not None and t_dpms_on_ns is not None:
    raw_input_dpms_ms = (t_dpms_on_ns - t_input_ns) // 1_000_000
    input_to_dpms_ms = max(0, raw_input_dpms_ms)

raw_dpms_br_ms = -1
dpms_to_br_ms = -1
if t_dpms_on_ns is not None and t_br_gt0_ns is not None:
    raw_dpms_br_ms = (t_br_gt0_ns - t_dpms_on_ns) // 1_000_000
    dpms_to_br_ms = max(0, raw_dpms_br_ms)

res = {
    "IRQ_SEEN": irq_seen,
    "IRQ_BEFORE": irq_base,
    "IRQ_AFTER": irq_after,
    "IRQ_DELTA": (irq_after - irq_base),
    "INPUT_SEEN": input_seen,
    "DPMS_ON_SEEN": dpms_on_seen,
    "BR_GT0_SEEN": br_gt0_seen,
    "T_IRQ_NS": t_irq_ns if t_irq_ns is not None else -1,
    "T_INPUT_NS": t_input_ns if t_input_ns is not None else -1,
    "T_INPUT_READ_NS": t_input_read_ns if t_input_read_ns is not None else -1,
    "T_DPMS_ON_NS": t_dpms_on_ns if t_dpms_on_ns is not None else -1,
    "T_BR_GT0_NS": t_br_gt0_ns if t_br_gt0_ns is not None else -1,
    "IRQ_TO_INPUT_MS": irq_to_input_ms,
    "RAW_IRQ_INPUT_MS": raw_irq_input_ms,
    "INPUT_TO_DPMS_MS": input_to_dpms_ms,
    "RAW_INPUT_DPMS_MS": raw_input_dpms_ms,
    "DPMS_TO_BR_MS": dpms_to_br_ms,
    "RAW_DPMS_BR_MS": raw_dpms_br_ms,
}
with open(out_path, "w", encoding="ascii") as out:
    for k, v in res.items():
        out.write(f"{k}={v}\n")
PYEOF

# shellcheck disable=SC1090
source "${OBS_OUT_FILE}"
rm -f "${OBS_OUT_FILE}"
OBS_OUT_FILE=""

log_line "OBSERVATION: irq_seen=${IRQ_SEEN} irq_before=${IRQ_BEFORE} irq_after=${IRQ_AFTER} irq_delta=${IRQ_DELTA} input_seen=${INPUT_SEEN} dpms_on_seen=${DPMS_ON_SEEN} br_gt0_seen=${BR_GT0_SEEN} t_irq_ns=${T_IRQ_NS} t_input_ns=${T_INPUT_NS} t_input_read_ns=${T_INPUT_READ_NS} t_dpms_on_ns=${T_DPMS_ON_NS} t_br_gt0_ns=${T_BR_GT0_NS}"
log_line "DELTAS_MS: irq_to_input_ms=${IRQ_TO_INPUT_MS} (raw=${RAW_IRQ_INPUT_MS}) input_to_dpms_ms=${INPUT_TO_DPMS_MS} (raw=${RAW_INPUT_DPMS_MS}) dpms_to_br_ms=${DPMS_TO_BR_MS} (raw=${RAW_DPMS_BR_MS})"

STAGE="journal_capture"
J_LOGIND="none"
J_PHOSH="none"
J_KEEL="none"
J_SYNC="none"
if command -v journalctl >/dev/null 2>&1; then
	J_LOGIND=$(run_priv journalctl -u systemd-logind.service --since "${READY_UTC}" --output=short-monotonic --no-pager 2>/dev/null | grep -iE 'power|key|lid|session' | head -n 5 | tr '\n' '|' | sed 's/|$//' || true)
	J_PHOSH=$(run_priv journalctl --since "${READY_UTC}" --output=short-monotonic --no-pager 2>/dev/null | grep -iE 'deck|phosh|XF86PowerOff|ScreenSaver|PowerSave|WakeUpScreen' | head -n 8 | tr '\n' '|' | sed 's/|$//' || true)
	J_KEEL=$(run_priv journalctl --since "${READY_UTC}" --output=short-monotonic --no-pager 2>/dev/null | grep -iE 'keel|output.*power|Turning on|output.*enable|dpms' | head -n 8 | tr '\n' '|' | sed 's/|$//' || true)
	J_SYNC=$(run_priv journalctl -u p3s-dpms-bl-sync.service --since "${READY_UTC}" --output=short-monotonic --no-pager 2>/dev/null | head -n 5 | tr '\n' '|' | sed 's/|$//' || true)
fi
log_line "JOURNAL_REACTION: logind=${J_LOGIND:-none}"
log_line "JOURNAL_REACTION: phosh_deck=${J_PHOSH:-none}"
log_line "JOURNAL_REACTION: keel=${J_KEEL:-none}"
log_line "JOURNAL_REACTION: dpms_sync=${J_SYNC:-none}"

STAGE="restore_and_post"
XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
for _i in 1 2 3 4 5 6; do
	[ "$(read_one "${DPMS_PATH}")" = "On" ] && [ "$(read_one "${BL_DIR}/bl_power")" = "0" ] && break
	sleep 0.2
done

WLR_END=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
ENABLED_END=$(awk '/Enabled:/ { print tolower($2); exit }' <<< "${WLR_END}")
DPMS_END=$(read_one "${DPMS_PATH}")
BL_END=$(read_one "${BL_DIR}/bl_power")
ABR_END=$(read_one "${BL_DIR}/actual_brightness")
AWAKE_RESTORED=0
if [ "${ENABLED_END}" = "yes" ] && [ "${DPMS_END}" = "On" ] && [ "${BL_END}" = "0" ]; then
	case "${ABR_END}" in
	''|*[!0-9]*) ;;
	*) [ "${ABR_END}" -gt 0 ] && AWAKE_RESTORED=1 ;;
	esac
fi

read -r END_KEEL_PID END_DECK_PID <<< "$(find_session_pids)"
SESSION_OK=0
if [ "${END_KEEL_PID}" != "none" ] && [ "${END_DECK_PID}" != "none" ] \
   && [ "${END_KEEL_PID}" = "${BASE_KEEL_PID}" ] && [ "${END_DECK_PID}" = "${BASE_DECK_PID}" ]; then
	SESSION_OK=1
fi

BOOT_AFTER=$(cat "${SYS_ROOT}/proc/sys/kernel/random/boot_id")
PSTORE_AFTER=$({ run_priv find "${SYS_ROOT}/sys/fs/pstore" -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')
COREDUMP_FILES_AFTER=$(count_coredump_files)
COREDUMP_FILES_DELTA=$((COREDUMP_FILES_AFTER - COREDUMP_FILES_BEFORE))
COREDUMP_JOURNAL_NEW=$(count_journal_coredumps_since "${TEST_START_UTC}")
COREDUMP_DELTA=$((COREDUMP_FILES_DELTA + COREDUMP_JOURNAL_NEW))

BOOT_MATCH=0
[ "${BOOT_BEFORE}" = "${BOOT_AFTER}" ] && BOOT_MATCH=1
PSTORE_DELTA=$((PSTORE_AFTER - PSTORE_BEFORE))

log_line "META_AFTER: boot_after=${BOOT_AFTER} boot_match=${BOOT_MATCH} pstore_after=${PSTORE_AFTER} pstore_delta=${PSTORE_DELTA} coredump_delta=${COREDUMP_DELTA} session_ok=${SESSION_OK} awake_restored=${AWAKE_RESTORED}"

STAGE="verify"
FINAL_MARKER=$(p3s_pwrkey_classify_facts \
	"${BOOT_MATCH}" "${PSTORE_DELTA}" "${COREDUMP_DELTA}" "${SESSION_OK}" "${AWAKE_RESTORED}" \
	"${EXPECT_PRESS}" "${IRQ_SEEN}" "${INPUT_SEEN}" "${DPMS_ON_SEEN}" "${BR_GT0_SEEN}" \
	"${IRQ_TO_INPUT_MS}" "${INPUT_TO_DPMS_MS}" "${DPMS_TO_BR_MS}" \
	"${IRQ_INPUT_THRESH_MS}" "${INPUT_DPMS_THRESH_MS}" "${DPMS_BR_THRESH_MS}")
log_line "${FINAL_MARKER}"
REMOTE_EOF
)

{
	echo "### p3s-pwrkey-latency run (${RUN_STAMP})"
	echo "TARGET=${SSH_TARGET} blank_secs=${BLANK_SECS} press_timeout_secs=${PRESS_TIMEOUT_SECS} expect_press=${EXPECT_PRESS} irq_input_ms=${IRQ_INPUT_THRESH_MS} input_dpms_ms=${INPUT_DPMS_THRESH_MS} dpms_br_ms=${DPMS_BR_THRESH_MS}"
} | tee "${LOG_FILE}"

set +e
"${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" <<< "${REMOTE_PAYLOAD}" 2>&1 | tee -a "${LOG_FILE}"
REMOTE_RC=${PIPESTATUS[0]}
set -e

if [ "${REMOTE_RC}" -ne 0 ]; then
	if ! grep -q '^PWRKEY_ERR ' "${LOG_FILE}"; then
		echo "PWRKEY_ERR stage=remote_exec rc=${REMOTE_RC}" >> "${LOG_FILE}"
	fi
	ERR_STAGE=$(sed -n 's/^PWRKEY_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "PWRKEY_LATENCY_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

MARKER_COUNT=$(grep -c '^PWRKEY_LATENCY_RESULT=' "${LOG_FILE}" || true)
if [ "${MARKER_COUNT}" -eq 0 ]; then
	echo "PWRKEY_ERR stage=result_marker reason=missing_marker" >> "${LOG_FILE}"
	echo "PWRKEY_LATENCY_FAIL stage=result_marker reason=missing_marker log=${LOG_FILE}" >&2
	exit 1
fi
if [ "${MARKER_COUNT}" -gt 1 ]; then
	echo "PWRKEY_ERR stage=result_marker reason=duplicate_marker count=${MARKER_COUNT}" >> "${LOG_FILE}"
	echo "PWRKEY_LATENCY_FAIL stage=result_marker reason=duplicate_marker count=${MARKER_COUNT} log=${LOG_FILE}" >&2
	exit 1
fi

RESULT_LINE=$(grep '^PWRKEY_LATENCY_RESULT=' "${LOG_FILE}")
if ! [[ "${RESULT_LINE}" =~ ^PWRKEY_LATENCY_RESULT=(PASS|FAIL|NO_PRESS|IRQ_MISSING|INPUT_LATE|WAKE_LATE)([[:space:]].*)?$ ]]; then
	echo "PWRKEY_ERR stage=result_marker reason=malformed_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
	echo "PWRKEY_LATENCY_FAIL stage=result_marker reason=malformed_marker log=${LOG_FILE}" >&2
	exit 1
fi
RESULT_KIND="${BASH_REMATCH[1]}"
RESULT_STAGE=$(sed -n 's/.*[[:space:]]stage=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)
RESULT_REASON=$(sed -n 's/.*[[:space:]]reason=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)

case "${RESULT_KIND}" in
PASS)
	if [ -z "${RESULT_REASON}" ]; then
		echo "PWRKEY_ERR stage=result_marker reason=missing_reason line=${RESULT_LINE}" >> "${LOG_FILE}"
		echo "PWRKEY_LATENCY_FAIL stage=result_marker reason=missing_reason log=${LOG_FILE}" >&2
		exit 1
	fi
	echo "PWRKEY_LATENCY_OK reason=${RESULT_REASON} log=${LOG_FILE}"
	exit 0
	;;
FAIL)
	echo "PWRKEY_LATENCY_FAIL stage=${RESULT_STAGE:-verify} reason=${RESULT_REASON:-failed} log=${LOG_FILE}" >&2
	exit 1
	;;
NO_PRESS)
	echo "PWRKEY_LATENCY_NO_PRESS status=UNTESTED reason=${RESULT_REASON:-no_physical_press_observed} log=${LOG_FILE}" >&2
	exit 3
	;;
IRQ_MISSING)
	echo "PWRKEY_LATENCY_IRQ_MISSING reason=${RESULT_REASON:-irq_missing} log=${LOG_FILE}" >&2
	exit 4
	;;
INPUT_LATE)
	echo "PWRKEY_LATENCY_INPUT_LATE reason=${RESULT_REASON:-input_late} log=${LOG_FILE}" >&2
	exit 5
	;;
WAKE_LATE)
	echo "PWRKEY_LATENCY_WAKE_LATE reason=${RESULT_REASON:-wake_late} log=${LOG_FILE}" >&2
	exit 6
	;;
esac
