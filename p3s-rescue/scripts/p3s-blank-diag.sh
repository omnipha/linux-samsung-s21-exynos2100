#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-blank-diag.sh — Host-driven SSH diagnostic for display gray-after-blank
# and delayed power-key wake on p3s / mb011 (#129).
#
# Separates #129 hypotheses on a running kernel (without kernel changes or
# flashing) in a short, recoverable sequence that leaves the display awake and
# the desktop session usable:
#   1. Preflight: verify boot_id, pstore, /dev/fb0, DPMS, backlight, Wayland output.
#   2. Document available DCS interfaces (v83 exposes DCS 0x51 only via sysfs;
#      DCS 0x28/0x29 and DCS readback require a kernel change).
#   3. Phase A: save /dev/fb0, blank without black fill (wlr-randr --off),
#      wait briefly, record dpms/bl_power/actual_brightness/fb0_nonzero/battery,
#      then wake cleanly.
#   4. Phase B: fill /dev/fb0 with black (0x00), blank (wlr-randr --off), wait,
#      record the same metrics, restore saved /dev/fb0, then wake cleanly.
#   5. Phase C: capture s2mps23-pwrkey IRQ counts + bounded journal window for
#      keel, systemd-logind, p3s-dpms-bl-sync, and kernel display/key messages.
#   6. Post-check: verify boot_id unchanged, pstore unchanged, display awake, and
#      keel/deck/rudder running.
#
# Usage:
#   p3s-rescue/scripts/p3s-blank-diag.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run            Validate options & print plan without SSH (default)
#   --run                Execute diagnostic sequence over SSH on target
#   --host [USER@]HOST   Target SSH host (default: 192.168.178.155)
#   --user USER          SSH user if target omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --log FILE           Write captured diagnostic log to FILE
#   --wait-secs N        Hold duration (1..15s) per blank phase (default: 2)
#   --journal-mins N     Lookback minutes (1..1440) for journal capture (default: 20)
#   -h, --help           Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK or BLANK_DIAG_OK (BLANK_DIAG_RESULT=MEASURED)
#   1 = BLANK_DIAG_FAIL (SSH, preflight, restore, wake, session, boot_id, pstore, marker)
#   2 = invalid CLI usage
#   3 = BLANK_DIAG_SYNC_FAIL (blank ran & screen restored, but DBV 0 / bl_power=4 not reached)

set -euo pipefail

