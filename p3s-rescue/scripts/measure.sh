#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Collect read-only host and target measurements for a booted p3s-rescue device.
# Outputs observed facts as plain text without interpretation.
#
# Usage:
#   p3s-rescue/scripts/measure.sh [--ip ADDR] [--user USER] [--port PORT]
#                                 [--identity KEY] [--out FILE]

set -uo pipefail

TARGET_IP="${P3S_TARGET_IP:-172.16.42.2}"
SSH_USER="${P3S_SSH_USER:-root}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
PING_COUNT="${P3S_PING_COUNT:-3}"
PING_TIMEOUT="${P3S_PING_TIMEOUT:-2}"
SSH_TIMEOUT="${P3S_SSH_TIMEOUT:-5}"
TTY_DIR="${P3S_TTY_DIR:-/dev}"
SYS_DIR="${P3S_SYS_DIR:-/sys}"
OUT_FILE=""
EXPECTED_IMAGE="${P3S_EXPECTED_IMAGE:-v14-gadget-retry}"
EXPECTED_BOOT_SHA256="${P3S_EXPECTED_BOOT_SHA256:-91f4135a2845607ed07b909fe23f0bdb3e95510bdb4c196c9c4c92d71d74561c}"
EXPECTED_UTS_VERSION="${P3S_EXPECTED_UTS_VERSION:-#1 SMP PREEMPT 1796538463}"

usage() {
	sed -n '2,10p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--ip)       require_arg $# "$1"; TARGET_IP="$2"; shift 2 ;;
	--user)     require_arg $# "$1"; SSH_USER="$2";  shift 2 ;;
	--port)     require_arg $# "$1"; SSH_PORT="$2";  shift 2 ;;
	--identity) require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--out)      require_arg $# "$1"; OUT_FILE="$2";  shift 2 ;;
	-h|--help)  usage; exit 0 ;;
	*)          echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

section() {
	printf '\n### %s\n' "$1"
}

