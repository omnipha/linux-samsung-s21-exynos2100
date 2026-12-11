#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-panel-accept.sh (#79).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=p3s-data-root.sh
. "${SCRIPT_DIR}/p3s-data-root.sh"
TARGET="${SCRIPT_DIR}/p3s-panel-accept.sh"
V82_LOG="${P3S_V82_FAIL_LOG:-$(p3s_mb011_path "images/v82-panel-mm/acceptance/device-v82-no-drm.log")}"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-panel-accept.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & invalid usage guards
[ -x "${TARGET}" ] || fail "p3s-panel-accept.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" >/dev/null 2>&1; then
	fail "expected missing arguments to exit non-zero"
fi
if "${TARGET}" --fixture "${TMPDIR_ROOT}" rescue@10.0.0.2 >/dev/null 2>&1; then
	fail "expected conflicting --fixture and host target to exit non-zero"
fi
ok "executable, valid bash syntax, and CLI argument guards pass"

# 2. Positive v83 fixture directory -> PASS
POS_DIR="${TMPDIR_ROOT}/pos-dir"
mkdir -p "${POS_DIR}"
printf '245\n' > "${POS_DIR}/uptime_sec"
printf '/dev/dri/card0\n' > "${POS_DIR}/dri"
cat > "${POS_DIR}/dmesg" <<'EOF'
[    0.000000] Booting Linux on physical CPU 0x0000000000 [0x412fd050]
[    1.234567] simple-framebuffer chosen:framebuffer: [drm] registered panic notifier
[    1.240000] [drm] Initialized simpledrm 1.0.0 for chosen:framebuffer on minor 0
EOF
printf '71\n' > "${POS_DIR}/dt_width_mm"
printf '158\n' > "${POS_DIR}/dt_height_mm"
cat > "${POS_DIR}/wlr_randr" <<'EOF'
DSI-1 "Unknown-1"
  Physical size: 71x158 mm
  Enabled: yes
  Modes:
    1440x3200 px, 60.000000 Hz (preferred, current)
EOF
cat > "${POS_DIR}/proc_exes" <<'EOF'
/usr/bin/keel
/usr/libexec/deck
/usr/bin/rudder
EOF

POS_OUT=$("${TARGET}" --fixture "${POS_DIR}" --out "${TMPDIR_ROOT}/captured.log")
grep -q 'PANEL_ACCEPT_PASS' <<< "${POS_OUT}" || fail "positive dir fixture missing PANEL_ACCEPT_PASS: ${POS_OUT}"
grep -q 'Summary: 6 passed, 0 failed' <<< "${POS_OUT}" || fail "positive dir fixture wrong summary: ${POS_OUT}"
ok "positive v83 fixture directory passes all 6 checks"

# 3. Positive single-file capture fixture -> PASS
CAP_OUT=$("${TARGET}" --fixture "${TMPDIR_ROOT}/captured.log")
grep -q 'PANEL_ACCEPT_PASS' <<< "${CAP_OUT}" || fail "positive captured log fixture failed: ${CAP_OUT}"
ok "positive single-file capture fixture passes"

# 4. Negative fixture: real v82 failure log (or equivalent synthetic v82 fixture when host log is absent) MUST FAIL
V82_INPUT="${V82_LOG}"
V82_LABEL="device-v82-no-drm.log"
if [ ! -r "${V82_INPUT}" ]; then
	echo "NOTE: host v82 negative fixture absent (${V82_LOG}); generating synthetic v82-no-drm fixture"
	V82_INPUT="${TMPDIR_ROOT}/synth-v82-no-drm.log"
	V82_LABEL="synthetic v82-no-drm"
	cat > "${V82_INPUT}" <<'EOF'
===UPTIME===
245
===DT===
71 158
===DRI===
DRI_NONE
===DRM-DMESG===
[    1.234567] platform chosen:framebuffer: deferred probe pending
===WLR-RANDR===
WLR_RANDR_UNAVAILABLE rt_dir=/run/user/1000 wl_sock=none
===PROC-EXES===
EOF
fi
if V82_OUT=$("${TARGET}" --fixture "${V82_INPUT}" 2>&1); then
	fail "v82 failure log (${V82_INPUT}) unexpectedly PASSED"