# Pure classifier shared identically between remote payload (via `declare -f`)
# and host-only unit tests (`P3S_BLANK_SOURCE_ONLY=1`).
p3s_blank_classify_facts() {
	local boot_match="${1:-0}"
	local pstore_delta="${2:-999}"
	local awake_ok="${3:-0}"
	local pa_dpms="${4:-unknown}"
	local pa_bl="${5:-unknown}"
	local pa_abr="${6:-unknown}"
	local pa_fb_nz="${7:-unknown}"
	local pb_dpms="${8:-unknown}"
	local pb_bl="${9:-unknown}"
	local pb_abr="${10:-unknown}"
	local pb_fb_nz="${11:-unknown}"
	local fb0_restored="${12:-0}"
	local wake_ok="${13:-0}"
	local session_ok="${14:-0}"
	local dcs_0x28="${15:-no}"
	local pwr_delta="${16:-unknown}"

	if [ "${boot_match}" != "1" ]; then
		echo "BLANK_DIAG_RESULT=FAIL stage=boot_id reason=boot_id_changed"
		return 0
	fi
	case "${pstore_delta}" in
	''|*[!0-9-]*)
		echo "BLANK_DIAG_RESULT=FAIL stage=pstore reason=invalid_pstore_delta val=${pstore_delta}"
		return 0
		;;
	esac
	if [ "${pstore_delta}" -ne 0 ]; then
		echo "BLANK_DIAG_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=${pstore_delta}"
		return 0
	fi
	if [ "${fb0_restored}" != "1" ]; then
		echo "BLANK_DIAG_RESULT=FAIL stage=fb0_restore reason=fb0_restore_failed"
		return 0
	fi
	if [ "${wake_ok}" != "1" ]; then
		echo "BLANK_DIAG_RESULT=FAIL stage=wake reason=display_failed_to_wake"
		return 0
	fi
	if [ "${session_ok}" != "1" ]; then
		echo "BLANK_DIAG_RESULT=FAIL stage=session reason=session_not_usable"
		return 0
	fi
	if [ "${awake_ok}" != "1" ]; then
		echo "BLANK_DIAG_RESULT=FAIL stage=preflight reason=baseline_not_awake"
		return 0
	fi

	if [ "${pa_dpms}" != "On" ] && [ "${pa_bl}" = "4" ] && [ "${pa_abr}" = "0" ] \
	   && [ "${pb_dpms}" != "On" ] && [ "${pb_bl}" = "4" ] && [ "${pb_abr}" = "0" ]; then
		if [ "${pa_fb_nz}" = "0" ] && [ "${pb_fb_nz}" = "0" ]; then
			echo "BLANK_DIAG_RESULT=MEASURED reason=fb0_already_zero_on_dpms_off dcs_0x28=${dcs_0x28} pa_fb_nz=${pa_fb_nz} pb_fb_nz=${pb_fb_nz} pwr_irq_delta=${pwr_delta}"
			return 0
		fi
		if [ "${pb_fb_nz}" = "0" ]; then
			echo "BLANK_DIAG_RESULT=MEASURED reason=fb0_retained_on_dpms_off_separated dcs_0x28=${dcs_0x28} pa_fb_nz=${pa_fb_nz} pb_fb_nz=${pb_fb_nz} pwr_irq_delta=${pwr_delta}"
			return 0
		fi
		echo "BLANK_DIAG_RESULT=MEASURED reason=fb0_nonzero_after_black_fill dcs_0x28=${dcs_0x28} pa_fb_nz=${pa_fb_nz} pb_fb_nz=${pb_fb_nz} pwr_irq_delta=${pwr_delta}"
		return 0
	fi

	echo "BLANK_DIAG_RESULT=SYNC_FAIL stage=blank_sync reason=dbv0_not_reached pa_dpms=${pa_dpms} pa_bl=${pa_bl} pa_abr=${pa_abr} pb_dpms=${pb_dpms} pb_bl=${pb_bl} pb_abr=${pb_abr} dcs_0x28=${dcs_0x28}"
	return 0
}

if [ "${P3S_BLANK_SOURCE_ONLY:-0}" = "1" ]; then
	return 0 2>/dev/null || exit 0
fi

# shellcheck source=p3s-data-root.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/p3s-data-root.sh"

DEFAULT_LOG_DIR="$(p3s_mb011_path "build/display129-logs")"
LOG_DIR="${P3S_BLANK_DIAG_LOG_DIR:-${DEFAULT_LOG_DIR}}"
TARGET_ARG="${P3S_SSH_HOST:-192.168.178.155}"
TARGET_SET=0
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
MODE="dry-run"
WAIT_SECS="${P3S_BLANK_WAIT_SECS:-2}"
JOURNAL_MINS="${P3S_BLANK_JOURNAL_MINS:-20}"
LOG_FILE=""

usage() {
	sed -n '2,42p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run)      MODE="dry-run"; shift ;;
	--run)          MODE="run"; shift ;;
	--host)         require_arg $# "$1"; TARGET_ARG="$2"; TARGET_SET=1; shift 2 ;;
	--user)         require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)         require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)     require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts)  require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--log)          require_arg $# "$1"; LOG_FILE="$2"; shift 2 ;;
	--wait-secs)    require_arg $# "$1"; WAIT_SECS="$2"; shift 2 ;;
	--journal-mins) require_arg $# "$1"; JOURNAL_MINS="$2"; shift 2 ;;
	-h|--help)      usage; exit 0 ;;
	--)             shift; break ;;
	-*)             echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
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

case "${WAIT_SECS}" in
''|*[!0-9]*)
	echo "ERROR: invalid --wait-secs: ${WAIT_SECS}" >&2
	exit 2
	;;
esac
if [ "${WAIT_SECS}" -lt 1 ] || [ "${WAIT_SECS}" -gt 15 ]; then
	echo "ERROR: --wait-secs must be between 1 and 15 (got ${WAIT_SECS})" >&2
	exit 2
fi

case "${JOURNAL_MINS}" in
''|*[!0-9]*)
	echo "ERROR: invalid --journal-mins: ${JOURNAL_MINS}" >&2
	exit 2
	;;
