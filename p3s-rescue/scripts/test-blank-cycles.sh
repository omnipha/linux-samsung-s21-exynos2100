#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# test-blank-cycles.sh — Host-only tests for p3s-blank-cycles.sh (#129).
# Exercises CLI validation, --dry-run, pure classifier truth table,
# fail-closed fake-SSH marker/exit-code enforcement (including durable partial
# logs on SSH disconnect), and full end-to-end execution of the remote payload
# in a sandbox (wlr-randr, synthetic power-key, slow-wake threshold, DCS 0x28/0x29
# dmesg warning, coredump, pstore, and boot_id drift).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="${SCRIPT_DIR}/p3s-blank-cycles.sh"

if [ ! -x "${SCRIPT}" ]; then
	echo "FAIL: ${SCRIPT} missing or not executable" >&2
	exit 1
fi
bash -n "${SCRIPT}"
if command -v shellcheck >/dev/null 2>&1; then
	shellcheck -S warning "${SCRIPT}"
fi

TMPDIR_HOST=$(mktemp -d /tmp/p3s-blank-cycles-test.XXXXXX)
trap 'rm -rf "${TMPDIR_HOST}"' EXIT
LOG_DIR="${TMPDIR_HOST}/logs"
mkdir -p "${LOG_DIR}"

PASS_COUNT=0
ok() {
	PASS_COUNT=$((PASS_COUNT + 1))
	echo "PASS: $1"
}
fail() {
	echo "FAIL: $1" >&2
	exit 1
}

# 1. CLI validation (exit 2)
for bad_args in \
	"--unknown" \
	"--cycles 0" "--cycles 201" "--cycles abc" \
	"--blank-secs 0" "--blank-secs 901" "--blank-secs abc" \
	"--first-blank-secs 3601" "--first-blank-secs abc" \
	"--wake=invalid" \
	"--wake-threshold-ms 99" "--wake-threshold-ms 60001" \
	"--wake-poll-ms 499" "--port abc" "--host"; do
	set +e
	# shellcheck disable=SC2086
	"${SCRIPT}" ${bad_args} >/dev/null 2>&1
	rc=$?
	set -e
	[ "${rc}" -eq 2 ] || fail "expected exit 2 for '${bad_args}', got ${rc}"
done
ok "CLI argument validation fails closed with exit 2"

# 2. Default --dry-run requires no SSH and covers wlr-randr + power-key + first-blank-secs
FAKE_SSH_NOOP="${TMPDIR_HOST}/fake-ssh-noop"
cat > "${FAKE_SSH_NOOP}" <<'EOF'
#!/bin/bash
echo "ERROR: ssh must not run in --dry-run" >&2
exit 99
EOF
chmod +x "${FAKE_SSH_NOOP}"

DRY_OUT=$(P3S_SSH_CMD="${FAKE_SSH_NOOP}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" "${SCRIPT}")
grep -q '^DRY_RUN_OK target=rescue@192\.168\.178\.155 cycles=20 blank_secs=3 first_blank_secs=0 wake_mode=wlr-randr wake_threshold_ms=3000$' <<< "${DRY_OUT}" || fail "unexpected dry-run default: ${DRY_OUT}"

DRY_PK=$(P3S_SSH_CMD="${FAKE_SSH_NOOP}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" "${SCRIPT}" --first-blank-secs 610 --cycles 20 --blank-secs 2 --wake-power-key --wake-threshold-ms 2500)
grep -q '^DRY_RUN_OK target=rescue@192\.168\.178\.155 cycles=20 blank_secs=2 first_blank_secs=610 wake_mode=power-key wake_threshold_ms=2500$' <<< "${DRY_PK}" || fail "unexpected dry-run power-key: ${DRY_PK}"
ok "default --dry-run succeeds without SSH and prints planned modes"

# 3. Direct classifier unit tests (shared p3s_blank_cycles_classify_facts)
# shellcheck disable=SC1090
P3S_BLANK_CYCLES_SOURCE_ONLY=1 source "${SCRIPT}"

