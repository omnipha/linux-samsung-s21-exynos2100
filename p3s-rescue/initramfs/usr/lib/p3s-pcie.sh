# Exynos2100 PCIe0 post-USB-SSH stage activation library (sourced, POSIX sh).
#
# Advances /sys/bus/platform/devices/113b0000.pcie/stage sequentially from
# (symlink to /sys/devices/platform/soc@0/113b0000.pcie/stage; note that
# /sys/devices/platform/113b0000.pcie does not exist because pcie@113b0000
# resides under soc@0 in exynos2100.dtsi)
# its current stage (0..7) through P3S_PCIE_TARGET (default 7), verifying
# each stage via sysfs readback and stopping visibly on the first error.
#
# Kernel contract (drivers/pci/controller/dwc/pci-exynos.c):
#   - stage 0: inert controller probe (default at boot)
#   - stage 1: vpcie (wlan_power / WL_REG_ON gpp12-2) enabled
#   - stage 2: active pinctrl, PERST asserted, HSI1/TOP PCIe clocks ungated
#   - stage 3: PHY init, DWC soft core reset, DBI liveness check
#   - stage 4: RC host init, Root Port ASPM L0s/L1 mask, link up (scan deferred)
#   - stage 5: PCIe bus scan
#   - stage 6: resource assignment & pci_bus_add_devices (endpoint bind gated)
#   - stage 7: endpoint driver bind
#
# Path parameters (defaults are the device paths; overridable for host tests):
#   P3S_PCIE_DEV          sysfs device path (default /sys/bus/platform/devices/113b0000.pcie)
#   P3S_PCIE_TARGET       target stage 1..7 (default 7)
#   P3S_PCIE_STATE_FILE   machine-readable outcome file (default /run/p3s-pcie.status)
#   P3S_SYS_CLASS_NET     net class dir (default /sys/class/net)
#   P3S_SYS_BUS_PCI       PCI devices dir (default /sys/bus/pci/devices)
#   P3S_PCIE_LOG          append log lines here instead of /dev/kmsg + console
#   P3S_PCIE_STAGE_WRITER optional writer helper for host tests; unset uses
#                         direct sysfs write `printf '%s\n' "$next" > "$stage_file"`

P3S_PCIE_DEV="${P3S_PCIE_DEV:-/sys/bus/platform/devices/113b0000.pcie}"
P3S_PCIE_TARGET="${P3S_PCIE_TARGET:-7}"
P3S_PCIE_STATE_FILE="${P3S_PCIE_STATE_FILE:-/run/p3s-pcie.status}"
P3S_SYS_CLASS_NET="${P3S_SYS_CLASS_NET:-/sys/class/net}"
P3S_SYS_BUS_PCI="${P3S_SYS_BUS_PCI:-/sys/bus/pci/devices}"
P3S_SYS_BUS_PCI_RESCAN="${P3S_SYS_BUS_PCI_RESCAN:-/sys/bus/pci/rescan}"
P3S_PCIE_LOG="${P3S_PCIE_LOG:-}"
P3S_PCIE_STAGE_WRITER="${P3S_PCIE_STAGE_WRITER:-}"
P3S_PCIE_SLEEP_CMD="${P3S_PCIE_SLEEP_CMD:-sleep}"
P3S_PCIE_MODPROBE_CMD="${P3S_PCIE_MODPROBE_CMD:-modprobe}"
P3S_PCIE_RMMOD_CMD="${P3S_PCIE_RMMOD_CMD:-rmmod}"
P3S_FW_BRCM_DIR="${P3S_FW_BRCM_DIR:-/lib/firmware/brcm}"
P3S_FW_ALT_DIR="${P3S_FW_ALT_DIR:-/lib/firmware/brcm-p3s}"

p3s_pcie_log() {
	if [ -n "${P3S_PCIE_LOG}" ]; then
		printf 'p3s-rescue: %s\n' "$*" >> "${P3S_PCIE_LOG}"
		return 0
	fi
	if [ -w "${KMSG:-/dev/kmsg}" ]; then
		printf 'p3s-rescue: %s\n' "$*" > "${KMSG:-/dev/kmsg}" 2>/dev/null || true
	fi
	if [ -w /dev/console ]; then
		printf 'p3s-rescue: %s\n' "$*" > /dev/console 2>/dev/null || true
	fi
	printf 'p3s-rescue: %s\n' "$*"
}