esac
if [ "${JOURNAL_MINS}" -lt 1 ] || [ "${JOURNAL_MINS}" -gt 1440 ]; then
	echo "ERROR: --journal-mins must be between 1 and 1440 (got ${JOURNAL_MINS})" >&2
	exit 2
fi

if [[ "${TARGET_ARG}" == *@* ]]; then
	SSH_TARGET="${TARGET_ARG}"
else
	SSH_TARGET="${SSH_USER}@${TARGET_ARG}"
fi

if [ -z "${LOG_FILE}" ]; then
	LOG_FILE="${LOG_DIR}/run-$(date -u +%Y%m%dT%H%M%SZ).log"
fi

if [ "${MODE}" = "dry-run" ]; then
	echo "PLAN: ssh ${SSH_TARGET} read-only/ephemeral blanking diagnostic (#129)"
	echo "PLAN: save /dev/fb0 -> Phase A blank (${WAIT_SECS}s, no black fill) -> wake -> Phase B blank (${WAIT_SECS}s, fb0 black fill) -> restore fb0 -> wake"
	echo "PLAN: inspect DCS sysfs/debugfs capabilities, s2mps23-pwrkey IRQs, and ${JOURNAL_MINS}m journal window"
	echo "PLAN: write log to ${LOG_FILE}"
	echo "DRY_RUN_OK target=${SSH_TARGET} wait_secs=${WAIT_SECS} journal_mins=${JOURNAL_MINS}"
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

CLASSIFY_FN=$(declare -f p3s_blank_classify_facts)
REMOTE_PAYLOAD=$(cat <<EOF
set -euo pipefail
export PATH="\${PATH}:/sbin:/usr/sbin"
WAIT_SECS=${WAIT_SECS}
JOURNAL_MINS=${JOURNAL_MINS}
SYS_ROOT="\${P3S_TEST_SYS_ROOT:-}"
FB0_DEV="\${P3S_TEST_FB0_DEV:-/dev/fb0}"
${CLASSIFY_FN}
EOF
cat <<'REMOTE_EOF'

FB0_BACKUP=""
FB0_BYTES=0
FB0_RESTORED=0
RT_DIR=""
WL_DISP=""
WL_OUT=""

cleanup_restore() {
	set +e
	if [ -n "${FB0_BACKUP}" ] && [ -f "${FB0_BACKUP}" ] && [ "${FB0_RESTORED}" -ne 1 ] && [ "${FB0_BYTES}" -gt 0 ]; then
		write_fb0_from_file "${FB0_BACKUP}" "${FB0_BYTES}" 2>/dev/null || true
	fi
	if [ -n "${RT_DIR}" ] && [ -n "${WL_DISP}" ] && [ -n "${WL_OUT}" ] && command -v wlr-randr >/dev/null 2>&1; then
		XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
	fi
	if [ -n "${FB0_BACKUP}" ] && [ -f "${FB0_BACKUP}" ]; then
		rm -f "${FB0_BACKUP}" 2>/dev/null || true
	fi
}
trap cleanup_restore EXIT

run_priv() {
	if [ -n "${SYS_ROOT}" ]; then
		"$@"
	else
		sudo -n "$@"
	fi
}

save_fb0_to_file() {
	run_priv python3 - "${FB0_DEV}" "$1" "$2" <<'PYEOF'
import sys
fb_dev, dst_path, nbytes = sys.argv[1], sys.argv[2], int(sys.argv[3])
copied = 0
with open(fb_dev, "rb") as src, open(dst_path, "wb") as dst:
    while copied < nbytes:
        chunk = src.read(min(65536, nbytes - copied))
        if not chunk:
            break
        dst.write(chunk)
        copied += len(chunk)
if copied != nbytes:
    raise SystemExit(f"short read from {fb_dev}: {copied} != {nbytes}")
PYEOF
}

read_one() {
	if [ -r "$1" ]; then
		tr -d '[:space:]' < "$1"
	else
		echo "missing"
	fi
}

sample_fb0_stats() {
	run_priv python3 - "${FB0_DEV}" "$1" <<'PYEOF'
import hashlib, sys
fb_dev, nbytes = sys.argv[1], int(sys.argv[2])
h = hashlib.sha256()
nz = 0
rem = nbytes
with open(fb_dev, "rb") as fh:
    while rem > 0:
        chunk = fh.read(min(65536, rem))
        if not chunk:
            break
        h.update(chunk)
        # Count non-zero chunks via bytes.count(0) in C speed
        nz += len(chunk) - chunk.count(0)
        rem -= len(chunk)
print(f"{h.hexdigest()} {nz}")
PYEOF
}

write_fb0_from_file() {
	run_priv python3 - "${FB0_DEV}" "$1" "$2" <<'PYEOF'
import sys
fb_dev, src_path, nbytes = sys.argv[1], sys.argv[2], int(sys.argv[3])
written = 0
with open(src_path, "rb") as src, open(fb_dev, "r+b", buffering=0) as dst:
    while written < nbytes:
        chunk = src.read(min(65536, nbytes - written))
        if not chunk:
            break
        dst.write(chunk)
        written += len(chunk)
if written != nbytes:
    raise SystemExit(f"short write to {fb_dev}: {written} != {nbytes}")
PYEOF
}

fill_fb0_zero() {
	run_priv python3 - "${FB0_DEV}" "$1" <<'PYEOF'
import sys
fb_dev, nbytes = sys.argv[1], int(sys.argv[2])
zero = b"\x00" * 65536
written = 0
with open(fb_dev, "r+b", buffering=0) as dst:
    while written < nbytes:
        n = min(65536, nbytes - written)
        dst.write(zero[:n])
        written += n
PYEOF
}

pwrkey_irq_sum() {
	awk '/s2mps23-pwrkey|pwrkey/ {
		for (i = 2; i <= NF; i++) {
			if ($i ~ /^[0-9]+$/) sum += $i
			else break
		}
	}
	END { print sum + 0 }' "${SYS_ROOT}/proc/interrupts" 2>/dev/null || echo "0"
}