c_out=$(p3s_blank_cycles_classify_facts 1 0 0 0 1 0 0 0 0 21 21 wlr-randr 120 210 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=PASS reason=all_cycles_awake_and_clean cycles=21 wake_mode=wlr-randr max_dpms_ms=120 max_br_ms=210 threshold_ms=3000 physical_touch=UNTESTED physical_pwrkey=UNTESTED$' <<< "${c_out}" || fail "classifier pass fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 1 0 0 0 1 0 0 0 1 20 20 power-key 3500 3600 3000 UNTESTED UNTESTED_SYNTHETIC_UINPUT)
grep -q '^BLANK_CYCLES_RESULT=SLOW_WAKE stage=wake reason=wake_exceeded_threshold slow_wake_count=1 max_dpms_ms=3500 max_br_ms=3600 threshold_ms=3000 wake_mode=power-key$' <<< "${c_out}" || fail "classifier slow_wake fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 1 0 0 2 1 0 0 0 0 20 20 wlr-randr 100 150 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=DCS_ERROR stage=dmesg reason=exynos_dsim_dcs_error dcs_err_count=2 cycles=20$' <<< "${c_out}" || fail "classifier dcs_err fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 1 0 0 0 1 0 0 1 0 20 20 wlr-randr 100 150 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=SYNC_FAIL stage=blank_sync reason=dbv0_or_dpms_off_not_reached sync_fail_count=1 cycles=20$' <<< "${c_out}" || fail "classifier sync_fail fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 0 0 0 0 1 0 0 0 0 20 20 wlr-randr 100 150 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=FAIL stage=boot_id reason=boot_id_changed$' <<< "${c_out}" || fail "classifier boot_id fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 1 1 0 0 1 0 0 0 0 20 20 wlr-randr 100 150 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=1$' <<< "${c_out}" || fail "classifier pstore fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 1 0 1 0 1 0 0 0 0 20 20 wlr-randr 100 150 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=FAIL stage=coredump reason=new_keel_or_deck_coredump coredump_delta=1$' <<< "${c_out}" || fail "classifier coredump fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 1 0 0 0 1 0 1 0 0 20 20 wlr-randr 100 150 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=FAIL stage=session reason=keel_or_deck_not_running session_fail_count=1$' <<< "${c_out}" || fail "classifier session fail: ${c_out}"

c_out=$(p3s_blank_cycles_classify_facts 1 0 0 0 1 0 0 0 0 5 20 wlr-randr 100 150 3000 UNTESTED UNTESTED)
grep -q '^BLANK_CYCLES_RESULT=FAIL stage=cycles reason=incomplete_cycles completed=5 expected=20$' <<< "${c_out}" || fail "classifier incomplete fail: ${c_out}"

ok "shared classifier separates PASS (with UNTESTED physical IRQ), SLOW_WAKE, DCS_ERROR, SYNC_FAIL, boot_id, pstore, coredump, session, and incomplete cycles"

# 4. Fake-SSH harness tests for marker enforcement, distinct exit codes, and durable streaming on disconnect
FAKE_SSH="${TMPDIR_HOST}/fake-ssh"
cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
cat >/dev/null
mode="${FAKE_SSH_MODE:-pass}"
case "${mode}" in
pass)
	echo "CYCLE_RECORD: cycle=1 kind=short blank_s=1 wake_ok=1 slow_wake=0 physical_touch=UNTESTED physical_pwrkey=UNTESTED"
	echo "BLANK_CYCLES_RESULT=PASS reason=all_cycles_awake_and_clean cycles=1 wake_mode=wlr-randr max_dpms_ms=80 max_br_ms=190 threshold_ms=3000 physical_touch=UNTESTED physical_pwrkey=UNTESTED"
	;;
slow_wake)
	echo "BLANK_CYCLES_RESULT=SLOW_WAKE stage=wake reason=wake_exceeded_threshold slow_wake_count=1 max_dpms_ms=3400 max_br_ms=3550 threshold_ms=3000 wake_mode=power-key"
	;;