p3s_pcie_write_state() {
	_st_status="$1"
	_st_stage="$2"
	_st_target="$3"
	_st_failed="$4"
	_st_reason="$5"
	[ -n "${P3S_PCIE_STATE_FILE}" ] || return 0
	_st_dir="${P3S_PCIE_STATE_FILE%/*}"
	if [ -n "${_st_dir}" ] && [ "${_st_dir}" != "${P3S_PCIE_STATE_FILE}" ]; then
		mkdir -p "${_st_dir}" 2>/dev/null || return 0
	fi
	{
		printf 'status=%s\n' "${_st_status}"
		printf 'stage=%s\n' "${_st_stage}"
		printf 'target=%s\n' "${_st_target}"
		[ -n "${_st_failed}" ] && printf 'failed_stage=%s\n' "${_st_failed}"
		printf 'reason=%s\n' "${_st_reason}"
	} > "${P3S_PCIE_STATE_FILE}" 2>/dev/null || true
}

p3s_pcie_read_status_attr() {
	_sf="$1"
	[ -r "${_sf}" ] || return 0
	tr '\r\n' '  ' < "${_sf}" 2>/dev/null | sed 's/[[:space:]]*$//'
}

p3s_pcie_write_stage_attr() {
	_next="$1"
	_stage_file="$2"
	if [ -n "${P3S_PCIE_STAGE_WRITER}" ]; then
		"${P3S_PCIE_STAGE_WRITER}" "${_next}" "${_stage_file}"
		return $?
	fi
	printf '%s\n' "${_next}" > "${_stage_file}"
}

p3s_pcie_list_wlans() {
	_wlans=""
	[ -d "${P3S_SYS_CLASS_NET}" ] || return 0
	for _nd in "${P3S_SYS_CLASS_NET}"/wlan* "${P3S_SYS_CLASS_NET}"/wlp*; do
		[ -e "${_nd}" ] || continue
		_wname="${_nd##*/}"
		_wlans="${_wlans:+${_wlans} }${_wname}"
	done
	printf '%s' "${_wlans}"
}

p3s_pcie_list_pci_devs() {
	_devs=""
	[ -d "${P3S_SYS_BUS_PCI}" ] || return 0
	for _pd in "${P3S_SYS_BUS_PCI}"/*; do
		[ -e "${_pd}" ] || continue
		_bdf="${_pd##*/}"
		_vid=$(tr -d ' \t\r\n' < "${_pd}/vendor" 2>/dev/null || true)
		_did=$(tr -d ' \t\r\n' < "${_pd}/device" 2>/dev/null || true)
		_entry="${_bdf}"
		if [ -n "${_vid}" ] || [ -n "${_did}" ]; then
			_entry="${_bdf}(${_vid}:${_did})"
		fi
		_devs="${_devs:+${_devs} }${_entry}"
	done
	printf '%s' "${_devs}"
}

p3s_pcie_status() {
	_dev="${P3S_PCIE_DEV}"
	_stage_file="${_dev}/stage"
	_status_file="${_dev}/status"
	_real_dev=""
	if command -v readlink >/dev/null 2>&1; then
		_real_dev=$(readlink -f "${_dev}" 2>/dev/null || true)
	fi

	printf 'dev=%s\n' "${_dev}"
	[ -n "${_real_dev}" ] && printf 'real_dev=%s\n' "${_real_dev}"
	printf 'stage_path=%s\n' "${_stage_file}"

	if [ ! -d "${_dev}" ]; then
		printf 'present=0\n'
		return 2
	fi
	printf 'present=1\n'

	if [ ! -r "${_stage_file}" ]; then
		printf 'stage=unreadable\n'
		return 3
	fi
	_cur=$(tr -d ' \t\r\n' < "${_stage_file}" 2>/dev/null || true)
	_st=$(p3s_pcie_read_status_attr "${_status_file}")
	_pcis=$(p3s_pcie_list_pci_devs)
	_wlans=$(p3s_pcie_list_wlans)

	printf 'stage=%s\n' "${_cur:-empty}"
	[ -n "${_st}" ] && printf 'kernel_status=%s\n' "${_st}"
	printf 'pci=%s\n' "${_pcis:-none}"
	printf 'net=%s\n' "${_wlans:-none}"
	if [ -n "${P3S_PCIE_STATE_FILE}" ] && [ -r "${P3S_PCIE_STATE_FILE}" ]; then
		printf 'state_file=%s\n' "${P3S_PCIE_STATE_FILE}"
		sed 's/^/  /' "${P3S_PCIE_STATE_FILE}" 2>/dev/null || true
	fi
	return 0
}