run_measure() {
	local overall_rc=0

	printf 'timestamp_utc: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	printf 'expected_image: %s\n' "${EXPECTED_IMAGE}"
	printf 'expected_boot_sha256: %s\n' "${EXPECTED_BOOT_SHA256}"
	printf 'expected_uts_version: %s\n' "${EXPECTED_UTS_VERSION}"
	printf 'target_ip: %s\n' "${TARGET_IP}"
	printf 'ssh_user: %s\n' "${SSH_USER}"
	printf 'ssh_port: %s\n' "${SSH_PORT}"

	section "lsusb (18d1:4ee2)"
	local lsusb_out="" lsusb_rc=0
	if command -v lsusb >/dev/null 2>&1; then
		lsusb_out=$(lsusb -d 18d1:4ee2 2>&1) || lsusb_rc=$?
		printf 'lsusb_rc: %d\n' "${lsusb_rc}"
		if [ -n "${lsusb_out}" ]; then
			printf '%s\n' "${lsusb_out}"
		else
			printf '<none>\n'
		fi
	else
		printf 'lsusb_rc: 127 (lsusb not found)\n'
	fi

	local usb_dev vid pid mfg prod ser found_sysfs=0
	for usb_dev in "${SYS_DIR}"/bus/usb/devices/*; do
		[ -r "${usb_dev}/idVendor" ] && [ -r "${usb_dev}/idProduct" ] || continue
		vid=$(cat "${usb_dev}/idVendor" 2>/dev/null || true)
		pid=$(cat "${usb_dev}/idProduct" 2>/dev/null || true)
		if [ "${vid}" = "18d1" ] && [ "${pid}" = "4ee2" ]; then
			mfg=$(cat "${usb_dev}/manufacturer" 2>/dev/null || true)
			prod=$(cat "${usb_dev}/product" 2>/dev/null || true)
			ser=$(cat "${usb_dev}/serial" 2>/dev/null || true)
			printf 'usb_sysfs: path=%s vid=%s pid=%s manufacturer=%s product=%s serial=%s\n' \
				"${usb_dev##*/}" "${vid}" "${pid}" "${mfg:-<none>}" "${prod:-<none>}" "${ser:-<none>}"
			found_sysfs=1
		fi
	done
	if [ "${found_sysfs}" -eq 0 ]; then
		printf 'usb_sysfs: <none>\n'
	fi

	section "ttyACM"
	local tty_matches=()
	shopt -s nullglob
	tty_matches=("${TTY_DIR}"/ttyACM*)
	shopt -u nullglob
	if [ "${#tty_matches[@]}" -eq 0 ]; then
		printf 'ttyACM: <none>\n'
	else
		local tty_dev tty_name tty_drv
		for tty_dev in "${tty_matches[@]}"; do
			ls -l "${tty_dev}" 2>&1
			tty_name="${tty_dev##*/}"
			if [ -e "${SYS_DIR}/class/tty/${tty_name}/device/driver" ]; then
				tty_drv=$(readlink -f "${SYS_DIR}/class/tty/${tty_name}/device/driver" 2>/dev/null || true)
				printf 'tty_driver: %s -> %s\n' "${tty_name}" "${tty_drv##*/}"
			fi
		done
	fi

	section "NCM host interfaces"
	local net_if drv_path drv_name found_net=0
	for net_if in "${SYS_DIR}"/class/net/*; do
		[ -e "${net_if}" ] || continue
		local ifname="${net_if##*/}"
		drv_name=""
		if [ -e "${net_if}/device/driver" ]; then
			drv_path=$(readlink -f "${net_if}/device/driver" 2>/dev/null || true)
			drv_name="${drv_path##*/}"
		fi
		if [ "${drv_name}" = "cdc_ncm" ] || [ "${drv_name}" = "rndis_host" ]; then
			found_net=1
			printf 'net_if: %s driver=%s\n' "${ifname}" "${drv_name}"
			ip -4 -o addr show dev "${ifname}" 2>&1 || true
		fi
	done
	if [ "${found_net}" -eq 0 ]; then
		printf 'net_if: <none with cdc_ncm/rndis_host>\n'
	fi

	section "ping ${TARGET_IP}"
	local ping_out="" ping_rc=0
	ping_out=$(ping -c "${PING_COUNT}" -W "${PING_TIMEOUT}" "${TARGET_IP}" 2>&1) || ping_rc=$?
	printf 'ping_rc: %d\n' "${ping_rc}"
	printf '%s\n' "${ping_out}"
	[ "${ping_rc}" -eq 0 ] || overall_rc=1

	section "ssh key-only (${SSH_USER}@${TARGET_IP}:${SSH_PORT})"
	local ssh_opts=(
		-n
		-o BatchMode=yes
		-o PreferredAuthentications=publickey
		-o PasswordAuthentication=no
		-o KbdInteractiveAuthentication=no
		-o PubkeyAuthentication=yes
		-o StrictHostKeyChecking=no
		-o UserKnownHostsFile=/dev/null
		-o LogLevel=ERROR
		-o "ConnectTimeout=${SSH_TIMEOUT}"
		-p "${SSH_PORT}"
	)
	if [ -n "${SSH_IDENTITY}" ]; then
		ssh_opts+=(-i "${SSH_IDENTITY}" -o IdentitiesOnly=yes)
	fi

	local ssh_id_out="" ssh_rc=0
	ssh_id_out=$(ssh "${ssh_opts[@]}" "${SSH_USER}@${TARGET_IP}" id 2>&1) || ssh_rc=$?
	printf 'ssh_rc: %d\n' "${ssh_rc}"
	printf '%s\n' "${ssh_id_out}"
	if [ "${ssh_rc}" -ne 0 ]; then
		overall_rc=1
		printf '\n### remote collection skipped (ssh_rc=%d)\n' "${ssh_rc}"
		return "${overall_rc}"
	fi

	local remote_rc=0
	ssh "${ssh_opts[@]}" "${SSH_USER}@${TARGET_IP}" '
if [ "$(id -u)" -ne 0 ]; then
    SUDO="sudo -n"
else
    SUDO=""
fi
printf "\n### target: uname -a\n"
uname -a
printf "\n### target: uptime\n"
date -u +"target_utc: %Y-%m-%dT%H:%M:%SZ" 2>&1 || true
if [ -r /proc/uptime ]; then
    printf "/proc/uptime: %s\n" "$(cat /proc/uptime 2>&1)"
else
    printf "/proc/uptime: <absent>\n"