dcs_error)
	echo "DMESG_DCS_NEW_ERROR: exynos-dsim-backlight: timed out waiting for DSIM0 blanking window (DCS 0x28)"
	echo "BLANK_CYCLES_RESULT=DCS_ERROR stage=dmesg reason=exynos_dsim_dcs_error dcs_err_count=1 cycles=20"
	;;
sync_fail)
	echo "BLANK_CYCLES_RESULT=SYNC_FAIL stage=blank_sync reason=dbv0_or_dpms_off_not_reached sync_fail_count=1 cycles=20"
	;;
boot_drift)
	echo "BLANK_CYCLES_RESULT=FAIL stage=boot_id reason=boot_id_changed"
	;;
pstore_growth)
	echo "BLANK_CYCLES_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=1"
	;;
coredump_growth)
	echo "BLANK_CYCLES_RESULT=FAIL stage=coredump reason=new_keel_or_deck_coredump coredump_delta=1"
	;;
missing_marker)
	echo "CYCLE_RECORD: cycle=1 kind=short blank_s=1"
	;;
dup_marker)
	echo "BLANK_CYCLES_RESULT=PASS reason=all_cycles_awake_and_clean cycles=1 wake_mode=wlr-randr max_dpms_ms=50 max_br_ms=50 threshold_ms=3000 physical_touch=UNTESTED physical_pwrkey=UNTESTED"
	echo "BLANK_CYCLES_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=1"
	;;
bad_marker)
	echo "BLANK_CYCLES_RESULT=BOGUS reason=nope"
	;;
remote_fail)
	echo "BLANK_CYCLES_ERR stage=preflight rc=1: no connected DRM connector"
	exit 1
	;;
ssh_drop_after_partial)
	echo "META_BEFORE: kernel=7.3.0-p3s-rescue"
	echo "CYCLE_RECORD: cycle=0 kind=long_blank blank_s=610 wake_ok=1"
	echo "packet_write_wait: Connection to 192.168.178.155 port 22: Broken pipe" >&2
	exit 255
	;;
esac
EOF
chmod +x "${FAKE_SSH}"

run_fake() {
	local mode="$1" expected_rc="$2" log_name="$3"
	local out_file="${TMPDIR_HOST}/${log_name}.out"
	set +e
	FAKE_SSH_MODE="${mode}" P3S_SSH_CMD="${FAKE_SSH}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" \
		"${SCRIPT}" --run --cycles 1 --blank-secs 1 --log "${LOG_DIR}/${log_name}.log" 192.0.2.1 >"${out_file}" 2>&1
	local rc=$?
	set -e
	[ "${rc}" -eq "${expected_rc}" ] || fail "mode=${mode}: expected rc=${expected_rc}, got ${rc}; out=$(cat "${out_file}")"
	echo "${out_file}"
}

out=$(run_fake pass 0 f_pass)
grep -q '^BLANK_CYCLES_OK reason=all_cycles_awake_and_clean ' "${out}" || fail "missing BLANK_CYCLES_OK"
ok "fake-SSH PASS exits 0 with single BLANK_CYCLES_OK"

out=$(run_fake slow_wake 4 f_slow)
grep -q '^BLANK_CYCLES_SLOW_WAKE ' "${out}" || fail "missing BLANK_CYCLES_SLOW_WAKE"
ok "fake-SSH SLOW_WAKE exits with distinct code 4"

out=$(run_fake dcs_error 5 f_dcs)
grep -q '^BLANK_CYCLES_DCS_ERROR ' "${out}" || fail "missing BLANK_CYCLES_DCS_ERROR"
ok "fake-SSH DCS_ERROR exits with distinct code 5"

out=$(run_fake sync_fail 3 f_sync)
grep -q '^BLANK_CYCLES_SYNC_FAIL ' "${out}" || fail "missing BLANK_CYCLES_SYNC_FAIL"
ok "fake-SSH SYNC_FAIL exits with distinct code 3"

