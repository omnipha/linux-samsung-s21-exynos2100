#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-wlan-try: userspace BCM4389 firmware/NVRAM iteration tool (#52).
# Requires no kernel rebuild or reboot once CONFIG_BRCMFMAC=m and PCIe stages
# 1..7 are prepared. Preserves USB-SSH (ncm0/usb0) before and after every run.
#
# Usage:
#   p3s-wlan-try <fw> <nvram> [clm] [--debug 0xfffff] [--reset-pci] [--wait 5]
#   p3s-wlan-try --preset <c1-semco|c0-semco|c0-1wk|b0-1wk> [options]
#   p3s-wlan-try --all [--no-stop-on-pass] [--reset-pci] [--wait 5]

set -u

ALT_DIR="${P3S_WLAN_ALT_DIR:-/lib/firmware/brcm-p3s}"
FW_DIR="${P3S_WLAN_FW_DIR:-/lib/firmware/brcm}"
NET_DIR="${P3S_WLAN_NET_DIR:-/sys/class/net}"
PCI_DIR="${P3S_WLAN_PCI_DIR:-/sys/bus/pci/devices}"
PCI_RESCAN="${P3S_WLAN_PCI_RESCAN:-/sys/bus/pci/rescan}"
PROC_NET_TCP="${P3S_WLAN_PROC_NET_TCP:-/proc/net/tcp}"
PROC_NET_TCP6="${P3S_WLAN_PROC_NET_TCP6:-/proc/net/tcp6}"

PCIE_INIT_CMD="${P3S_WLAN_PCIE_INIT_CMD:-p3s-pcie-init}"
MODPROBE_CMD="${P3S_WLAN_MODPROBE_CMD:-modprobe}"
RMMOD_CMD="${P3S_WLAN_RMMOD_CMD:-rmmod}"
LSMOD_CMD="${P3S_WLAN_LSMOD_CMD:-lsmod}"
DMESG_CMD="${P3S_WLAN_DMESG_CMD:-dmesg}"
IW_CMD="${P3S_WLAN_IW_CMD:-iw}"
IP_CMD="${P3S_WLAN_IP_CMD:-ip}"
SLEEP_CMD="${P3S_WLAN_SLEEP_CMD:-sleep}"

DEBUG_MASK="${P3S_WLAN_TRY_DEBUG:-0xfffff}"
WAIT_SECS="${P3S_WLAN_TRY_WAIT:-5}"
SSID="${P3S_WLAN_SSID:-MINDSTORMS}"
RESET_PCI=0
DO_SCAN=1
ALL_MODE=0
STOP_ON_PASS=1
PRESET=""

usage() {
	cat >&2 <<'EOF'
Usage:
  p3s-wlan-try <fw> <nvram> [clm] [options]
  p3s-wlan-try --preset <c1-semco|c0-semco|c0-1wk|b0-1wk> [options]
  p3s-wlan-try --all [options]

Options:
  --debug MASK        brcmfmac debug bitmask (default: 0xfffff; 0x1fffff adds FWCON)
  --wait SECS         seconds to wait for wlan* interface (default: 5)
  --ssid SSID         target SSID to verify via iw scan (default: MINDSTORMS)
  --reset-pci         remove 0000:01:00.0 + trigger PCI rescan before modprobe
  --no-scan           skip iw scan check (only test firmware init + wlan*)
  --no-stop-on-pass   in --all mode, test remaining variants even after PASS
EOF
}

POSITIONAL=()
while [ $# -gt 0 ]; do
	case "$1" in
	--preset)
		[ $# -ge 2 ] || { usage; exit 2; }
		PRESET="$2"; shift 2 ;;
	--all)
		ALL_MODE=1; shift ;;
	--no-stop-on-pass)
		STOP_ON_PASS=0; shift ;;
	--debug)
		[ $# -ge 2 ] || { usage; exit 2; }
		DEBUG_MASK="$2"; shift 2 ;;
	--wait)
		[ $# -ge 2 ] || { usage; exit 2; }
		WAIT_SECS="$2"; shift 2 ;;
	--ssid)
		[ $# -ge 2 ] || { usage; exit 2; }
		SSID="$2"; shift 2 ;;
	--reset-pci)
		RESET_PCI=1; shift ;;
	--no-scan)
		DO_SCAN=0; shift ;;
	-h|--help)
		usage; exit 0 ;;
	--)
		shift; POSITIONAL+=("$@"); break ;;
	-*)
		echo "p3s-wlan-try: unknown argument: $1" >&2
		usage; exit 2 ;;
	*)
		POSITIONAL+=("$1"); shift ;;
	esac
