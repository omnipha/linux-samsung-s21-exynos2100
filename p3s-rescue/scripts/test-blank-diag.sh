#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# test-blank-diag.sh — Host-only tests for p3s-blank-diag.sh (#129).
# Exercises CLI validation, --dry-run, pure classifier truth table, and
# fail-closed fake-SSH output/exit-code contracts.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="${SCRIPT_DIR}/p3s-blank-diag.sh"

if [ ! -x "${SCRIPT}" ]; then
	echo "FAIL: ${SCRIPT} missing or not executable" >&2
	exit 1
fi
bash -n "${SCRIPT}"

TMPDIR_HOST=$(mktemp -d /tmp/p3s-blank-diag-test.XXXXXX)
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
for bad_args in "--unknown" "--wait-secs 0" "--wait-secs 16" "--wait-secs abc" "--journal-mins 0" "--journal-mins 1441" "--port abc" "--host"; do
	set +e
	# shellcheck disable=SC2086
	"${SCRIPT}" ${bad_args} >/dev/null 2>&1
	rc=$?
	set -e
	[ "${rc}" -eq 2 ] || fail "expected exit 2 for '${bad_args}', got ${rc}"
done
ok "CLI argument validation fails closed with exit 2"

# 2. Default --dry-run requires no SSH and reports DRY_RUN_OK
FAKE_SSH_NOOP="${TMPDIR_HOST}/fake-ssh-noop"
cat > "${FAKE_SSH_NOOP}" <<'EOF'
#!/bin/bash
echo "ERROR: ssh must not run in --dry-run" >&2
exit 99
EOF
chmod +x "${FAKE_SSH_NOOP}"

DRY_OUT=$(P3S_SSH_CMD="${FAKE_SSH_NOOP}" P3S_BLANK_DIAG_LOG_DIR="${LOG_DIR}" "${SCRIPT}")
grep -q '^DRY_RUN_OK target=rescue@192\.168\.178\.155 wait_secs=2 journal_mins=20$' <<< "${DRY_OUT}" || fail "unexpected dry-run output: ${DRY_OUT}"
ok "default --dry-run succeeds without SSH"

# 3. Direct classifier unit tests (shared p3s_blank_classify_facts)
P3S_BLANK_SOURCE_ONLY=1 source "${SCRIPT}"

c_out=$(p3s_blank_classify_facts 0 0 1 Off 4 0 0 Off 4 0 0 1 1 1 no 0)
grep -q '^BLANK_DIAG_RESULT=FAIL stage=boot_id reason=boot_id_changed$' <<< "${c_out}" || fail "boot_id fail: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 1 1 Off 4 0 0 Off 4 0 0 1 1 1 no 0)
grep -q '^BLANK_DIAG_RESULT=FAIL stage=pstore reason=new_pstore_files ' <<< "${c_out}" || fail "pstore fail: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 1 Off 4 0 0 Off 4 0 0 0 1 1 no 0)
grep -q '^BLANK_DIAG_RESULT=FAIL stage=fb0_restore reason=fb0_restore_failed$' <<< "${c_out}" || fail "fb0_restore fail: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 1 Off 4 0 0 Off 4 0 0 1 0 1 no 0)
grep -q '^BLANK_DIAG_RESULT=FAIL stage=wake reason=display_failed_to_wake$' <<< "${c_out}" || fail "wake fail: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 1 Off 4 0 0 Off 4 0 0 1 1 0 no 0)
grep -q '^BLANK_DIAG_RESULT=FAIL stage=session reason=session_not_usable$' <<< "${c_out}" || fail "session fail: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 0 Off 4 0 0 Off 4 0 0 1 1 1 no 0)
grep -q '^BLANK_DIAG_RESULT=FAIL stage=preflight reason=baseline_not_awake$' <<< "${c_out}" || fail "preflight fail: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 1 Off 4 0 0 Off 4 0 0 1 1 1 no 2)
grep -q '^BLANK_DIAG_RESULT=MEASURED reason=fb0_already_zero_on_dpms_off dcs_0x28=no pa_fb_nz=0 pb_fb_nz=0 pwr_irq_delta=2$' <<< "${c_out}" || fail "zeroed fb0: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 1 Off 4 0 123456 Off 4 0 0 1 1 1 no 0)
grep -q '^BLANK_DIAG_RESULT=MEASURED reason=fb0_retained_on_dpms_off_separated dcs_0x28=no pa_fb_nz=123456 pb_fb_nz=0 pwr_irq_delta=0$' <<< "${c_out}" || fail "separated fb0: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 1 Off 4 0 123456 Off 4 0 42 1 1 1 no 0)
grep -q '^BLANK_DIAG_RESULT=MEASURED reason=fb0_nonzero_after_black_fill dcs_0x28=no pa_fb_nz=123456 pb_fb_nz=42 pwr_irq_delta=0$' <<< "${c_out}" || fail "nonzero phase b: ${c_out}"

