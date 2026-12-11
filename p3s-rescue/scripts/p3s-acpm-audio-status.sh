#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-acpm-audio-status.sh — Read-only host SSH probe for Exynos ACPM
# firmware/mailbox readiness and audio DT/kernel path state on mb011 (#60).
# Defaults to --dry-run (zero SSH, no writes, no insmod, no firmware load,
# no clock/power state change). Only queries the device with --run.
#
# Usage:
#   p3s-rescue/scripts/p3s-acpm-audio-status.sh [OPTIONS] [USER@]HOST
#
# Options:
#   --dry-run            Validate local options & print plan without SSH (default)
#   --run                Run read-only ACPM/DT/kconfig/dmesg check via SSH
#   --host [USER@]HOST   Target SSH host (default: 192.168.178.155)
#   --user USER          SSH user if target omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --log FILE           Write captured output to FILE
#   -h, --help           Show this help
#
# Exit codes:
#   0 = DRY_RUN_OK, ACPM_AUDIO_READY (ACPM/mailbox bound + all audio DT/driver
#       prerequisites enabled; does not verify playback), or ACPM_AUDIO_NO_HW
#       (FW interface missing, kconfig unreadable with unverified build options,
#       or audio DT/driver prerequisites disabled/absent)
#   1 = SSH error, stage failure, or missing/truncated/malformed/duplicate remote
#       result marker (ACPM_AUDIO_FAIL)
#   2 = invalid CLI usage

set -euo pipefail

# Pure classifier shared identically between the remote execution stream (via
# `declare -f`) and host-only classifier unit tests (`P3S_ACPM_SOURCE_ONLY=1`).
p3s_acpm_classify_facts() {
	local acpm_cfg="${1:-unknown}"
	local fw_iface_bound="${2:-no}"
	local mailbox_bound="${3:-no}"
	local pd_aud_dt="${4:-absent}"
	local cmu_aud_dt="${5:-absent}"
	local cs35l40_dt="${6:-absent}"
	local cs35l40_subsys="${7:-no}"
	local abox_uaif2_dt="${8:-absent}"
	local sound_dt="${9:-absent}"
	local p3s_snd_cfg="${10:-unknown}"
	local mailbox_drv="${11:-unknown}"

	if [ "${fw_iface_bound}" != "yes" ] || [ "${mailbox_bound}" != "yes" ] || [ "${acpm_cfg}" = "unset" ]; then
		echo "ACPM_AUDIO_RESULT=NO_HW reason=fw_interface_missing fw=0 acpm_cfg=${acpm_cfg} fw_drv=${fw_iface_bound} mbox=${mailbox_bound} mbox_drv=${mailbox_drv}"
		return 0
	fi

	if [ "${pd_aud_dt}" != "okay" ] ||
		[ "${cmu_aud_dt}" != "okay" ] ||
		[ "${cs35l40_dt}" != "okay" ] ||
		[ "${cs35l40_subsys}" != "yes" ] ||
		[ "${abox_uaif2_dt}" != "okay" ] ||
		[ "${sound_dt}" != "okay" ] ||
		[ "${p3s_snd_cfg}" = "unset" ]; then
		echo "ACPM_AUDIO_RESULT=NO_HW reason=audio_nodes_disabled fw=1 acpm_cfg=${acpm_cfg} pd_aud=${pd_aud_dt} cmu_aud=${cmu_aud_dt} cs35l40=${cs35l40_dt} subsys_id=${cs35l40_subsys} abox_uaif2=${abox_uaif2_dt} sound=${sound_dt} snd_cfg=${p3s_snd_cfg}"
		return 0
	fi

	if [ "${acpm_cfg}" = "unknown" ] || [ "${p3s_snd_cfg}" = "unknown" ] ||
		{ [ "${acpm_cfg}" != "y" ] && [ "${acpm_cfg}" != "m" ]; } ||
		{ [ "${p3s_snd_cfg}" != "y" ] && [ "${p3s_snd_cfg}" != "m" ]; }; then
		echo "ACPM_AUDIO_RESULT=NO_HW reason=kconfig_unavailable fw=1 acpm_cfg=${acpm_cfg} pd_aud=${pd_aud_dt} cmu_aud=${cmu_aud_dt} cs35l40=${cs35l40_dt} subsys_id=${cs35l40_subsys} abox_uaif2=${abox_uaif2_dt} sound=${sound_dt} snd_cfg=${p3s_snd_cfg}"
		return 0
	fi

	echo "ACPM_AUDIO_RESULT=READY reason=fw_interface_present_and_audio_nodes_enabled evidence=sysfs_acpm_driver+proc_device_tree scope=prereqs_only fw=1 pd_aud=${pd_aud_dt} cmu_aud=${cmu_aud_dt} cs35l40=${cs35l40_dt} subsys_id=${cs35l40_subsys} abox_uaif2=${abox_uaif2_dt} sound=${sound_dt} snd_cfg=${p3s_snd_cfg}"
	return 0
}