p3s_pcie_activate() {
	_dev="${P3S_PCIE_DEV}"
	_target="${P3S_PCIE_TARGET}"
	_stage_file="${_dev}/stage"
	_status_file="${_dev}/status"

	case "${_target}" in
	[1-7]) ;;
	*)
		p3s_pcie_log "pcie: invalid target stage '${_target}' (expected 1..7); stopping"
		p3s_pcie_write_state "error" "unknown" "${_target}" "" "invalid-target"
		return 1
		;;
	esac

	if [ ! -d "${_dev}" ]; then
		p3s_pcie_log "pcie: device ${_dev} missing; skipping activation"
		p3s_pcie_write_state "missing" "absent" "${_target}" "" "device-missing"
		return 2
	fi

	if [ ! -e "${_stage_file}" ] || [ ! -r "${_stage_file}" ] || [ ! -w "${_stage_file}" ]; then
		p3s_pcie_log "pcie: ${_stage_file} unavailable or not read/write; stopping"
		p3s_pcie_write_state "unavailable" "unknown" "${_target}" "" "stage-unavailable"
		return 3
	fi

	_cur=$(tr -d ' \t\r\n' < "${_stage_file}" 2>/dev/null || true)
	case "${_cur}" in
	[0-7]) ;;
	*)
		p3s_pcie_log "pcie: invalid current stage '${_cur:-<empty>}' in ${_stage_file}; stopping"
		p3s_pcie_write_state "error" "invalid" "${_target}" "" "invalid-current-stage"
		return 4
		;;
	esac

	if [ "${_cur}" -eq "${_target}" ]; then
		_st=$(p3s_pcie_read_status_attr "${_status_file}")
		_wlans=$(p3s_pcie_list_wlans)
		_pcis=$(p3s_pcie_list_pci_devs)
		p3s_pcie_log "pcie: already at stage ${_cur} (target=${_target}${_st:+, ${_st}}${_pcis:+, pci=[${_pcis}]}${_wlans:+, net=[${_wlans}]}); nothing to do"
		p3s_pcie_write_state "ok" "${_cur}" "${_target}" "" "already-active"
		return 0
	fi

	if [ "${_cur}" -gt "${_target}" ]; then
		_st=$(p3s_pcie_read_status_attr "${_status_file}")
		p3s_pcie_log "pcie: stage ${_cur} already exceeds target ${_target}${_st:+ (${_st})}; leaving unchanged"
		p3s_pcie_write_state "ok" "${_cur}" "${_target}" "" "already-past-target"
		return 0
	fi

	_next=$((_cur + 1))
	_steps=0
	while [ "${_next}" -le "${_target}" ] && [ "${_steps}" -lt 7 ]; do
		_steps=$((_steps + 1))
		if ! p3s_pcie_write_stage_attr "${_next}" "${_stage_file}" 2>/dev/null; then
			_after=$(tr -d ' \t\r\n' < "${_stage_file}" 2>/dev/null || true)
			_st=$(p3s_pcie_read_status_attr "${_status_file}")
			p3s_pcie_log "pcie: stage ${_next}/${_target} FAILED on write (last_stage=${_after:-${_cur}}${_st:+, ${_st}}); stopping"
			p3s_pcie_write_state "failed" "${_after:-${_cur}}" "${_target}" "${_next}" "write-failed"
			return 5
		fi

		_after=$(tr -d ' \t\r\n' < "${_stage_file}" 2>/dev/null || true)
		if [ "${_after}" != "${_next}" ]; then
			_st=$(p3s_pcie_read_status_attr "${_status_file}")
			p3s_pcie_log "pcie: stage ${_next}/${_target} FAILED readback (expected=${_next}, got=${_after:-<empty>}${_st:+, ${_st}}); stopping"
			p3s_pcie_write_state "failed" "${_after:-${_cur}}" "${_target}" "${_next}" "readback-mismatch"
			return 6
		fi

		p3s_pcie_log "pcie: stage ${_next}/${_target} complete"
		_cur="${_after}"
		_next=$((_next + 1))
	done

	_st=$(p3s_pcie_read_status_attr "${_status_file}")
	_wlans=$(p3s_pcie_list_wlans)
	_pcis=$(p3s_pcie_list_pci_devs)
	p3s_pcie_log "pcie: activation complete (stage=${_cur}/${_target}${_st:+, ${_st}}${_pcis:+, pci=[${_pcis}]}${_wlans:+, net=[${_wlans}]})"
	p3s_pcie_write_state "ok" "${_cur}" "${_target}" "" "activated"
	return 0
}

