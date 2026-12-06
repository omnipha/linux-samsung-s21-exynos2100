# Exynos2100 Mali-G78 Panfrost post-USB-SSH stage activation library (sourced, POSIX sh).
#
# Advances /sys/bus/platform/devices/18500000.gpu/stage sequentially from its
# current stage (0..4) through P3S_GPU_TARGET (default 4), verifying each stage
# via sysfs readback and stopping visibly on the first error.
#
# Canonical sysfs path: /sys/bus/platform/devices/18500000.gpu/stage
# (DT parent soc@0 puts the physical directory under
# /sys/devices/platform/soc@0/18500000.gpu/stage).
#
# Kernel contract (drivers/gpu/drm/panfrost/panfrost_drv.c):
#   - stage 0: inert platform probe (default at boot; zero MMIO/IRQ/DRM)
#   - stage 1: resources ready (pm_domain, reset, clk_g3d, devfreq, vdd_g3d, ioremap)
#   - stage 2: GPU soft-reset, ID match (Mali-G78 0x9002), ACE-Lite coherency, GPU IRQ, power on
#   - stage 3: MMU, Job Manager, perfcnt, GEM init
#   - stage 4: pm_runtime (pm_runtime_forbid default) + drm_dev_register (/dev/dri/renderD128)
#
# Path parameters (defaults are the device paths; overridable for host tests):
#   P3S_GPU_DEV          sysfs device path (default /sys/bus/platform/devices/18500000.gpu)
#   P3S_GPU_TARGET       target stage 1..4 (default 4)
#   P3S_GPU_STATE_FILE   machine-readable outcome file (default /run/p3s-gpu.status)
#   P3S_DRM_DIR          DRM device dir (default /dev/dri)
#   P3S_GPU_LOG          append log lines here instead of /dev/kmsg + console
#   P3S_GPU_STAGE_WRITER optional writer helper for host tests; unset uses
#                        direct sysfs write `printf '%s\n' "$next" > "$stage_file"`

P3S_GPU_DEV="${P3S_GPU_DEV:-/sys/bus/platform/devices/18500000.gpu}"
P3S_GPU_TARGET="${P3S_GPU_TARGET:-4}"
P3S_GPU_STATE_FILE="${P3S_GPU_STATE_FILE:-/run/p3s-gpu.status}"
P3S_DRM_DIR="${P3S_DRM_DIR:-/dev/dri}"
P3S_GPU_LOG="${P3S_GPU_LOG:-}"
P3S_GPU_STAGE_WRITER="${P3S_GPU_STAGE_WRITER:-}"