if [ "${P3S_ACPM_SOURCE_ONLY:-0}" = "1" ]; then
	return 0 2>/dev/null || exit 0
fi

# shellcheck source=p3s-data-root.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/p3s-data-root.sh"

DEFAULT_LOG_DIR="$(p3s_mb011_path "build/audio60-logs/acpm-audio-status")"
LOG_DIR="${P3S_ACPM_AUDIO_LOG_DIR:-${DEFAULT_LOG_DIR}}"
TARGET_ARG="${P3S_SSH_HOST:-192.168.178.155}"
TARGET_SET=0
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
MODE="dry-run"
LOG_FILE=""

usage() {
	sed -n '2,30p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run)     MODE="dry-run"; shift ;;
	--run)         MODE="run"; shift ;;
	--host)        require_arg $# "$1"; TARGET_ARG="$2"; TARGET_SET=1; shift 2 ;;
	--user)        require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)        require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)    require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts) require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--log)         require_arg $# "$1"; LOG_FILE="$2"; shift 2 ;;
	-h|--help)     usage; exit 0 ;;
	--)            shift; break ;;
	-*)            echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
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

if [[ "${TARGET_ARG}" == *@* ]]; then
	SSH_TARGET="${TARGET_ARG}"
else
	SSH_TARGET="${SSH_USER}@${TARGET_ARG}"
fi

if [ -z "${LOG_FILE}" ]; then
	LOG_FILE="${LOG_DIR}/run-$(date -u +%Y%m%dT%H%M%SZ).log"
fi

if [ "${MODE}" = "dry-run" ]; then
	echo "PLAN: read-only SSH check on ${SSH_TARGET} (/proc/config.gz ACPM/audio symbols, /sys/bus/platform exynos-acpm-protocol & mailbox driver bind, /proc/device-tree fw/power/audio nodes + cs35l40 subsystem-id, bounded read-only dmesg acpm/mailbox/pd_aud lines; zero writes/insmod/power changes)"
	echo "PLAN: write log to ${LOG_FILE}"
	echo "DRY_RUN_OK target=${SSH_TARGET}"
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