check_session_procs() {
	if [ -n "${SYS_ROOT}" ] && [ -r "${SYS_ROOT}/session_ok" ]; then
		read_one "${SYS_ROOT}/session_ok"
		return 0
	fi
	local have_keel=0 have_deck=0 have_rudder=0 exe="" pid=""
	for pdir in /proc/[0-9]*; do
		[ -d "${pdir}" ] || continue
		pid="${pdir#/proc/}"
		exe=$(readlink -f "${pdir}/exe" 2>/dev/null || true)
		case "${exe}" in
		/usr/bin/keel)     have_keel=1 ;;
		/usr/libexec/deck) have_deck=1 ;;
		/usr/bin/rudder)   have_rudder=1 ;;
		esac
	done
	if [ "${have_keel}" -eq 1 ] && [ "${have_deck}" -eq 1 ] && [ "${have_rudder}" -eq 1 ]; then
		echo "1"
	else
		echo "0"
	fi
}

STAGE="preflight"
BOOT_BEFORE=$(cat "${SYS_ROOT}/proc/sys/kernel/random/boot_id")
PSTORE_BEFORE=$({ run_priv find "${SYS_ROOT}/sys/fs/pstore" -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')
UPTIME_SECS=$(awk '{print int($1)}' "${SYS_ROOT}/proc/uptime")
TEST_START_UTC=$(date -u +%Y-%m-%d\ %H:%M:%S)
echo "META_BEFORE: kernel=$(uname -r) uptime=${UPTIME_SECS}s boot_before=${BOOT_BEFORE} pstore_before=${PSTORE_BEFORE} start_utc=${TEST_START_UTC}"

DPMS_PATH=""
for p in "${SYS_ROOT}"/sys/class/drm/card*-*/dpms; do
	[ -e "$p" ] || continue
	if [ "$(read_one "$(dirname -- "$p")/status")" = "connected" ]; then
		DPMS_PATH="$p"
		break
	fi
done
if [ -z "${DPMS_PATH}" ]; then
	echo "BLANK_ERR stage=${STAGE} rc=1: no connected DRM connector dpms sysfs node"
	exit 1
fi

BL_DIR="${SYS_ROOT}/sys/class/backlight/s6e3had-backlight"
if [ ! -d "${BL_DIR}" ]; then
	echo "BLANK_ERR stage=${STAGE} rc=1: missing ${BL_DIR}"
	exit 1
fi

if [ ! -e "${FB0_DEV}" ]; then
	echo "BLANK_ERR stage=${STAGE} rc=1: ${FB0_DEV} not present"
	exit 1
fi

VSIZE=$(read_one "${SYS_ROOT}/sys/class/graphics/fb0/virtual_size")
STRIDE=$(read_one "${SYS_ROOT}/sys/class/graphics/fb0/stride")
BPP=$(read_one "${SYS_ROOT}/sys/class/graphics/fb0/bits_per_pixel")
VRES="${VSIZE#*,}"
case "${VRES}:${STRIDE}" in
''|*[!0-9:]*)
	echo "BLANK_ERR stage=${STAGE} rc=1: invalid fb0 geometry virtual_size=${VSIZE} stride=${STRIDE}"
	exit 1
	;;
esac
FB0_BYTES=$((VRES * STRIDE))
if [ "${FB0_BYTES}" -le 0 ] || [ "${FB0_BYTES}" -gt 33554432 ]; then
	echo "BLANK_ERR stage=${STAGE} rc=1: unexpected FB0_BYTES=${FB0_BYTES}"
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
	echo "BLANK_ERR stage=${STAGE} rc=1: no Wayland socket under ${RT_DIR}"
	exit 1
fi
if ! command -v wlr-randr >/dev/null 2>&1; then
	echo "BLANK_ERR stage=${STAGE} rc=1: wlr-randr missing"
	exit 1
fi
WLR_OUT=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
WL_OUT=$(awk '/^[^[:space:]]/ { print $1; exit }' <<< "${WLR_OUT}")
if [ -z "${WL_OUT}" ]; then
	echo "BLANK_ERR stage=${STAGE} rc=1: no output reported by wlr-randr"
	exit 1
fi

STAGE="dcs_inventory"
BL_ATTRS=$(ls -1 "${BL_DIR}" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
DSIM_DBG=$(run_priv find "${SYS_ROOT}/sys/kernel/debug" -maxdepth 3 -iname '*dsim*' -o -iname '*dpu*' -o -iname '*s6e3had*' 2>/dev/null | tr '\n' ',' | sed 's/,$//' || true)
HAS_DEVMEM=0
[ -c "${SYS_ROOT}/dev/mem" ] && HAS_DEVMEM=1
echo "DCS_CAPABILITIES: bl_dir=${BL_DIR} attrs=${BL_ATTRS:-none} debugfs=${DSIM_DBG:-none} devmem=${HAS_DEVMEM} write_0x51=sysfs_bl_power_brightness write_0x28_0x29=none_needs_kernel_change readback=none_needs_kernel_change"

STAGE="ensure_awake"
ENABLED_INIT=$(awk '/Enabled:/ { print $2; exit }' <<< "${WLR_OUT}")
if [ "${ENABLED_INIT}" != "yes" ]; then
	XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
	sleep 1
fi
WLR_AWAKE=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
ENABLED_BASE=$(awk '/Enabled:/ { print $2; exit }' <<< "${WLR_AWAKE}")
DPMS_BASE=$(read_one "${DPMS_PATH}")
BL_BASE=$(read_one "${BL_DIR}/bl_power")
BR_BASE=$(read_one "${BL_DIR}/brightness")
ABR_BASE=$(read_one "${BL_DIR}/actual_brightness")
SYNC_ACTIVE=$(systemctl is-active p3s-dpms-bl-sync.service 2>/dev/null || true)
PWR_IRQ_BEFORE=$(pwrkey_irq_sum)

AWAKE_OK=0
if [ "${ENABLED_BASE}" = "yes" ] && [ "${DPMS_BASE}" = "On" ] && [ "${BL_BASE}" = "0" ]; then
	case "${ABR_BASE}" in
	''|*[!0-9]*) ;;
	*) [ "${ABR_BASE}" -gt 0 ] && AWAKE_OK=1 ;;
	esac