done

case "${WAIT_SECS}" in
''|*[!0-9]*) echo "p3s-wlan-try: invalid --wait '${WAIT_SECS}'" >&2; exit 2 ;;
esac

check_usb_ssh() {
	local up=0 listen=0 st
	for nic in ncm0 usb0; do
		if [ -d "${NET_DIR}/${nic}" ]; then
			st=$(tr -d '\r\n' < "${NET_DIR}/${nic}/operstate" 2>/dev/null || true)
			if [ "${st}" = "up" ] || [ "${st}" = "unknown" ]; then
				up=1
				break
			fi
		fi
	done
	if { [ -r "${PROC_NET_TCP}" ] && awk '$4 == "0A" && $2 ~ /:0016$/ { ok=1 } END { exit(ok?0:1) }' "${PROC_NET_TCP}" 2>/dev/null; } || \
	   { [ -r "${PROC_NET_TCP6}" ] && awk '$4 == "0A" && $2 ~ /:0016$/ { ok=1 } END { exit(ok?0:1) }' "${PROC_NET_TCP6}" 2>/dev/null; }; then
		listen=1
	fi
	[ "${up}" -eq 1 ] && [ "${listen}" -eq 1 ]
}

resolve_blob() {
	local val="$1"
	if [ -f "${val}" ]; then
		printf '%s' "${val}"
		return 0
	fi
	if [ -f "${ALT_DIR}/${val}" ]; then
		printf '%s' "${ALT_DIR}/${val}"
		return 0
	fi
	return 1
}

unload_brcm() {
	local m
	if command -v "${MODPROBE_CMD}" >/dev/null 2>&1; then
		"${MODPROBE_CMD}" -r brcmfmac >/dev/null 2>&1 || true
	fi
	for m in brcmfmac_wcc brcmfmac_cyw brcmfmac_bca brcmfmac brcmutil; do
		if command -v "${RMMOD_CMD}" >/dev/null 2>&1; then
			"${RMMOD_CMD}" "${m}" >/dev/null 2>&1 || true
		fi
	done
	if command -v "${LSMOD_CMD}" >/dev/null 2>&1; then
		if "${LSMOD_CMD}" 2>/dev/null | awk '{print $1}' | grep -qx 'brcmfmac'; then
			return 1
		fi
	fi
	return 0
}

find_pci_dev() {
	local d v p
	for d in "${PCI_DIR}"/*; do
		[ -d "${d}" ] || continue
		v=$(tr -d '\r\n ' < "${d}/vendor" 2>/dev/null || true)
		p=$(tr -d '\r\n ' < "${d}/device" 2>/dev/null || true)
		if [ "${v}" = "0x14e4" ] && [ "${p}" = "0x4441" ]; then
			printf '%s' "${d}"
			return 0
		fi
	done
	return 1
}

find_wlan_iface() {
	local n
	for n in "${NET_DIR}"/wlan* "${NET_DIR}"/wl*; do
		[ -e "${n}" ] || continue
		printf '%s' "${n##*/}"
		return 0
	done
	return 1
}

do_pci_reset() {
	if command -v "${PCIE_INIT_CMD}" >/dev/null 2>&1 && "${PCIE_INIT_CMD}" --help 2>&1 | grep -q -- '--reset-ep'; then
		"${PCIE_INIT_CMD}" --reset-ep >/dev/null 2>&1 && return 0
	fi
	local ep
	ep=$(find_pci_dev || true)
	[ -n "${ep}" ] && [ -w "${ep}/remove" ] && printf '1\n' > "${ep}/remove" 2>/dev/null || return 1
	"${SLEEP_CMD}" 1 >/dev/null 2>&1 || true
	[ -w "${PCI_RESCAN}" ] && printf '1\n' > "${PCI_RESCAN}" 2>/dev/null || return 1
	find_pci_dev >/dev/null 2>&1
}