REMOTE_PAYLOAD=$(
	printf 'set -euo pipefail\n'
	declare -f p3s_acpm_classify_facts
	cat <<'REMOTE_EOF'
export PATH="${PATH}:/sbin:/usr/sbin"
STAGE="init"

on_err() {
	local rc=$?
	echo "ACPM_AUDIO_ERR stage=${STAGE} rc=${rc}"
}
trap on_err ERR

read_kconfig_sym() {
	local sym="$1"
	if [ ! -r /proc/config.gz ]; then
		echo "unknown"
		return 0
	fi
	local val
	val=$({ zcat /proc/config.gz 2>/dev/null || true; } | awk -F= -v s="${sym}" 'found==0 && $0 ~ ("^" s "=") {print $2; found=1}')
	if [ -n "${val}" ]; then
		echo "${val}"
	else
		echo "unset"
	fi
}

read_dt_str() {
	local prop="$1"
	if [ -r "${prop}" ]; then
		tr -d '\0[:space:]' < "${prop}" 2>/dev/null || true
	fi
}

read_dt_status() {
	local node="$1"
	if [ ! -d "${node}" ]; then
		echo "absent"
		return 0
	fi
	if [ -r "${node}/status" ]; then
		local st
		st=$(read_dt_str "${node}/status")
		echo "${st:-okay}"
	else
		echo "okay"
	fi
}

STAGE="meta"
KERNEL_REL=$(uname -r)
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
echo "META: kernel=${KERNEL_REL} boot_id=${BOOT_ID}"

STAGE="kconfig"
ACPM_CFG=$(read_kconfig_sym "CONFIG_EXYNOS_ACPM_PROTOCOL")
MBOX_CFG=$(read_kconfig_sym "CONFIG_MAILBOX")
ACPM_REG_CFG=$(read_kconfig_sym "CONFIG_REGULATOR_S2MPS2X_ACPM")
ACPM_CLK_CFG=$(read_kconfig_sym "CONFIG_EXYNOS_ACPM_CLK")
SND_SAMSUNG_CFG=$(read_kconfig_sym "CONFIG_SND_SOC_SAMSUNG")
P3S_SND_CFG=$(read_kconfig_sym "CONFIG_SND_SOC_SAMSUNG_P3S_CS35L40")
CS35L41_I2C_CFG=$(read_kconfig_sym "CONFIG_SND_SOC_CS35L41_I2C")
echo "KCONFIG: acpm_protocol=${ACPM_CFG} mailbox=${MBOX_CFG} acpm_reg=${ACPM_REG_CFG} acpm_clk=${ACPM_CLK_CFG} snd_samsung=${SND_SAMSUNG_CFG} p3s_cs35l40=${P3S_SND_CFG} cs35l41_i2c=${CS35L41_I2C_CFG}"

STAGE="fw_interface"
ACPM_DRV_REGISTERED="no"
if [ -d /sys/bus/platform/drivers/exynos-acpm-protocol ]; then
	ACPM_DRV_REGISTERED="yes"
fi

FW_PM_DRV="unbound"
FW_IFACE_BOUND="no"
if [ -L /sys/bus/platform/devices/firmware:power-management/driver ]; then
	FW_PM_PATH=$(readlink -f /sys/bus/platform/devices/firmware:power-management/driver 2>/dev/null || true)
	if [ -n "${FW_PM_PATH}" ]; then
		FW_PM_DRV=$(basename "${FW_PM_PATH}")
	fi
fi
if [ "${FW_PM_DRV}" = "exynos-acpm-protocol" ]; then
	FW_IFACE_BOUND="yes"
fi

MBOX_DRV="unbound"
MBOX_BOUND="no"
if [ -L /sys/bus/platform/devices/15900000.mailbox/driver ]; then
	MBOX_PATH=$(readlink -f /sys/bus/platform/devices/15900000.mailbox/driver 2>/dev/null || true)
	if [ -n "${MBOX_PATH}" ]; then
		MBOX_DRV=$(basename "${MBOX_PATH}")
	fi
fi
if [ "${MBOX_DRV}" = "exynos-acpm-mbox" ]; then
	MBOX_BOUND="yes"
fi

S2MPS_CHILDREN=""
for dev in /sys/bus/platform/devices/firmware:power-management/*; do
	if [ -d "${dev}" ] && [ -L "${dev}/driver" ]; then
		C_DRV_PATH=$(readlink -f "${dev}/driver" 2>/dev/null || true)
		if [ -n "${C_DRV_PATH}" ]; then
			S2MPS_CHILDREN="${S2MPS_CHILDREN} $(basename "${dev}"):$(basename "${C_DRV_PATH}")"
		fi
	fi
done
S2MPS_CHILDREN="${S2MPS_CHILDREN# }"
echo "FW_INTERFACE: acpm_driver_registered=${ACPM_DRV_REGISTERED} fw_pm_drv=${FW_PM_DRV} fw_bound=${FW_IFACE_BOUND} mailbox_drv=${MBOX_DRV} mailbox_bound=${MBOX_BOUND} children=${S2MPS_CHILDREN:-none}"

STAGE="devicetree"
if [ ! -d /proc/device-tree ]; then
	echo "ACPM_AUDIO_ERR stage=${STAGE} rc=1: /proc/device-tree missing"
	exit 1
fi
ACPM_DT=$(read_dt_status /proc/device-tree/firmware/power-management)
MBOX_DT=$(read_dt_status /proc/device-tree/soc@0/mailbox@15900000)
PD_AUD_DT=$(read_dt_status /proc/device-tree/soc@0/power-domain@15861880)
CMU_AUD_DT=$(read_dt_status /proc/device-tree/soc@0/clock-controller@18c00000)
ABOX_UAIF2_DT=$(read_dt_status /proc/device-tree/soc@0/audio-controller@18c50c20)
SOUND_DT=$(read_dt_status /proc/device-tree/sound)

CS35L40_40_DT=$(read_dt_status /proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@40)
CS35L40_41_DT=$(read_dt_status /proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@41)
CS35L40_DT="absent"
if [ "${CS35L40_40_DT}" = "okay" ] && [ "${CS35L40_41_DT}" = "okay" ]; then
	CS35L40_DT="okay"
elif [ "${CS35L40_40_DT}" = "disabled" ] || [ "${CS35L40_41_DT}" = "disabled" ]; then
	CS35L40_DT="disabled"
fi

SUBSYS_40=$(read_dt_str /proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@40/cirrus,subsystem-id)
SUBSYS_41=$(read_dt_str /proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@41/cirrus,subsystem-id)
CS35L40_SUBSYS="no"
if [ -n "${SUBSYS_40}" ] && [ -n "${SUBSYS_41}" ]; then
	CS35L40_SUBSYS="yes"
fi
echo "DEVICETREE: acpm_ipc=${ACPM_DT} mailbox=${MBOX_DT} pd_aud=${PD_AUD_DT} cmu_aud=${CMU_AUD_DT} cs35l40_40=${CS35L40_40_DT} cs35l40_41=${CS35L40_41_DT} subsys_40=${SUBSYS_40:-absent} subsys_41=${SUBSYS_41:-absent} abox_uaif2=${ABOX_UAIF2_DT} sound=${SOUND_DT}"

STAGE="dmesg_acpm"
DMESG_OK=0
DMESG_RAW=""
{ DMESG_RAW=$(sudo -n dmesg 2>/dev/null) && DMESG_OK=1; } || DMESG_OK=0
echo "DMESG_ACPM_STATE: readable=${DMESG_OK}"
echo "=== DMESG_ACPM_BEGIN ==="
if [ "${DMESG_OK}" -eq 1 ]; then
	DMESG_FILTERED=$(printf '%s\n' "${DMESG_RAW}" | awk 'BEGIN{IGNORECASE=1} /acpm|15900000\.mailbox|firmware:power-management|15861880|pd_aud|18c00000|cmu_aud|18c50c20|abox|p3s[-_]cs35l40/' || true)
	if [ -n "${DMESG_FILTERED}" ]; then
		printf '%s\n' "${DMESG_FILTERED}" | tail -n 60
	else
		echo "(none)"
	fi
else
	echo "(unavailable_or_denied)"
fi
echo "=== DMESG_ACPM_END ==="

STAGE="classify"
p3s_acpm_classify_facts \
	"${ACPM_CFG}" \
	"${FW_IFACE_BOUND}" \
	"${MBOX_BOUND}" \
	"${PD_AUD_DT}" \
	"${CMU_AUD_DT}" \
	"${CS35L40_DT}" \
	"${CS35L40_SUBSYS}" \
	"${ABOX_UAIF2_DT}" \
	"${SOUND_DT}" \
	"${P3S_SND_CFG}" \
	"${MBOX_DRV}"
REMOTE_EOF
)

set +e
ACPM_OUT=$("${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_TARGET}" "bash -s" 2>&1 <<< "${REMOTE_PAYLOAD}")
REMOTE_RC=$?
set -e

{
	echo "### p3s-acpm-audio-status run ($(date -u +%Y-%m-%dT%H%M%SZ))"
	echo "TARGET=${SSH_TARGET}"
	printf '%s\n' "${ACPM_OUT}"
	if [ "${REMOTE_RC}" -ne 0 ] && ! grep -q '^ACPM_AUDIO_ERR ' <<< "${ACPM_OUT}"; then
		echo "ACPM_AUDIO_ERR stage=remote_exec rc=${REMOTE_RC}"
	fi
} > "${LOG_FILE}"

cat "${LOG_FILE}"

if [ "${REMOTE_RC}" -ne 0 ]; then
	ERR_STAGE=$(sed -n 's/^ACPM_AUDIO_ERR stage=\([^ ]*\).*/\1/p' "${LOG_FILE}" | tail -n 1)
	echo "ACPM_AUDIO_FAIL stage=${ERR_STAGE:-remote_exec} rc=${REMOTE_RC} log=${LOG_FILE}" >&2
	exit 1
fi

MARKER_COUNT=$(grep -c '^ACPM_AUDIO_RESULT=' <<< "${ACPM_OUT}" || true)
if [ "${MARKER_COUNT}" -eq 0 ]; then
	echo "ACPM_AUDIO_ERR stage=result_marker reason=missing_marker" >> "${LOG_FILE}"
	echo "ACPM_AUDIO_FAIL stage=result_marker reason=missing_marker log=${LOG_FILE}" >&2
	exit 1
fi
if [ "${MARKER_COUNT}" -gt 1 ]; then
	echo "ACPM_AUDIO_ERR stage=result_marker reason=duplicate_marker count=${MARKER_COUNT}" >> "${LOG_FILE}"
	echo "ACPM_AUDIO_FAIL stage=result_marker reason=duplicate_marker count=${MARKER_COUNT} log=${LOG_FILE}" >&2
	exit 1
fi

RESULT_LINE=$(grep '^ACPM_AUDIO_RESULT=' <<< "${ACPM_OUT}")
if ! [[ "${RESULT_LINE}" =~ ^ACPM_AUDIO_RESULT=(READY|NO_HW|FAIL)([[:space:]].*)?$ ]]; then
	echo "ACPM_AUDIO_ERR stage=result_marker reason=malformed_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
	echo "ACPM_AUDIO_FAIL stage=result_marker reason=malformed_marker log=${LOG_FILE}" >&2
	exit 1
fi
RESULT_KIND="${BASH_REMATCH[1]}"
RESULT_STAGE=$(sed -n 's/.*[[:space:]]stage=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)
RESULT_REASON=$(sed -n 's/.*[[:space:]]reason=\([^ ]*\).*/\1/p' <<< "${RESULT_LINE}" || true)

case "${RESULT_KIND}" in
READY)
	if [ -z "${RESULT_REASON}" ] || ! grep -q ' evidence=' <<< "${RESULT_LINE}" || ! grep -q ' fw=1' <<< "${RESULT_LINE}"; then
		echo "ACPM_AUDIO_ERR stage=result_marker reason=malformed_ready_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
		echo "ACPM_AUDIO_FAIL stage=result_marker reason=malformed_ready_marker log=${LOG_FILE}" >&2
		exit 1
	fi
	echo "ACPM_AUDIO_READY reason=${RESULT_REASON} scope=prereqs_only log=${LOG_FILE}"
	exit 0
	;;
NO_HW)
	if [ -z "${RESULT_REASON}" ]; then
		echo "ACPM_AUDIO_ERR stage=result_marker reason=malformed_no_hw_marker line=${RESULT_LINE}" >> "${LOG_FILE}"
		echo "ACPM_AUDIO_FAIL stage=result_marker reason=malformed_no_hw_marker log=${LOG_FILE}" >&2
		exit 1
	fi
	echo "ACPM_AUDIO_NO_HW reason=${RESULT_REASON} log=${LOG_FILE}"
	exit 0
	;;
FAIL)
	echo "ACPM_AUDIO_FAIL stage=${RESULT_STAGE:-classify} reason=${RESULT_REASON:-failed} log=${LOG_FILE}" >&2
	exit 1
	;;
esac