for bad_mode in boot_drift pstore_growth coredump_growth missing_marker dup_marker bad_marker remote_fail ssh_drop_after_partial; do
	out=$(run_fake "${bad_mode}" 1 "f_${bad_mode}")
	grep -q '^BLANK_CYCLES_FAIL ' "${out}" || fail "${bad_mode} did not emit BLANK_CYCLES_FAIL"
done
grep -q '^CYCLE_RECORD: cycle=0 kind=long_blank blank_s=610 wake_ok=1$' "${LOG_DIR}/f_ssh_drop_after_partial.log" || fail "partial streamed cycle was not saved on SSH disconnect"
ok "fail-closed negative controls (boot_id, pstore, coredump, missing/dup/bad marker, remote_fail, partial durable log on SSH disconnect) exit 1"

# 5. Real remote payload end-to-end tests in sandbox
SYS_SANDBOX="${TMPDIR_HOST}/sandbox"
FAKE_BIN="${TMPDIR_HOST}/sandbox-bin"
FAKE_PROC="${SYS_SANDBOX}/proc"
SANDBOX_UID=$(id -u rescue 2>/dev/null || id -u)
REMOTE_BAK_DIR="${TMPDIR_HOST}/remote-bak"

setup_sandbox() {
	rm -rf "${SYS_SANDBOX}" "${FAKE_BIN}" "${REMOTE_BAK_DIR}"
	mkdir -p \
		"${SYS_SANDBOX}/sys/class/drm/card0-Unknown-1" \
		"${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight" \
		"${SYS_SANDBOX}/sys/fs/pstore" \
		"${SYS_SANDBOX}/var/lib/systemd/coredump" \
		"${SYS_SANDBOX}/proc/sys/kernel/random" \
		"${SYS_SANDBOX}/run/user/${SANDBOX_UID}" \
		"${FAKE_BIN}" "${REMOTE_BAK_DIR}"

	echo "connected" > "${SYS_SANDBOX}/sys/class/drm/card0-Unknown-1/status"
	echo "On" > "${SYS_SANDBOX}/sys/class/drm/card0-Unknown-1/dpms"
	echo "0" > "${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight/bl_power"
	echo "466" > "${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight/brightness"
	echo "466" > "${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight/actual_brightness"
	echo "yes" > "${SYS_SANDBOX}/wlr_enabled"
	echo "1001 1002" > "${SYS_SANDBOX}/session_pids"
	echo "11111111-2222-3333-4444-555555555555" > "${SYS_SANDBOX}/proc/sys/kernel/random/boot_id"
	echo "1234.00 100.00" > "${SYS_SANDBOX}/proc/uptime"
	printf " 34:         42   GICv3  34 Level     s2mps23-pwrkey\n 53:        120   GICv3  53 Edge      s6sy761\n" > "${SYS_SANDBOX}/proc/interrupts"
	python3 -c 'import socket; s=socket.socket(socket.AF_UNIX); s.bind("'"${SYS_SANDBOX}/run/user/${SANDBOX_UID}/wayland-0"'"); s.close()'
	echo "0" > "${SYS_SANDBOX}/wake_delay_s"
	echo "0" > "${SYS_SANDBOX}/cycle_counter"
	echo "" > "${SYS_SANDBOX}/inject_mode"

	cat > "${FAKE_BIN}/wlr-randr" <<EOF
#!/bin/bash
sb="${SYS_SANDBOX}"
if [ "\$#" -eq 0 ]; then
	en=\$(cat "\${sb}/wlr_enabled")
	echo "Unknown-1 \"Samsung\""
	echo "  Physical size: 71x158 mm"
	echo "  Enabled: \${en}"
	exit 0
fi
if [ "\$*" = "--output Unknown-1 --off" ]; then
	c=\$(cat "\${sb}/cycle_counter")
	c=\$((c + 1))
	echo "\${c}" > "\${sb}/cycle_counter"
	echo "no" > "\${sb}/wlr_enabled"
	echo "Off" > "\${sb}/sys/class/drm/card0-Unknown-1/dpms"
	echo "4" > "\${sb}/sys/class/backlight/s6e3had-backlight/bl_power"
	echo "0" > "\${sb}/sys/class/backlight/s6e3had-backlight/actual_brightness"
	imode=\$(cat "\${sb}/inject_mode")
	if [ "\${imode}" = "boot_drift_c2" ] && [ "\${c}" -eq 2 ]; then
		echo "99999999-2222-3333-4444-555555555555" > "\${sb}/proc/sys/kernel/random/boot_id"
	elif [ "\${imode}" = "pstore_c2" ] && [ "\${c}" -eq 2 ]; then
		touch "\${sb}/sys/fs/pstore/dmesg-ramoops-0"
	elif [ "\${imode}" = "coredump_c2" ] && [ "\${c}" -eq 2 ]; then
		touch "\${sb}/var/lib/systemd/coredump/core.keel.1000.zst"
	fi
elif [ "\$*" = "--output Unknown-1 --on" ]; then
	delay=\$(cat "\${sb}/wake_delay_s")
	if [ "\${delay}" != "0" ]; then
		(
			sleep "\${delay}"
			echo "yes" > "\${sb}/wlr_enabled"
			echo "On" > "\${sb}/sys/class/drm/card0-Unknown-1/dpms"
			echo "0" > "\${sb}/sys/class/backlight/s6e3had-backlight/bl_power"
			echo "466" > "\${sb}/sys/class/backlight/s6e3had-backlight/actual_brightness"
		) >/dev/null 2>&1 &
	else
		echo "yes" > "\${sb}/wlr_enabled"
		echo "On" > "\${sb}/sys/class/drm/card0-Unknown-1/dpms"
		echo "0" > "\${sb}/sys/class/backlight/s6e3had-backlight/bl_power"
		echo "466" > "\${sb}/sys/class/backlight/s6e3had-backlight/actual_brightness"
	fi
fi
EOF
	chmod +x "${FAKE_BIN}/wlr-randr"

	cat > "${FAKE_BIN}/dmesg" <<EOF
#!/bin/bash
sb="${SYS_SANDBOX}"
echo "[    0.450000] exynos-dsim-backlight 19ec0000.backlight: Exynos DSIM0 DCS 0x51 + 0x28/0x29 backlight ready (dbv 8..2047, default 1023, enable=1)"
c=\$(cat "\${sb}/cycle_counter")
imode=\$(cat "\${sb}/inject_mode")
if [ "\${imode}" = "dcs_warn_c2" ] && [ "\${c}" -ge 2 ]; then
	echo "[  200.123456] exynos-dsim-backlight 19ec0000.backlight: timed out waiting for DSIM0 blanking window (DCS 0x28)"
fi
EOF
	chmod +x "${FAKE_BIN}/dmesg"

	cat > "${FAKE_BIN}/journalctl" <<'EOF'
#!/bin/bash
exit 0
EOF
	chmod +x "${FAKE_BIN}/journalctl"
}