c_out=$(p3s_blank_classify_facts 1 0 1 Off 0 466 0 Off 0 466 0 1 1 1 no 0)
grep -q '^BLANK_DIAG_RESULT=SYNC_FAIL stage=blank_sync reason=dbv0_not_reached ' <<< "${c_out}" || fail "sync fail: ${c_out}"

ok "shared classifier separates boot_id, pstore, fb0_restore, wake, session, DBV0 sync failure, and Phase A/B fb0 hypotheses"

# 4. Fake-SSH harness tests for end-to-end marker & exit-code enforcement
FAKE_SSH="${TMPDIR_HOST}/fake-ssh"
cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
cat >/dev/null
mode="${FAKE_SSH_MODE:-measured_sep}"
case "${mode}" in
measured_sep)
	echo "META_BEFORE: kernel=7.3.0-p3s-rescue boot_before=boot-1 pstore_before=0"
	echo "DCS_CAPABILITIES: write_0x51=sysfs_bl_power_brightness write_0x28_0x29=none_needs_kernel_change readback=none_needs_kernel_change"
	echo "PHASE_A_NO_FILL: dpms=Off bl_power=4 brightness=466 actual_brightness=0 fb0_nonzero=900000"
	echo "PHASE_B_BLACK_FILL: dpms=Off bl_power=4 brightness=466 actual_brightness=0 fb0_nonzero=0"
	echo "POST_WAKE: enabled=yes dpms=On bl_power=0 brightness=466 actual_brightness=466 fb0_restored=1 wake_ok=1 session_ok=1"
	echo "BLANK_DIAG_RESULT=MEASURED reason=fb0_retained_on_dpms_off_separated dcs_0x28=no pa_fb_nz=900000 pb_fb_nz=0 pwr_irq_delta=0"
	;;
measured_zero)
	echo "BLANK_DIAG_RESULT=MEASURED reason=fb0_already_zero_on_dpms_off dcs_0x28=no pa_fb_nz=0 pb_fb_nz=0 pwr_irq_delta=0"
	;;
sync_fail)
	echo "BLANK_DIAG_RESULT=SYNC_FAIL stage=blank_sync reason=dbv0_not_reached pa_dpms=Off pa_bl=0 pa_abr=466 pb_dpms=Off pb_bl=0 pb_abr=466 dcs_0x28=no"
	;;
boot_drift)
	echo "BLANK_DIAG_RESULT=FAIL stage=boot_id reason=boot_id_changed"
	;;
pstore_growth)
	echo "BLANK_DIAG_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=1"
	;;
missing_marker)
	echo "PHASE_A_NO_FILL: dpms=Off"
	;;
dup_marker)
	echo "BLANK_DIAG_RESULT=MEASURED reason=fb0_already_zero_on_dpms_off dcs_0x28=no pa_fb_nz=0 pb_fb_nz=0 pwr_irq_delta=0"
	echo "BLANK_DIAG_RESULT=FAIL stage=pstore reason=new_pstore_files pstore_delta=1"
	;;
bad_marker)
	echo "BLANK_DIAG_RESULT=WEIRD reason=unexpected"
	;;
remote_fail)
	echo "BLANK_ERR stage=preflight rc=1: no connected DRM connector"
	exit 1
	;;
ssh_fail)
	echo "ssh: connect to host timed out" >&2
	exit 255
	;;
esac
EOF
chmod +x "${FAKE_SSH}"

run_fake() {
	local mode="$1" expected_rc="$2" log_name="$3"
	local out_file="${TMPDIR_HOST}/${log_name}.out"
	set +e
	FAKE_SSH_MODE="${mode}" P3S_SSH_CMD="${FAKE_SSH}" P3S_BLANK_DIAG_LOG_DIR="${LOG_DIR}" \
		"${SCRIPT}" --run --wait-secs 1 --log "${LOG_DIR}/${log_name}.log" 192.0.2.1 >"${out_file}" 2>&1
	local rc=$?
	set -e
	[ "${rc}" -eq "${expected_rc}" ] || fail "mode=${mode}: expected rc=${expected_rc}, got ${rc}; out=$(cat "${out_file}")"
	echo "${out_file}"
}