p3s_pcie_select_fw() {
	_variant="${1:-}"
	_force="${2:-0}"
	_dst_dir="${P3S_FW_BRCM_DIR}"
	_alt_dir="${P3S_FW_ALT_DIR}"

	if [ "${_force}" != "1" ]; then
		for _pd in "${P3S_SYS_BUS_PCI}"/*; do
			[ -e "${_pd}/driver" ] || continue
			p3s_pcie_log "pcie: refusing --select-fw while driver bound at ${_pd##*/} (unbind/rmmod brcmfmac first)"
			return 6
		done
	fi

	case "${_variant}" in
	c0-semco)
		_bin="bcmdhd_sta.bin_c0"
		_nv="nvram.txt_ES32_semco_c0"
		;;
	c0-1wk)
		_bin="bcmdhd_sta.bin_c0"
		_nv="nvram.txt_1wk_es43_c0"
		;;
	c1-semco)
		_bin="bcmdhd_sta.bin_c1"
		_nv="nvram.txt_ES40_semco_c1"
		;;
	b0-1wk)
		_bin="bcmdhd_sta.bin"
		_nv="nvram.txt"
		;;
	*)
		p3s_pcie_log "pcie: unknown firmware variant '${_variant}' (expected c0-semco|c0-1wk|c1-semco|b0-1wk)"
		return 2
		;;
	esac

	for _req in "${_bin}" "bcmdhd_clm.blob" "${_nv}"; do
		if [ ! -s "${_alt_dir}/${_req}" ]; then
			p3s_pcie_log "pcie: missing stock variant file ${_alt_dir}/${_req}"
			return 3
		fi
	done

	mkdir -p "${_dst_dir}" || return 4
	cp -f "${_alt_dir}/${_bin}" "${_dst_dir}/brcmfmac4389-pcie.bin" || return 4
	cp -f "${_alt_dir}/bcmdhd_clm.blob" "${_dst_dir}/brcmfmac4389-pcie.clm_blob" || return 4
	cp -f "${_alt_dir}/${_nv}" "${_dst_dir}/brcmfmac4389-pcie.txt" || return 4
	chmod 0644 "${_dst_dir}/brcmfmac4389-pcie.bin" \
		   "${_dst_dir}/brcmfmac4389-pcie.clm_blob" \
		   "${_dst_dir}/brcmfmac4389-pcie.txt" || true
	p3s_pcie_log "pcie: staged BCM4389 variant ${_variant} (${_bin} + ${_nv}) -> ${_dst_dir}"
	return 0
}

p3s_pcie_unload_brcm() {
	if command -v "${P3S_PCIE_MODPROBE_CMD}" >/dev/null 2>&1; then
		"${P3S_PCIE_MODPROBE_CMD}" -r brcmfmac >/dev/null 2>&1 || true
	fi
	for _mod in brcmfmac_wcc brcmfmac_cyw brcmfmac_bca brcmfmac brcmutil; do
		if command -v "${P3S_PCIE_RMMOD_CMD}" >/dev/null 2>&1; then
			"${P3S_PCIE_RMMOD_CMD}" "${_mod}" >/dev/null 2>&1 || true
		fi
	done
}