fi
echo "BASELINE: output=${WL_OUT} enabled=${ENABLED_BASE:-unknown} dpms=${DPMS_BASE} bl_power=${BL_BASE} brightness=${BR_BASE} actual_brightness=${ABR_BASE} sync=${SYNC_ACTIVE:-unknown} fb0=${VSIZE}@bpp${BPP}_stride${STRIDE}_bytes${FB0_BYTES}"

STAGE="save_fb0"
FB0_BACKUP=$(mktemp /tmp/p3s-fb0-backup.XXXXXX)
chmod 0600 "${FB0_BACKUP}"
save_fb0_to_file "${FB0_BACKUP}" "${FB0_BYTES}" || {
	echo "BLANK_ERR stage=${STAGE} rc=$?: failed to save /dev/fb0"
	exit 1
}
FB_ORIG_STATS=$(sample_fb0_stats "${FB0_BYTES}") || {
	echo "BLANK_ERR stage=${STAGE} rc=$?: failed to hash /dev/fb0"
	exit 1
}
read -r FB0_ORIG_SHA FB0_ORIG_NZ <<< "${FB_ORIG_STATS}"
echo "FB0_SAVED: bytes=${FB0_BYTES} sha256=${FB0_ORIG_SHA} nonzero_bytes=${FB0_ORIG_NZ}"