out=$(run_fake measured_sep 0 msep)
grep -q '^BLANK_DIAG_OK reason=fb0_retained_on_dpms_off_separated ' "${out}" || fail "missing BLANK_DIAG_OK in msep"
ok "fake-SSH MEASURED (separated fb0) exits 0 and emits single BLANK_DIAG_OK"

out=$(run_fake measured_zero 0 mzero)
grep -q '^BLANK_DIAG_OK reason=fb0_already_zero_on_dpms_off ' "${out}" || fail "missing BLANK_DIAG_OK in mzero"
ok "fake-SSH MEASURED (already-zero fb0) exits 0"

out=$(run_fake sync_fail 3 syncf)
grep -q '^BLANK_DIAG_SYNC_FAIL stage=blank_sync reason=dbv0_not_reached ' "${out}" || fail "missing BLANK_DIAG_SYNC_FAIL"
ok "fake-SSH SYNC_FAIL exits with distinct code 3"

for bad_mode in boot_drift pstore_growth missing_marker dup_marker bad_marker remote_fail ssh_fail; do
	out=$(run_fake "${bad_mode}" 1 "bad_${bad_mode}")
	grep -q '^BLANK_DIAG_FAIL ' "${out}" || fail "${bad_mode} did not emit BLANK_DIAG_FAIL"
done
ok "fail-closed negative controls (boot_id drift, pstore growth, missing/dup/malformed marker, remote/SSH errors) exit 1"

# 5. End-to-end execution of the real remote payload against a sandbox sysfs + fake fb0
SYS_SANDBOX="${TMPDIR_HOST}/sandbox"
FAKE_BIN="${TMPDIR_HOST}/sandbox-bin"
SANDBOX_UID=$(id -u rescue 2>/dev/null || id -u)
mkdir -p \
	"${SYS_SANDBOX}/sys/class/drm/card0-Unknown-1" \
	"${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight" \
	"${SYS_SANDBOX}/sys/class/graphics/fb0" \
	"${SYS_SANDBOX}/sys/class/power_supply/max170xx_battery" \
	"${SYS_SANDBOX}/sys/fs/pstore" \
	"${SYS_SANDBOX}/sys/kernel/debug" \
	"${SYS_SANDBOX}/proc/sys/kernel/random" \
	"${SYS_SANDBOX}/etc/systemd/logind.conf.d" \
	"${SYS_SANDBOX}/run/user/${SANDBOX_UID}" \
	"${FAKE_BIN}"

echo "connected" > "${SYS_SANDBOX}/sys/class/drm/card0-Unknown-1/status"
echo "On" > "${SYS_SANDBOX}/sys/class/drm/card0-Unknown-1/dpms"
echo "0" > "${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight/bl_power"
echo "466" > "${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight/brightness"
echo "466" > "${SYS_SANDBOX}/sys/class/backlight/s6e3had-backlight/actual_brightness"
echo "yes" > "${SYS_SANDBOX}/wlr_enabled"
echo "1" > "${SYS_SANDBOX}/session_ok"
echo "64,64" > "${SYS_SANDBOX}/sys/class/graphics/fb0/virtual_size"
echo "256" > "${SYS_SANDBOX}/sys/class/graphics/fb0/stride"
echo "32" > "${SYS_SANDBOX}/sys/class/graphics/fb0/bits_per_pixel"
echo "Full" > "${SYS_SANDBOX}/sys/class/power_supply/max170xx_battery/status"
echo "0" > "${SYS_SANDBOX}/sys/class/power_supply/max170xx_battery/current_now"
echo "4350000" > "${SYS_SANDBOX}/sys/class/power_supply/max170xx_battery/voltage_now"
echo "11111111-2222-3333-4444-555555555555" > "${SYS_SANDBOX}/proc/sys/kernel/random/boot_id"
echo "999.00 100.00" > "${SYS_SANDBOX}/proc/uptime"
printf " 34:         42   GICv3  34 Level     s2mps23-pwrkey\n" > "${SYS_SANDBOX}/proc/interrupts"
printf "HandlePowerKey=ignore\n" > "${SYS_SANDBOX}/etc/systemd/logind.conf"
python3 -c 'import socket; s=socket.socket(socket.AF_UNIX); s.bind("'"${SYS_SANDBOX}/run/user/${SANDBOX_UID}/wayland-0"'"); s.close()'

