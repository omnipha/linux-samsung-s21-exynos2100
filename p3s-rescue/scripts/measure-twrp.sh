#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Collect read-only host and TWRP recovery measurements via adb.
# Outputs observed facts as plain text without interpretation.
#
# Usage:
#   p3s-rescue/scripts/measure-twrp.sh [--serial SERIAL] [--out FILE]

set -uo pipefail

ADB_BIN="${P3S_ADB:-adb}"
ADB_SERIAL="${P3S_ADB_SERIAL:-R3CR30N3HGA}"
OUT_FILE=""
EXPECTED_IMAGE="${P3S_EXPECTED_IMAGE:-v14-gadget-retry}"
EXPECTED_BOOT_SHA256="${P3S_EXPECTED_BOOT_SHA256:-91f4135a2845607ed07b909fe23f0bdb3e95510bdb4c196c9c4c92d71d74561c}"
EXPECTED_UTS_VERSION="${P3S_EXPECTED_UTS_VERSION:-#1 SMP PREEMPT 1796538463}"

usage() {
	sed -n '2,9p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--serial) require_arg $# "$1"; ADB_SERIAL="$2"; shift 2 ;;
	--out)    require_arg $# "$1"; OUT_FILE="$2";   shift 2 ;;
	-h|--help) usage; exit 0 ;;
	*)        echo "unknown argument: $1" >&2; exit 2 ;;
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
	printf 'adb_bin: %s\n' "${ADB_BIN}"
	printf 'adb_serial: %s\n' "${ADB_SERIAL:-<any>}"

	section "adb devices"
	if ! command -v "${ADB_BIN}" >/dev/null 2>&1; then
		printf 'adb_rc: 127 (%s not found)\n' "${ADB_BIN}"
		return 1
	fi

	local devs_out="" devs_rc=0
	devs_out=$("${ADB_BIN}" devices -l 2>&1) || devs_rc=$?
	printf 'adb_devices_rc: %d\n' "${devs_rc}"
	printf '%s\n' "${devs_out}"

	local adb_opts=()
	if [ -n "${ADB_SERIAL}" ]; then
		adb_opts=(-s "${ADB_SERIAL}")
	fi

	section "adb get-state"
	local state_out="" state_rc=0
	state_out=$("${ADB_BIN}" "${adb_opts[@]}" get-state 2>&1) || state_rc=$?
	printf 'adb_state_rc: %d\n' "${state_rc}"
	printf 'adb_state: %s\n' "${state_out:-<empty>}"
	if [ "${state_rc}" -ne 0 ] || { [ "${state_out}" != "recovery" ] && [ "${state_out}" != "device" ]; }; then
		printf '\n### remote collection skipped (state=%s, rc=%d)\n' "${state_out:-<empty>}" "${state_rc}"
		return 1
	fi

	local remote_rc=0
	# Executed remotely on TWRP's POSIX sh; variables must expand on the target.
	# shellcheck disable=SC2016
	"${ADB_BIN}" "${adb_opts[@]}" shell '
printf "\n### target: identity\n"
uname -a 2>&1 || true
if command -v getprop >/dev/null 2>&1; then
    printf "ro.twrp.version=%s\n" "$(getprop ro.twrp.version 2>/dev/null || true)"
    printf "ro.product.device=%s\n" "$(getprop ro.product.device 2>/dev/null || true)"
fi

printf "\n### target: uptime\n"
if [ -r /proc/uptime ]; then
    printf "/proc/uptime: %s\n" "$(cat /proc/uptime 2>&1)"
else
    printf "/proc/uptime: <absent>\n"
fi
if command -v uptime >/dev/null 2>&1; then
    uptime 2>&1 || true
fi

printf "\n### target: /proc/cmdline\n"
if [ -r /proc/cmdline ]; then
    cat /proc/cmdline 2>&1
else
    printf "/proc/cmdline: <absent>\n"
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
        cat "$f" 2>&1 || true
        printf "\n"
    done
    if [ "${found_pstore}" -eq 0 ]; then
        printf "/sys/fs/pstore: <empty>\n"
    fi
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

printf "\n### target: boot partition sha256sum\n"
boot_dev=""
for cand in /dev/block/by-name/boot /dev/block/bootdevice/by-name/boot /dev/block/platform/*/by-name/boot; do
    if [ -e "${cand}" ]; then
        boot_dev="${cand}"
        break
    fi
done
if [ -n "${boot_dev}" ]; then
    ls -l "${boot_dev}" 2>&1
    resolved=$(readlink -f "${boot_dev}" 2>/dev/null || readlink "${boot_dev}" 2>/dev/null || printf "%s" "${boot_dev}")
    printf "resolved: %s\n" "${resolved}"
    bname=$(basename "${resolved}")
    if [ -r "/sys/class/block/${bname}/uevent" ]; then
        grep -E "^(DEVNAME|PARTNAME)=" "/sys/class/block/${bname}/uevent" || true
    fi
    sha256sum "${boot_dev}" 2>&1
else
    printf "boot_partition: <absent>\n"
fi

printf "\n### target: dmesg\n"
dmesg 2>&1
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