p3s_pcie_reset_ep() {
	_ep=""
	for _pd in "${P3S_SYS_BUS_PCI}"/*; do
		[ -d "${_pd}" ] || continue
		_vid=$(tr -d ' \t\r\n' < "${_pd}/vendor" 2>/dev/null || true)
		_did=$(tr -d ' \t\r\n' < "${_pd}/device" 2>/dev/null || true)
		if [ "${_vid}" = "0x14e4" ] && [ "${_did}" = "0x4441" ]; then
			_ep="${_pd}"
			break
		fi
	done

	p3s_pcie_unload_brcm

	if [ -w "${P3S_PCIE_DEV}/reset_ep" ]; then
		if ! printf '1\n' > "${P3S_PCIE_DEV}/reset_ep" 2>/dev/null; then
			p3s_pcie_log "pcie: failed writing 1 to ${P3S_PCIE_DEV}/reset_ep"
			return 5
		fi
		_w=0
		while [ "${_w}" -lt 5 ]; do
			_pcis=$(p3s_pcie_list_pci_devs)
			case "${_pcis}" in
			*0x14e4:0x4441*)
				p3s_pcie_log "pcie: endpoint PERST/vpcie reset complete pci=[${_pcis}]"
				return 0
				;;
			esac
			"${P3S_PCIE_SLEEP_CMD}" 1 >/dev/null 2>&1 || true
			_w=$((_w + 1))
		done
		p3s_pcie_log "pcie: endpoint reset_ep finished but 14e4:4441 absent"
		return 2
	fi

	if [ -z "${_ep}" ]; then
		if [ -w "${P3S_SYS_BUS_PCI_RESCAN}" ]; then
			p3s_pcie_log "pcie: no 14e4:4441 device present; triggering PCI rescan"
			printf '1\n' > "${P3S_SYS_BUS_PCI_RESCAN}" 2>/dev/null || return 5
			"${P3S_PCIE_SLEEP_CMD}" 1 >/dev/null 2>&1 || true
			_pcis=$(p3s_pcie_list_pci_devs)
			[ -n "${_pcis}" ] && { p3s_pcie_log "pcie: rescan found pci=[${_pcis}]"; return 0; }
		fi
		p3s_pcie_log "pcie: --reset-ep failed (14e4:4441 missing under ${P3S_SYS_BUS_PCI})"
		return 2
	fi

	if [ -w "${_ep}/reset" ]; then
		printf '1\n' > "${_ep}/reset" 2>/dev/null || true
	fi
	if [ ! -w "${_ep}/remove" ]; then
		p3s_pcie_log "pcie: ${_ep}/remove is not writable"
		return 3
	fi
	if ! printf '1\n' > "${_ep}/remove" 2>/dev/null; then
		p3s_pcie_log "pcie: failed writing 1 to ${_ep}/remove"
		return 5
	fi
	"${P3S_PCIE_SLEEP_CMD}" 1 >/dev/null 2>&1 || true

	if [ ! -w "${P3S_SYS_BUS_PCI_RESCAN}" ]; then
		p3s_pcie_log "pcie: ${P3S_SYS_BUS_PCI_RESCAN} is not writable"
		return 3
	fi
	if ! printf '1\n' > "${P3S_SYS_BUS_PCI_RESCAN}" 2>/dev/null; then
		p3s_pcie_log "pcie: failed writing 1 to ${P3S_SYS_BUS_PCI_RESCAN}"
		return 5
	fi
	_w=0
	while [ "${_w}" -lt 5 ]; do
		_pcis=$(p3s_pcie_list_pci_devs)
		case "${_pcis}" in
		*0x14e4:0x4441*)
			p3s_pcie_log "pcie: endpoint remove+rescan complete pci=[${_pcis}]"
			return 0
			;;
		esac
		"${P3S_PCIE_SLEEP_CMD}" 1 >/dev/null 2>&1 || true
		_w=$((_w + 1))
	done
	p3s_pcie_log "pcie: endpoint remove+rescan finished but 14e4:4441 absent"
	return 2
}