try_one() {
	local fw_arg="$1" nv_arg="$2" clm_arg="${3:-bcmdhd_clm.blob}"
	local fw_src nv_src clm_src
	local before_lines after_out delta err_line iface iw_devs scan_out ssid_seen usb_ok

	if ! check_usb_ssh; then
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=usb-ssh-down-before err=\"ncm0/usb0 or port 22 inactive\""
		return 2
	fi

	fw_src=$(resolve_blob "${fw_arg}") || {
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=fw-missing err=\"missing ${fw_arg} under ${ALT_DIR}\""
		return 3
	}
	nv_src=$(resolve_blob "${nv_arg}") || {
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=nvram-missing err=\"missing ${nv_arg} under ${ALT_DIR}\""
		return 3
	}
	clm_src=$(resolve_blob "${clm_arg}") || {
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=clm-missing err=\"missing ${clm_arg} under ${ALT_DIR}\""
		return 3
	}

	if command -v "${PCIE_INIT_CMD}" >/dev/null 2>&1; then
		if ! "${PCIE_INIT_CMD}" --target 7 >/dev/null 2>&1; then
			echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=pcie-init-failed err=\"${PCIE_INIT_CMD} --target 7 failed\""
			return 4
		fi
	fi

	if ! unload_brcm; then
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=rmmod-failed err=\"could not unload brcmfmac\""
		return 5
	fi

	mkdir -p "${FW_DIR}" || {
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=fwdir-error err=\"cannot mkdir ${FW_DIR}\""
		return 4
	}
	cp -f "${fw_src}" "${FW_DIR}/brcmfmac4389-pcie.bin" && \
	cp -f "${nv_src}" "${FW_DIR}/brcmfmac4389-pcie.txt" && \
	cp -f "${clm_src}" "${FW_DIR}/brcmfmac4389-pcie.clm_blob" && \
	chmod 0644 "${FW_DIR}/brcmfmac4389-pcie.bin" \
		   "${FW_DIR}/brcmfmac4389-pcie.txt" \
		   "${FW_DIR}/brcmfmac4389-pcie.clm_blob" || {
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=stage-copy-failed err=\"failed staging into ${FW_DIR}\""
		return 4
	}
	sync 2>/dev/null || true

	if [ "${RESET_PCI}" -eq 1 ]; then
		if ! do_pci_reset; then
			echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=pci-reset-failed err=\"remove+rescan failed\""
			return 4
		fi
		# udev may autoload brcmfmac without debug mask on rescan; reload cleanly.
		unload_brcm || true
	fi

	if ! find_pci_dev >/dev/null 2>&1; then
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=pci-device-missing err=\"14e4:4441 absent under ${PCI_DIR}\""
		return 4
	fi

	before_lines=$("${DMESG_CMD}" 2>/dev/null | wc -l | tr -d ' ')
	if ! "${MODPROBE_CMD}" brcmfmac "debug=${DEBUG_MASK}" >/dev/null 2>&1; then
		after_out=$("${DMESG_CMD}" 2>/dev/null || true)
		delta=$(printf '%s\n' "${after_out}" | tail -n +"$((before_lines + 1))")
		err_line=$(printf '%s\n' "${delta}" | grep -iE 'error|fail|crash|invalid|unknown|denied' | tail -n 1 | tr '\r\n"' " '")
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=modprobe-failed err=\"${err_line:-modprobe brcmfmac returned nonzero}\""
		return 1
	fi

	iface=""
	err_line=""
	local w=0
	while [ "${w}" -le "${WAIT_SECS}" ]; do
		iface=$(find_wlan_iface || true)
		if [ -n "${iface}" ]; then
			break
		fi
		after_out=$("${DMESG_CMD}" 2>/dev/null || true)
		delta=$(printf '%s\n' "${after_out}" | tail -n +"$((before_lines + 1))")
		err_line=$(printf '%s\n' "${delta}" | grep -iE 'FW failed to initialize|Invalid shared RAM|TCM verify before ARM|Dongle setup failed|brcmf_fw_crashed|brcm/.*error -2|brcmf.*failed with error' | tail -n 1 | tr '\r\n"' " '")
		if [ -n "${err_line}" ]; then
			break
		fi
		[ "${w}" -lt "${WAIT_SECS}" ] && "${SLEEP_CMD}" 1 >/dev/null 2>&1 || true
		w=$((w + 1))
	done

	if [ -z "${iface}" ]; then
		after_out=$("${DMESG_CMD}" 2>/dev/null || true)
		delta=$(printf '%s\n' "${after_out}" | tail -n +"$((before_lines + 1))")
		[ -n "${err_line}" ] || err_line=$(printf '%s\n' "${delta}" | grep -iE 'sysmem|OTP CIS|cfg88|WLBP|error|fail|crash|invalid|timeout' | tail -n 1 | tr '\r\n"' " '")
		if check_usb_ssh; then usb_ok="ok"; else usb_ok="down"; fi
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} reason=no-wlan-iface usb_ssh=${usb_ok} err=\"${err_line:-no wlan* created within ${WAIT_SECS}s}\""
		return 1
	fi

	iw_devs=$("${IW_CMD}" dev 2>/dev/null | grep -E 'Interface ' | awk '{print $2}' | tr '\n' ',' | sed 's/,$//')
	ssid_seen="skip"
	if [ "${DO_SCAN}" -eq 1 ] && command -v "${IW_CMD}" >/dev/null 2>&1; then
		"${IP_CMD}" link set "${iface}" up >/dev/null 2>&1 || true
		scan_out=$("${IW_CMD}" dev "${iface}" scan 2>&1 || true)
		if printf '%s\n' "${scan_out}" | grep -Fq "SSID: ${SSID}"; then
			ssid_seen="1"
		else
			ssid_seen="0"
		fi
	fi

	if ! check_usb_ssh; then
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} iface=${iface} reason=usb-ssh-dropped err=\"ncm0/usb0 or sshd lost\""
		return 2
	fi

	if [ "${DO_SCAN}" -eq 1 ] && [ "${ssid_seen}" != "1" ]; then
		echo "FAIL: fw=${fw_arg} nvram=${nv_arg} iface=${iface} iw=${iw_devs:-none} reason=ssid-not-found err=\"SSID '${SSID}' absent in scan\""
		return 1
	fi

	echo "PASS: fw=${fw_arg} nvram=${nv_arg} clm=${clm_arg} iface=${iface} iw=${iw_devs:-${iface}} ssid_seen=${ssid_seen} usb_ssh=ok"
	return 0
}