FAKE_FB0="${TMPDIR_HOST}/fake-fb0.bin"
python3 -c '
data = bytes((i * 37 + 11) % 256 for i in range(64 * 256))
open("'"${FAKE_FB0}"'", "wb").write(data)
'
ORIG_FB0_SHA=$(sha256sum "${FAKE_FB0}" | awk '{print $1}')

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
	echo "no" > "\${sb}/wlr_enabled"
	echo "Off" > "\${sb}/sys/class/drm/card0-Unknown-1/dpms"
	echo "4" > "\${sb}/sys/class/backlight/s6e3had-backlight/bl_power"
	echo "0" > "\${sb}/sys/class/backlight/s6e3had-backlight/actual_brightness"
elif [ "\$*" = "--output Unknown-1 --on" ]; then
	echo "yes" > "\${sb}/wlr_enabled"
	echo "On" > "\${sb}/sys/class/drm/card0-Unknown-1/dpms"
	echo "0" > "\${sb}/sys/class/backlight/s6e3had-backlight/bl_power"
	echo "466" > "\${sb}/sys/class/backlight/s6e3had-backlight/actual_brightness"
fi
EOF
chmod +x "${FAKE_BIN}/wlr-randr"

cat > "${FAKE_BIN}/systemctl" <<'EOF'
#!/bin/bash
echo "active"
EOF
cat > "${FAKE_BIN}/journalctl" <<'EOF'
#!/bin/bash
echo "Dec 10 06:50:00 mb011 p3s-dpms-bl-sync[500]: dpms=Off -> bl_power=4"
EOF
cat > "${FAKE_BIN}/dmesg" <<'EOF'
#!/bin/bash
echo "[    0.450000] exynos-dsim-backlight 19ec0000.backlight: Exynos DSIM0 DCS 0x51 backlight ready"
EOF
chmod +x "${FAKE_BIN}/systemctl" "${FAKE_BIN}/journalctl" "${FAKE_BIN}/dmesg"

SANDBOX_SSH="${TMPDIR_HOST}/sandbox-ssh"
cat > "${SANDBOX_SSH}" <<EOF
#!/bin/bash
export PATH="${FAKE_BIN}:\${PATH}"
export P3S_TEST_SYS_ROOT="${SYS_SANDBOX}"
export P3S_TEST_FB0_DEV="${FAKE_FB0}"
exec bash -s
EOF
chmod +x "${SANDBOX_SSH}"

E2E_LOG="${LOG_DIR}/sandbox-e2e.log"
set +e
P3S_SSH_CMD="${SANDBOX_SSH}" P3S_BLANK_DIAG_LOG_DIR="${LOG_DIR}" \
	"${SCRIPT}" --run --wait-secs 1 --log "${E2E_LOG}" 192.0.2.1 > "${TMPDIR_HOST}/e2e.out" 2>&1
e2e_rc=$?
set -e
[ "${e2e_rc}" -eq 0 ] || fail "sandbox e2e failed rc=${e2e_rc}: out=$(cat "${TMPDIR_HOST}/e2e.out") log=$(cat "${E2E_LOG}")"
grep -q '^BLANK_DIAG_OK reason=fb0_retained_on_dpms_off_separated ' "${TMPDIR_HOST}/e2e.out" || fail "sandbox e2e unexpected output: $(cat "${TMPDIR_HOST}/e2e.out")"
RESTORED_FB0_SHA=$(sha256sum "${FAKE_FB0}" | awk '{print $1}')
[ "${RESTORED_FB0_SHA}" = "${ORIG_FB0_SHA}" ] || fail "fake-fb0 was not restored identically (${RESTORED_FB0_SHA} != ${ORIG_FB0_SHA})"
[ "$(cat "${SYS_SANDBOX}/wlr_enabled")" = "yes" ] || fail "display not left enabled after sandbox e2e"
grep -q 'PHASE_A_NO_FILL: .* fb0_nonzero=' "${E2E_LOG}" || fail "missing Phase A in log"
grep -q 'PHASE_B_BLACK_FILL: .* fb0_nonzero=0 ' "${E2E_LOG}" || fail "Phase B did not zero fake-fb0"
grep -q 'DCS_CAPABILITIES: .* write_0x28_0x29=none_needs_kernel_change readback=none_needs_kernel_change' "${E2E_LOG}" || fail "missing DCS_CAPABILITIES in log"
ok "real remote payload executes Phase A + black-fill Phase B + exact fb0 SHA restore + wake + journal/IRQ capture in sandbox"

echo "ALL_TESTS_PASSED (${PASS_COUNT})"