SANDBOX_SSH="${TMPDIR_HOST}/sandbox-ssh"
cat > "${SANDBOX_SSH}" <<EOF
#!/bin/bash
export PATH="${FAKE_BIN}:\${PATH}"
export P3S_TEST_SYS_ROOT="${SYS_SANDBOX}"
export P3S_TEST_PROC_DIR="${FAKE_PROC}"
export P3S_TEST_REMOTE_LOG_DIR="${REMOTE_BAK_DIR}"
exec bash -s
EOF
chmod +x "${SANDBOX_SSH}"

# 5a. Long first blank + 2 short cycles PASS with physical_touch=UNTESTED
setup_sandbox
E2E_PASS_LOG="${LOG_DIR}/sandbox-pass.log"
set +e
P3S_SSH_CMD="${SANDBOX_SSH}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" \
	"${SCRIPT}" --run --first-blank-secs 1 --cycles 2 --blank-secs 1 --wake-threshold-ms 2000 --log "${E2E_PASS_LOG}" 192.0.2.1 > "${TMPDIR_HOST}/sb_pass.out" 2>&1
rc=$?
set -e
[ "${rc}" -eq 0 ] || fail "sandbox pass failed rc=${rc}: out=$(cat "${TMPDIR_HOST}/sb_pass.out") log=$(cat "${E2E_PASS_LOG}")"
grep -q '^BLANK_CYCLES_OK reason=all_cycles_awake_and_clean ' "${TMPDIR_HOST}/sb_pass.out" || fail "unexpected pass output: $(cat "${TMPDIR_HOST}/sb_pass.out")"
grep -q 'CYCLE_RECORD: cycle=0 kind=long_blank blank_s=1 ' "${E2E_PASS_LOG}" || fail "missing long_blank cycle=0"
grep -q 'CYCLE_RECORD: cycle=2 kind=short blank_s=1 ' "${E2E_PASS_LOG}" || fail "missing short cycle=2"
grep -q 'BLANK_CYCLES_RESULT=PASS .* cycles=3 .* physical_touch=UNTESTED physical_pwrkey=UNTESTED$' "${E2E_PASS_LOG}" || fail "missing expected PASS summary with UNTESTED IRQs"
[ "$(find "${REMOTE_BAK_DIR}" -maxdepth 1 -name 'p3s-blank-cycles-*.log' | wc -l)" -ge 1 ] || fail "remote backup log missing"
ok "real remote payload runs long_blank + short cycles cleanly with UNTESTED physical touch/pwrkey and durable remote backup"