echo "=== POWER_SUPPLY_BASELINE ==="
for ps in "${SYS_ROOT}"/sys/class/power_supply/*; do
	[ -d "$ps" ] || continue
	echo "ps=$(basename -- "$ps") status=$(read_one "$ps/status") current_now=$(read_one "$ps/current_now") voltage_now=$(read_one "$ps/voltage_now")"
done

STAGE="phase_a_blank_no_fill"
XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --off >/dev/null 2>&1 || true
sleep "${WAIT_SECS}"
PA_DPMS=$(read_one "${DPMS_PATH}")
PA_BL=$(read_one "${BL_DIR}/bl_power")
PA_BR=$(read_one "${BL_DIR}/brightness")
PA_ABR=$(read_one "${BL_DIR}/actual_brightness")
PA_STATS=$(sample_fb0_stats "${FB0_BYTES}") || {
	echo "BLANK_ERR stage=${STAGE} rc=$?: failed to read /dev/fb0"
	exit 1
}
read -r PA_FB_SHA PA_FB_NZ <<< "${PA_STATS}"
PA_BAT_ST=$(read_one "${SYS_ROOT}/sys/class/power_supply/max170xx_battery/status")
PA_BAT_CUR=$(read_one "${SYS_ROOT}/sys/class/power_supply/max170xx_battery/current_now")
echo "PHASE_A_NO_FILL: dpms=${PA_DPMS} bl_power=${PA_BL} brightness=${PA_BR} actual_brightness=${PA_ABR} fb0_sha256=${PA_FB_SHA} fb0_nonzero=${PA_FB_NZ} bat_status=${PA_BAT_ST} current_now=${PA_BAT_CUR}"

XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
for _i in 1 2 3 4 5 6; do
	sleep 0.5
	if [ "$(read_one "${DPMS_PATH}")" = "On" ] && [ "$(read_one "${BL_DIR}/bl_power")" = "0" ]; then
		break
	fi
done

STAGE="phase_b_black_fill_blank"
fill_fb0_zero "${FB0_BYTES}" || {
	echo "BLANK_ERR stage=${STAGE} rc=$?: failed to black-fill /dev/fb0"
	exit 1
}
XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --off >/dev/null 2>&1 || true
sleep "${WAIT_SECS}"
PB_DPMS=$(read_one "${DPMS_PATH}")
PB_BL=$(read_one "${BL_DIR}/bl_power")
PB_BR=$(read_one "${BL_DIR}/brightness")
PB_ABR=$(read_one "${BL_DIR}/actual_brightness")
PB_STATS=$(sample_fb0_stats "${FB0_BYTES}") || {
	echo "BLANK_ERR stage=${STAGE} rc=$?: failed to read /dev/fb0"
	exit 1
}
read -r PB_FB_SHA PB_FB_NZ <<< "${PB_STATS}"
PB_BAT_ST=$(read_one "${SYS_ROOT}/sys/class/power_supply/max170xx_battery/status")
PB_BAT_CUR=$(read_one "${SYS_ROOT}/sys/class/power_supply/max170xx_battery/current_now")
echo "PHASE_B_BLACK_FILL: dpms=${PB_DPMS} bl_power=${PB_BL} brightness=${PB_BR} actual_brightness=${PB_ABR} fb0_sha256=${PB_FB_SHA} fb0_nonzero=${PB_FB_NZ} bat_status=${PB_BAT_ST} current_now=${PB_BAT_CUR}"

STAGE="restore_and_wake"
if write_fb0_from_file "${FB0_BACKUP}" "${FB0_BYTES}"; then
	FB0_RESTORED=1
else
	FB0_RESTORED=0
fi
rm -f "${FB0_BACKUP}"
FB0_BACKUP=""

XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr --output "${WL_OUT}" --on >/dev/null 2>&1 || true
for _i in 1 2 3 4 5 6; do
	sleep 0.5
	if [ "$(read_one "${DPMS_PATH}")" = "On" ] && [ "$(read_one "${BL_DIR}/bl_power")" = "0" ]; then
		break
	fi
done

WLR_END=$(XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true)
ENABLED_END=$(awk '/Enabled:/ { print $2; exit }' <<< "${WLR_END}")
DPMS_END=$(read_one "${DPMS_PATH}")
BL_END=$(read_one "${BL_DIR}/bl_power")
BR_END=$(read_one "${BL_DIR}/brightness")
ABR_END=$(read_one "${BL_DIR}/actual_brightness")
WAKE_OK=0
if [ "${ENABLED_END}" = "yes" ] && [ "${DPMS_END}" = "On" ] && [ "${BL_END}" = "0" ]; then
	case "${ABR_END}" in
	''|*[!0-9]*) ;;
	*) [ "${ABR_END}" -gt 0 ] && WAKE_OK=1 ;;
	esac
fi
SESSION_OK=$(check_session_procs)
echo "POST_WAKE: enabled=${ENABLED_END:-unknown} dpms=${DPMS_END} bl_power=${BL_END} brightness=${BR_END} actual_brightness=${ABR_END} fb0_restored=${FB0_RESTORED} wake_ok=${WAKE_OK} session_ok=${SESSION_OK}"

STAGE="irq_and_journal"
PWR_IRQ_AFTER=$(pwrkey_irq_sum)
PWR_IRQ_DELTA=$((PWR_IRQ_AFTER - PWR_IRQ_BEFORE))
echo "=== PWRKEY_IRQ_BEGIN ==="
grep -E 's2mps23-pwrkey|pwrkey' "${SYS_ROOT}/proc/interrupts" 2>/dev/null || echo "(no pwrkey irq match)"
echo "pwrkey_irq_before=${PWR_IRQ_BEFORE} pwrkey_irq_after=${PWR_IRQ_AFTER} pwrkey_irq_delta=${PWR_IRQ_DELTA}"
grep -E 'HandlePowerKey' "${SYS_ROOT}/etc/systemd/logind.conf" "${SYS_ROOT}"/etc/systemd/logind.conf.d/*.conf 2>/dev/null || true
echo "=== PWRKEY_IRQ_END ==="

echo "=== JOURNAL_WINDOW_BEGIN (last ${JOURNAL_MINS}m) ==="
echo "--- p3s-dpms-bl-sync ---"
run_priv journalctl -u p3s-dpms-bl-sync.service --since "${JOURNAL_MINS} min ago" --no-pager -n 60 2>&1 || true
echo "--- systemd-logind ---"
run_priv journalctl -u systemd-logind.service --since "${JOURNAL_MINS} min ago" --no-pager -n 60 2>&1 || true
echo "--- keel/display ---"
run_priv journalctl --since "${JOURNAL_MINS} min ago" --no-pager -n 120 2>&1 | grep -iE 'keel|Turning off|Turning on|output|dpms|power|idle|exynos-dsim|s6e3had|s2mps23' | tail -n 60 || true
echo "--- dmesg display/pwrkey ---"
run_priv dmesg 2>&1 | grep -iE 'exynos-dsim-backlight|s6e3had|simpledrm|DECON|s2mps23|pwrkey' | tail -n 40 || true
echo "=== JOURNAL_WINDOW_END ==="

STAGE="post_meta"
BOOT_AFTER=$(cat "${SYS_ROOT}/proc/sys/kernel/random/boot_id")
PSTORE_AFTER=$({ run_priv find "${SYS_ROOT}/sys/fs/pstore" -maxdepth 1 -type f 2>/dev/null || true; } | wc -l | tr -d '[:space:]')
BOOT_MATCH=0
[ "${BOOT_BEFORE}" = "${BOOT_AFTER}" ] && BOOT_MATCH=1
PSTORE_DELTA=$((PSTORE_AFTER - PSTORE_BEFORE))
echo "META_AFTER: boot_after=${BOOT_AFTER} boot_match=${BOOT_MATCH} pstore_after=${PSTORE_AFTER} pstore_delta=${PSTORE_DELTA}"

STAGE="verify"
p3s_blank_classify_facts \
	"${BOOT_MATCH}" "${PSTORE_DELTA}" "${AWAKE_OK}" \
	"${PA_DPMS}" "${PA_BL}" "${PA_ABR}" "${PA_FB_NZ}" \
	"${PB_DPMS}" "${PB_BL}" "${PB_ABR}" "${PB_FB_NZ}" \
	"${FB0_RESTORED}" "${WAKE_OK}" "${SESSION_OK}" \
	"no" "${PWR_IRQ_DELTA}"
REMOTE_EOF
)

set +e
DIAG_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" 2>&1 <<< "${REMOTE_PAYLOAD}")
REMOTE_RC=$?
set -e

{
	echo "### p3s-blank-diag run ($(date -u +%Y-%m-%dT%H%M%SZ))"
	echo "TARGET=${SSH_TARGET}"
	printf '%s\n' "${DIAG_OUT}"
	if [ "${REMOTE_RC}" -ne 0 ] && ! grep -q '^BLANK_ERR ' <<< "${DIAG_OUT}"; then
		echo "BLANK_ERR stage=remote_exec rc=${REMOTE_RC}"
	fi
} > "${LOG_FILE}"

cat "${LOG_FILE}"

if [ "${REMOTE_RC}" -ne 0 ]; then
	ERR_STAGE=$(sed -n 's/^BLANK_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "BLANK_DIAG_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

MARKER_COUNT=$(grep -c '^BLANK_DIAG_RESULT=' <<< "${DIAG_OUT}" || true)
if [ "${MARKER_COUNT}" -eq 0 ]; then
	echo "BLANK_ERR stage=result_marker reason=missing_marker" >> "${LOG_FILE}"
	echo "BLANK_DIAG_FAIL stage=result_marker reason=missing_marker log=${LOG_FILE}" >&2
	exit 1
fi
if [ "${MARKER_COUNT}" -gt 1 ]; then
	echo "BLANK_ERR stage=result_marker reason=duplicate_marker count=${MARKER_COUNT}" >> "${LOG_FILE}"
	echo "BLANK_DIAG_FAIL stage=result_marker reason=duplicate_marker count=${MARKER_COUNT} log=${LOG_FILE}" >&2
	exit 1
fi

RESULT_LINE=$(grep '^BLANK_DIAG_RESULT=' <<< "${DIAG_OUT}")
if ! [[ "${RESULT_LINE}" =~ ^BLANK_DIAG_RESULT=(MEASURED|SYNC_FAIL|FAIL)([[:space:]].*)?$ ]]; then
	echo "BLANK_ERR stage=result_marker reason=malformed_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
	echo "BLANK_DIAG_FAIL stage=result_marker reason=malformed_marker log=${LOG_FILE}" >&2
	exit 1
fi
RESULT_KIND="${BASH_REMATCH[1]}"
RESULT_STAGE=$(sed -n 's/.*[[:space:]]stage=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)
RESULT_REASON=$(sed -n 's/.*[[:space:]]reason=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)

case "${RESULT_KIND}" in
MEASURED)
	if [ -z "${RESULT_REASON}" ]; then
		echo "BLANK_ERR stage=result_marker reason=missing_reason line=${RESULT_LINE}" >> "${LOG_FILE}"
		echo "BLANK_DIAG_FAIL stage=result_marker reason=missing_reason log=${LOG_FILE}" >&2
		exit 1
	fi
	echo "BLANK_DIAG_OK reason=${RESULT_REASON} log=${LOG_FILE}"
	exit 0
	;;
SYNC_FAIL)
	echo "BLANK_DIAG_SYNC_FAIL stage=${RESULT_STAGE:-blank_sync} reason=${RESULT_REASON:-dbv0_not_reached} log=${LOG_FILE}" >&2
	exit 3
	;;
FAIL)
	echo "BLANK_DIAG_FAIL stage=${RESULT_STAGE:-verify} reason=${RESULT_REASON:-failed} log=${LOG_FILE}" >&2
	exit 1
	;;
esac