if [ -n "${PRESET}" ]; then
	case "${PRESET}" in
	c1-semco) POSITIONAL=("bcmdhd_sta.bin_c1" "nvram.txt_ES40_semco_c1" "bcmdhd_clm.blob") ;;
	c0-semco) POSITIONAL=("bcmdhd_sta.bin_c0" "nvram.txt_ES32_semco_c0" "bcmdhd_clm.blob") ;;
	c0-1wk)   POSITIONAL=("bcmdhd_sta.bin_c0" "nvram.txt_1wk_es43_c0" "bcmdhd_clm.blob") ;;
	b0-1wk)   POSITIONAL=("bcmdhd_sta.bin"    "nvram.txt"               "bcmdhd_clm.blob") ;;
	*) echo "p3s-wlan-try: unknown preset '${PRESET}'" >&2; exit 2 ;;
	esac
fi

if [ "${ALL_MODE}" -eq 1 ]; then
	FWS=(bcmdhd_sta.bin_c1 bcmdhd_sta.bin_c0 bcmdhd_sta.bin)
	NVS=(
		nvram.txt_ES40_semco_c1
		nvram.txt_4389_3332
		nvram.txt_ES32_semco_c0
		nvram.txt_ES30_semco_c0
		nvram.txt_1wk_es40_c0
		nvram.txt_1wk_es41_c0
		nvram.txt_1wk_es42_c0
		nvram.txt_1wk_es43_c0
		nvram.txt_4389_3321
		nvram.txt_4389_3323
		nvram.txt
	)
	PASS_CNT=0
	FAIL_CNT=0
	SKIP_CNT=0
	for fw in "${FWS[@]}"; do
		resolve_blob "${fw}" >/dev/null 2>&1 || { SKIP_CNT=$((SKIP_CNT + 1)); continue; }
		for nv in "${NVS[@]}"; do
			resolve_blob "${nv}" >/dev/null 2>&1 || { SKIP_CNT=$((SKIP_CNT + 1)); continue; }
			if try_one "${fw}" "${nv}" "bcmdhd_clm.blob"; then
				PASS_CNT=$((PASS_CNT + 1))
				if [ "${STOP_ON_PASS}" -eq 1 ]; then
					echo "SUMMARY: pass=${PASS_CNT} fail=${FAIL_CNT} skip=${SKIP_CNT} WINNER=${fw}+${nv}"
					exit 0
				fi
			else
				rc=$?
				FAIL_CNT=$((FAIL_CNT + 1))
				[ "${rc}" -eq 2 ] && exit 2
			fi
		done
	done
	echo "SUMMARY: pass=${PASS_CNT} fail=${FAIL_CNT} skip=${SKIP_CNT}"
	[ "${PASS_CNT}" -gt 0 ]
	exit $?
fi

if [ "${#POSITIONAL[@]}" -lt 2 ] || [ "${#POSITIONAL[@]}" -gt 3 ]; then
	usage
	exit 2
fi

try_one "${POSITIONAL[0]}" "${POSITIONAL[1]}" "${POSITIONAL[2]:-bcmdhd_clm.blob}"