# 5b. Synthetic power-key wake mode distinguishes synthetic input from hardware PMIC IRQ
setup_sandbox
PK_WAKE_HELPER="${TMPDIR_HOST}/pk-wake-cmd"
cat > "${PK_WAKE_HELPER}" <<EOF
#!/bin/bash
"${FAKE_BIN}/wlr-randr" --output "\$1" --on
EOF
chmod +x "${PK_WAKE_HELPER}"

SANDBOX_SSH_PK="${TMPDIR_HOST}/sandbox-ssh-pk"
cat > "${SANDBOX_SSH_PK}" <<EOF
#!/bin/bash
export PATH="${FAKE_BIN}:\${PATH}"
export P3S_TEST_SYS_ROOT="${SYS_SANDBOX}"
export P3S_TEST_PROC_DIR="${FAKE_PROC}"
export P3S_TEST_REMOTE_LOG_DIR="${REMOTE_BAK_DIR}"
export P3S_BLANK_WAKE_CMD="${PK_WAKE_HELPER}"
exec bash -s
EOF
chmod +x "${SANDBOX_SSH_PK}"

E2E_PK_LOG="${LOG_DIR}/sandbox-pk.log"
set +e
P3S_SSH_CMD="${SANDBOX_SSH_PK}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" \
	"${SCRIPT}" --run --cycles 2 --blank-secs 1 --wake-power-key --log "${E2E_PK_LOG}" 192.0.2.1 > "${TMPDIR_HOST}/sb_pk.out" 2>&1
rc=$?
set -e
[ "${rc}" -eq 0 ] || fail "sandbox power-key failed rc=${rc}: $(cat "${TMPDIR_HOST}/sb_pk.out")"
grep -q 'wake_mode=power-key wake_source=synthetic_uinput_key_power ' "${E2E_PK_LOG}" || fail "missing synthetic_uinput_key_power marker"
grep -q 'BLANK_CYCLES_RESULT=PASS .* wake_mode=power-key .* physical_pwrkey=UNTESTED_SYNTHETIC_UINPUT$' "${E2E_PK_LOG}" || fail "missing UNTESTED_SYNTHETIC_UINPUT marker"
ok "synthetic KEY_POWER wake mode clearly separates synthetic uinput from physical PMIC IRQ"