fi
grep -q 'PANEL_ACCEPT_FAIL' <<< "${V82_OUT}" || fail "v82 failure output missing PANEL_ACCEPT_FAIL: ${V82_OUT}"
grep -q 'FAIL: \[dri_card\]' <<< "${V82_OUT}" || fail "v82 failure missed missing /dev/dri/card*: ${V82_OUT}"
grep -q 'FAIL: \[chosen_framebuffer_deferred\]' <<< "${V82_OUT}" || fail "v82 failure missed deferred probe pending: ${V82_OUT}"
grep -q 'FAIL: \[wlr_randr_mm\]' <<< "${V82_OUT}" || fail "v82 failure missed missing wlr-randr: ${V82_OUT}"
grep -q 'FAIL: \[omnipha_usr_procs\]' <<< "${V82_OUT}" || fail "v82 failure missed missing /usr processes: ${V82_OUT}"
ok "negative fixture ${V82_LABEL} fails as expected on dri/deferred/wlr-randr/procs"

# 5. Targeted per-check negative controls
check_neg_case() {
	local name="$1"
	local needle="$2"
	local sub="${TMPDIR_ROOT}/neg-${name}"
	cp -a "${POS_DIR}" "${sub}"
	shift 2
	"$@" "${sub}"
	local out=""
	if out=$("${TARGET}" --fixture "${sub}" 2>&1); then
		fail "negative case ${name} unexpectedly passed"
	fi
	grep -q 'PANEL_ACCEPT_FAIL' <<< "${out}" || fail "negative case ${name} missing PANEL_ACCEPT_FAIL: ${out}"
	grep -qE "${needle}" <<< "${out}" || fail "negative case ${name} missing '${needle}': ${out}"
}

mut_low_uptime() { printf '120\n' > "$1/uptime_sec"; }
mut_no_dri()     { printf 'DRI_NONE\n' > "$1/dri"; }
mut_deferred()   { echo '[   19.940379] platform chosen:framebuffer: deferred probe pending: platform: wait for supplier /panel' >> "$1/dmesg"; }
mut_wrong_dt()   { printf '381\n' > "$1/dt_width_mm"; printf '846\n' > "$1/dt_height_mm"; }
mut_wrong_wlr()  { printf 'DSI-1 "Unknown-1"\n  Physical size: 381x846 mm\n' > "$1/wlr_randr"; }
mut_opt_procs()  { printf '/opt/omnipha/bin/keel\n/opt/omnipha/libexec/deck\n/opt/omnipha/bin/rudder\n' > "$1/proc_exes"; }

check_neg_case "low-uptime" 'FAIL: \[uptime\]' mut_low_uptime
check_neg_case "no-dri" 'FAIL: \[dri_card\]' mut_no_dri
check_neg_case "deferred-probe" 'FAIL: \[chosen_framebuffer_deferred\]' mut_deferred
check_neg_case "wrong-dt-mm" 'FAIL: \[dt_panel_mm\]' mut_wrong_dt
check_neg_case "wrong-wlr-mm" 'FAIL: \[wlr_randr_mm\]' mut_wrong_wlr
check_neg_case "opt-procs" 'FAIL: \[omnipha_usr_procs\]' mut_opt_procs
ok "targeted negative fixtures reject low uptime, missing dri, deferred probe, 381x846 dt/wlr-randr, and /opt/omnipha processes"

# 6. Mocked read-only SSH invocation test (no real SSH)
MOCK_SSH="${TMPDIR_ROOT}/mock-ssh"
SSH_LOG="${TMPDIR_ROOT}/ssh-args.log"
cat > "${MOCK_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
printf '%s\n' "\$*" > "${SSH_LOG}"
cat >/dev/null
cat "${TMPDIR_ROOT}/captured.log"
EOF
chmod +x "${MOCK_SSH}"

SSH_OUT=$(P3S_SSH_CMD="${MOCK_SSH}" "${TARGET}" rescue@10.0.0.2)
grep -q 'PANEL_ACCEPT_PASS' <<< "${SSH_OUT}" || fail "mocked SSH positive check failed: ${SSH_OUT}"
grep -q 'BatchMode=yes' "${SSH_LOG}" || fail "SSH missing BatchMode=yes"
grep -q 'StrictHostKeyChecking=yes' "${SSH_LOG}" || fail "SSH must preserve host-key verification"
grep -q 'rescue@10.0.0.2' "${SSH_LOG}" || fail "SSH target mismatch"
ok "read-only SSH path passes with host-key verification preserved"

echo "ALL_TESTS_PASSED (${PASS})"