fi
printf "\n### target: /proc/cmdline\n"
cat /proc/cmdline
printf "\n### target: /proc/partitions\n"
cat /proc/partitions
printf "\n### target: /sys/class/udc\n"
found_udc=0
for u in /sys/class/udc/*; do
    [ -e "${u}" ] || continue
    found_udc=1
    printf "udc=%s state=%s function=%s\n" \
        "${u##*/}" \
        "$(cat "${u}/state" 2>/dev/null || echo "<unreadable>")" \
        "$(tr -d "\n" < "${u}/function" 2>/dev/null || echo "<empty>")"
done
[ "${found_udc}" -eq 1 ] || printf "/sys/class/udc: <none>\n"
printf "\n### target: CMU_TOP USB/PERIC0 debugfs clocks (if mounted)\n"
if [ -d /sys/kernel/debug/clk ]; then
    for c in gout_cmu_hsi0_usb31drd gout_cmu_hsi0_dpgtc gout_cmu_peric0_ip0 gout_cmu_peric0_ip1; do
        if [ -d "/sys/kernel/debug/clk/${c}" ]; then
            printf "%s enable_count=%s rate=%s\n" \
                "${c}" \
                "$(cat "/sys/kernel/debug/clk/${c}/clk_enable_count" 2>/dev/null || echo "?")" \
                "$(cat "/sys/kernel/debug/clk/${c}/clk_rate" 2>/dev/null || echo "?")"
        else
            printf "%s: <absent>\n" "${c}"
        fi
    done
else
    printf "/sys/kernel/debug/clk: <not mounted>\n"
fi
printf "\n### target: /sys/fs/pstore\n"
grep -E " pstore " /proc/mounts 2>/dev/null || printf "pstore_mount: <not in /proc/mounts>\n"
if [ -d /sys/fs/pstore ]; then
    ls -la /sys/fs/pstore 2>&1
    found_pstore=0
    for f in /sys/fs/pstore/*; do
        [ -e "$f" ] || continue
        found_pstore=1
        printf "\n--- %s (%s bytes) ---\n" "$f" "$(wc -c < "$f" 2>/dev/null || echo ?)"
        ${SUDO} cat "$f" 2>&1 || true
        printf "\n"
    done
    [ "${found_pstore}" -eq 1 ] || printf "/sys/fs/pstore: <empty>\n"
else
    printf "/sys/fs/pstore: <absent>\n"
fi
printf "\n### target: /proc/last_kmsg\n"
if [ -r /proc/last_kmsg ]; then
    ls -l /proc/last_kmsg 2>&1
    bytes=$(wc -c < /proc/last_kmsg 2>/dev/null || echo 0)
    printf "bytes: %s\n" "${bytes}"
    if [ "${bytes}" != "0" ]; then
        cat /proc/last_kmsg 2>&1 || true
        printf "\n"
    else
        printf "/proc/last_kmsg: <empty>\n"
    fi
else
    printf "/proc/last_kmsg: <absent or unreadable>\n"
fi
printf "\n### target: boot partition hash\n"
if [ -e /dev/block/by-name/boot ]; then
    ls -l /dev/block/by-name/boot
    resolved=$(readlink -f /dev/block/by-name/boot 2>/dev/null || readlink /dev/block/by-name/boot)
    printf "resolved: %s\n" "${resolved}"
    bname=$(basename "${resolved}")
    if [ -r "/sys/class/block/${bname}/uevent" ]; then
        grep -E "^(DEVNAME|PARTNAME)=" "/sys/class/block/${bname}/uevent" || true
    fi
    ${SUDO} sha256sum /dev/block/by-name/boot
else
    printf "/dev/block/by-name/boot: <absent>\n"
fi
printf "\n### target: dmesg\n"
${SUDO} dmesg
' || remote_rc=$?
	printf '\nremote_collect_rc: %d\n' "${remote_rc}"
	[ "${remote_rc}" -eq 0 ] || overall_rc=1

	return "${overall_rc}"
}

if [ -n "${OUT_FILE}" ]; then
	mkdir -p "$(dirname -- "${OUT_FILE}")"
	run_measure | tee "${OUT_FILE}"
	exit "${PIPESTATUS[0]}"
fi

run_measure