p3s_gpu_log() {
	if [ -n "${P3S_GPU_LOG}" ]; then
		printf 'p3s-rescue: %s\n' "$*" >> "${P3S_GPU_LOG}"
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

p3s_gpu_write_state() {
	_st_status="$1"
	_st_stage="$2"
	_st_target="$3"
	_st_failed="$4"
	_st_reason="$5"
	[ -n "${P3S_GPU_STATE_FILE}" ] || return 0
	_st_dir="${P3S_GPU_STATE_FILE%/*}"
	if [ -n "${_st_dir}" ] && [ "${_st_dir}" != "${P3S_GPU_STATE_FILE}" ]; then
		mkdir -p "${_st_dir}" 2>/dev/null || return 0
	fi
	{
		printf 'status=%s\n' "${_st_status}"
		printf 'stage=%s\n' "${_st_stage}"
		printf 'target=%s\n' "${_st_target}"
		[ -n "${_st_failed}" ] && printf 'failed_stage=%s\n' "${_st_failed}"
		printf 'reason=%s\n' "${_st_reason}"
	} > "${P3S_GPU_STATE_FILE}" 2>/dev/null || true
}

p3s_gpu_read_status_attr() {
	_sf="$1"
	[ -r "${_sf}" ] || return 0
	tr '\r\n' '  ' < "${_sf}" 2>/dev/null | sed 's/[[:space:]]*$//'
}

p3s_gpu_write_stage_attr() {
	_next="$1"
	_stage_file="$2"
	if [ -n "${P3S_GPU_STAGE_WRITER}" ]; then
		"${P3S_GPU_STAGE_WRITER}" "${_next}" "${_stage_file}"
		return $?
	fi
	printf '%s\n' "${_next}" > "${_stage_file}"
}

p3s_gpu_list_drm() {
	_nodes=""
	[ -d "${P3S_DRM_DIR}" ] || return 0
	for _dn in "${P3S_DRM_DIR}"/card* "${P3S_DRM_DIR}"/renderD*; do
		[ -e "${_dn}" ] || continue
		_dname="${_dn##*/}"
		_nodes="${_nodes:+${_nodes} }${_dname}"
	done
	printf '%s' "${_nodes}"
}

p3s_gpu_status() {
	_dev="${P3S_GPU_DEV}"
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
	_st=$(p3s_gpu_read_status_attr "${_status_file}")
	_drms=$(p3s_gpu_list_drm)

	printf 'stage=%s\n' "${_cur:-empty}"
	[ -n "${_st}" ] && printf 'kernel_status=%s\n' "${_st}"
	printf 'drm=%s\n' "${_drms:-none}"
	printf 'renderD128=%s\n' "$([ -e "${P3S_DRM_DIR}/renderD128" ] && echo present || echo absent)"
	if [ -n "${P3S_GPU_STATE_FILE}" ] && [ -r "${P3S_GPU_STATE_FILE}" ]; then
		printf 'state_file=%s\n' "${P3S_GPU_STATE_FILE}"
		sed 's/^/  /' "${P3S_GPU_STATE_FILE}" 2>/dev/null || true
	fi
	return 0
}

p3s_gpu_activate() {
	_dev="${P3S_GPU_DEV}"
	_target="${P3S_GPU_TARGET}"
	_stage_file="${_dev}/stage"
	_status_file="${_dev}/status"

	case "${_target}" in
	[1-4]) ;;
	*)
		p3s_gpu_log "gpu: invalid target stage '${_target}' (expected 1..4); stopping"
		p3s_gpu_write_state "error" "unknown" "${_target}" "" "invalid-target"
		return 1
		;;
	esac

	if [ ! -d "${_dev}" ]; then
		p3s_gpu_log "gpu: device ${_dev} missing; skipping activation"
		p3s_gpu_write_state "missing" "absent" "${_target}" "" "device-missing"
		return 2
	fi

	if [ ! -e "${_stage_file}" ] || [ ! -r "${_stage_file}" ] || [ ! -w "${_stage_file}" ]; then
		p3s_gpu_log "gpu: ${_stage_file} unavailable or not read/write; stopping"
		p3s_gpu_write_state "unavailable" "unknown" "${_target}" "" "stage-unavailable"
		return 3
	fi

	_cur=$(tr -d ' \t\r\n' < "${_stage_file}" 2>/dev/null || true)
	case "${_cur}" in
	[0-4]) ;;
	*)
		p3s_gpu_log "gpu: invalid current stage '${_cur:-<empty>}' in ${_stage_file}; stopping"
		p3s_gpu_write_state "error" "invalid" "${_target}" "" "invalid-current-stage"
		return 4
		;;
	esac

	if [ "${_cur}" -eq "${_target}" ]; then
		_st=$(p3s_gpu_read_status_attr "${_status_file}")
		_drms=$(p3s_gpu_list_drm)
		p3s_gpu_log "gpu: already at stage ${_cur} (target=${_target}${_st:+, ${_st}}${_drms:+, drm=[${_drms}]}); nothing to do"
		p3s_gpu_write_state "ok" "${_cur}" "${_target}" "" "already-active"
		return 0
	fi

	if [ "${_cur}" -gt "${_target}" ]; then
		_st=$(p3s_gpu_read_status_attr "${_status_file}")
		p3s_gpu_log "gpu: stage ${_cur} already exceeds target ${_target}${_st:+ (${_st})}; leaving unchanged"
		p3s_gpu_write_state "ok" "${_cur}" "${_target}" "" "already-past-target"
		return 0
	fi

	_next=$((_cur + 1))
	_steps=0
	while [ "${_next}" -le "${_target}" ] && [ "${_steps}" -lt 4 ]; do
		_steps=$((_steps + 1))
		if ! p3s_gpu_write_stage_attr "${_next}" "${_stage_file}" 2>/dev/null; then
			_after=$(tr -d ' \t\r\n' < "${_stage_file}" 2>/dev/null || true)
			_st=$(p3s_gpu_read_status_attr "${_status_file}")
			p3s_gpu_log "gpu: stage ${_next}/${_target} FAILED on write (last_stage=${_after:-${_cur}}${_st:+, ${_st}}); stopping"
			p3s_gpu_write_state "failed" "${_after:-${_cur}}" "${_target}" "${_next}" "write-failed"
			return 5
		fi

		_after=$(tr -d ' \t\r\n' < "${_stage_file}" 2>/dev/null || true)
		if [ "${_after}" != "${_next}" ]; then
			_st=$(p3s_gpu_read_status_attr "${_status_file}")
			p3s_gpu_log "gpu: stage ${_next}/${_target} FAILED readback (expected=${_next}, got=${_after:-<empty>}${_st:+, ${_st}}); stopping"
			p3s_gpu_write_state "failed" "${_after:-${_cur}}" "${_target}" "${_next}" "readback-mismatch"
			return 6
		fi

		p3s_gpu_log "gpu: stage ${_next}/${_target} complete"
		_cur="${_after}"
		_next=$((_next + 1))
	done

	_st=$(p3s_gpu_read_status_attr "${_status_file}")
	_drms=$(p3s_gpu_list_drm)
	p3s_gpu_log "gpu: activation complete (stage=${_cur}/${_target}${_st:+, ${_st}}${_drms:+, drm=[${_drms}]})"
	p3s_gpu_write_state "ok" "${_cur}" "${_target}" "" "activated"
	return 0
}