# 5c. Slow wake exceeding --wake-threshold-ms returns exit 4 (BLANK_CYCLES_SLOW_WAKE)
setup_sandbox
echo "0.35" > "${SYS_SANDBOX}/wake_delay_s"
E2E_SLOW_LOG="${LOG_DIR}/sandbox-slow.log"
set +e
P3S_SSH_CMD="${SANDBOX_SSH}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" \
	"${SCRIPT}" --run --cycles 1 --blank-secs 1 --wake-threshold-ms 120 --wake-poll-ms 2000 --log "${E2E_SLOW_LOG}" 192.0.2.1 > "${TMPDIR_HOST}/sb_slow.out" 2>&1
rc=$?
set -e
[ "${rc}" -eq 4 ] || fail "sandbox slow_wake expected rc=4, got ${rc}: $(cat "${TMPDIR_HOST}/sb_slow.out")"
grep -q '^BLANK_CYCLES_SLOW_WAKE ' "${TMPDIR_HOST}/sb_slow.out" || fail "missing BLANK_CYCLES_SLOW_WAKE"
[ "$(cat "${SYS_SANDBOX}/wlr_enabled")" = "yes" ] || fail "display not awake after slow_wake"
ok "sandbox slow wake over configurable threshold returns exit 4 and keeps display awake"

# 5d. New exynos-dsim-backlight DCS 0x28 warning returns exit 5 (BLANK_CYCLES_DCS_ERROR)
setup_sandbox
echo "dcs_warn_c2" > "${SYS_SANDBOX}/inject_mode"
E2E_DCS_LOG="${LOG_DIR}/sandbox-dcs.log"
set +e
P3S_SSH_CMD="${SANDBOX_SSH}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" \
	"${SCRIPT}" --run --cycles 2 --blank-secs 1 --log "${E2E_DCS_LOG}" 192.0.2.1 > "${TMPDIR_HOST}/sb_dcs.out" 2>&1
rc=$?
set -e
[ "${rc}" -eq 5 ] || fail "sandbox dcs_warn expected rc=5, got ${rc}: $(cat "${TMPDIR_HOST}/sb_dcs.out")"
grep -q '^BLANK_CYCLES_DCS_ERROR ' "${TMPDIR_HOST}/sb_dcs.out" || fail "missing BLANK_CYCLES_DCS_ERROR"
grep -q 'DMESG_DCS_NEW_ERROR: .*DCS 0x28' "${E2E_DCS_LOG}" || fail "missing DMESG_DCS_NEW_ERROR line"
ok "sandbox new exynos-dsim-backlight DCS warning returns exit 5"

# 5e. Sandbox boot_id drift, pstore growth, and coredump return exit 1 and restore awake display
for inj in boot_drift_c2 pstore_c2 coredump_c2; do
	setup_sandbox
	echo "${inj}" > "${SYS_SANDBOX}/inject_mode"
	set +e
	P3S_SSH_CMD="${SANDBOX_SSH}" P3S_BLANK_CYCLES_LOG_DIR="${LOG_DIR}" \
		"${SCRIPT}" --run --cycles 2 --blank-secs 1 --log "${LOG_DIR}/sb_${inj}.log" 192.0.2.1 > "${TMPDIR_HOST}/sb_${inj}.out" 2>&1
	rc=$?
	set -e
	[ "${rc}" -eq 1 ] || fail "sandbox ${inj} expected rc=1, got ${rc}"
	grep -q '^BLANK_CYCLES_FAIL ' "${TMPDIR_HOST}/sb_${inj}.out" || fail "sandbox ${inj} missing BLANK_CYCLES_FAIL"
	[ "$(cat "${SYS_SANDBOX}/wlr_enabled")" = "yes" ] || fail "display not restored awake after ${inj}"
done
ok "sandbox boot_id drift, pstore growth, and keel coredump fail closed (exit 1) and restore awake display"

echo "ALL_TESTS_PASSED (${PASS_COUNT})"
