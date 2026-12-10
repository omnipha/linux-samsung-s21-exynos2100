#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Host-only regression tests for p3s-rescue/scripts/p3s-calliope-spike.sh (#60).
# Zero real SSH / device access.

set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "$0")/../.." && pwd)
TARGET="${ROOT_DIR}/p3s-rescue/scripts/p3s-calliope-spike.sh"
PASS=0

ok() {
	PASS=$((PASS + 1))
	echo "PASS: $1"
}

fail() {
	echo "FAIL: $1" >&2
	exit 1
}

[ -x "${TARGET}" ] || fail "${TARGET} is not executable"
bash -n "${TARGET}" || fail "bash -n failed on ${TARGET}"

"${TARGET}" --help >/dev/null || fail "--help failed"

BAD_RC=0
"${TARGET}" --unknown-flag 2>/dev/null || BAD_RC=$?
[ "${BAD_RC}" -eq 2 ] || fail "expected exit 2 on invalid option, got ${BAD_RC}"

ok "executable, bash -n, and CLI argument guards pass"

TMPDIR_ROOT=$(mktemp -d)
cleanup() {
	rm -rf "${TMPDIR_ROOT}"
}
trap cleanup EXIT

MOD_DIR="${TMPDIR_ROOT}/mod"
FAKEBIN="${TMPDIR_ROOT}/bin"
REAL_TMP="${TMPDIR_ROOT}/real_tmp"
mkdir -p "${MOD_DIR}" "${FAKEBIN}" "${REAL_TMP}/remote" "${TMPDIR_ROOT}/logs"

printf 'FAKE_KO_CALLIOPE_SPIKE_IMAGE\n' > "${MOD_DIR}/p3s_calliope_spike.ko"
(cd "${MOD_DIR}" && sha256sum p3s_calliope_spike.ko > SHA256SUMS)
MOD_SHA=$(awk '{print $1}' "${MOD_DIR}/SHA256SUMS")

NO_SSH="${FAKEBIN}/fail-ssh"
cat > "${NO_SSH}" <<'EOF'
#!/bin/bash
echo "ERROR: SSH must not be invoked in --dry-run mode" >&2
exit 99
EOF
chmod +x "${NO_SSH}"

# 1. Default --dry-run passes NO module parameters (params=0) and zero SSH
DRY_OUT=$(P3S_SSH_CMD="${NO_SSH}" "${TARGET}" --ko "${MOD_DIR}/p3s_calliope_spike.ko" rescue@10.0.0.2)
grep -q "^DRY_RUN_OK .*sha256=${MOD_SHA} params=0 " <<< "${DRY_OUT}" || fail "expected DRY_RUN_OK params=0: ${DRY_OUT}"
grep -q "(no params;" <<< "${DRY_OUT}" || fail "expected default plan to pass no params: ${DRY_OUT}"
ok "default --dry-run passes SHA256SUMS with 0 module params and zero SSH"

# 2. --dry-run arg matrix verifies option -> param mapping cleanly
for spec in \
	"--do-pd-restore|do_pd_restore=1|params=1" \
	"--do-pd-restore --pd-id 0|do_pd_restore=1 pd_id_set=1 pd_id=0|params=3" \
	"--do-pd-restore --pd-id 42|do_pd_restore=1 pd_id_set=1 pd_id=42|params=3" \
	"--do-sram-check|do_sram_check=1|params=1" \
	"--do-verify|do_verify=1|params=1" \
	"--do-stage2|do_stage2=1|params=1" \
	"--do-pd-restore --do-sram-check --do-verify --do-stage2|do_pd_restore=1 do_sram_check=1 do_verify=1 do_stage2=1|params=4"; do
	IFS='|' read -r flags exp_args exp_cnt <<< "${spec}"
	# shellcheck disable=SC2086
	OUT=$(P3S_SSH_CMD="${NO_SSH}" "${TARGET}" ${flags} --ko "${MOD_DIR}/p3s_calliope_spike.ko" rescue@10.0.0.2)
	grep -q "${exp_args}" <<< "${OUT}" || fail "missing '${exp_args}' for flags '${flags}': ${OUT}"
	grep -q "${exp_cnt}" <<< "${OUT}" || fail "missing '${exp_cnt}' for flags '${flags}': ${OUT}"
done
ok "--dry-run arg matrix covers individual, --pd-id N, and combined --do-* options"

# 2b. Reject invalid --pd-id flag combinations and non-numeric values
for bad_args in \
	"--pd-id 0" \
	"--do-pd-restore --pd-id abc" \
	"--do-pd-restore --pd-id -1" \
	"--do-pd-restore --pd-id"; do
	BAD_PD_RC=0
	# shellcheck disable=SC2086
	P3S_SSH_CMD="${NO_SSH}" "${TARGET}" ${bad_args} --ko "${MOD_DIR}/p3s_calliope_spike.ko" 2>/dev/null || BAD_PD_RC=$?
	[ "${BAD_PD_RC}" -eq 2 ] || fail "expected exit 2 for invalid pd-id args '${bad_args}', got ${BAD_PD_RC}"
done
ok "invalid --pd-id usage (missing --do-pd-restore, non-numeric, negative, missing arg) rejected with exit 2"

# 3. SHA256SUMS mismatch fails closed before SSH
printf 'corrupted\n' > "${MOD_DIR}/bad.ko"
printf '0000000000000000000000000000000000000000000000000000000000000000  bad.ko\n' >> "${MOD_DIR}/SHA256SUMS"
if P3S_SSH_CMD="${NO_SSH}" "${TARGET}" --ko "${MOD_DIR}/bad.ko" 2>/dev/null; then
	fail "expected SHA-256 mismatch to fail"
fi
ok "SHA256SUMS mismatch fails closed before SSH"

# Setup fake remote host environment for --run simulation
printf 'boot-id-before-1111\n' > "${REAL_TMP}/boot_id"
cat > "${REAL_TMP}/dmesg.buf" <<'KMSG'
[    0.000000] Booting Linux
KMSG

cat > "${FAKEBIN}/find" <<'EOF'
#!/bin/bash
# Simulate unreadable /sys/fs/pstore returning exit 1 under pipe
exit 1
EOF

cat > "${FAKEBIN}/lsmod" <<'EOF'
#!/bin/bash
printf 'Module                  Size  Used by\n'
EOF

cat > "${FAKEBIN}/uname" <<'EOF'
#!/bin/bash
printf '7.3.0-p3s-rescue\n'
EOF

cat > "${FAKEBIN}/sudo" <<EOF
#!/bin/bash
set -euo pipefail
printf 'SUDO: %s\n' "\$*" >> "${REAL_TMP}/sudo.log"
if [ "\${1:-}" = "-n" ]; then
	shift
fi
case "\${1:-}" in
true)
	exit 0
	;;
find)
	shift
	exec "${FAKEBIN}/find" "\$@"
	;;
dmesg)
	cat "${REAL_TMP}/dmesg.buf"
	exit 0
	;;
insmod)
	shift
	KO_FILE="\$1"
	shift || true
	printf 'INSMOD_ARGS:%s\n' "\$*" >> "${REAL_TMP}/insmod_args.log"
	[ -s "\${KO_FILE}" ]
	if [ "\${MOCK_DROP_START:-0}" != "1" ]; then
		echo "[  200.000001] p3s_calliope_spike: start (args=\$*)" >> "${REAL_TMP}/dmesg.buf"
	fi
	echo "[  200.000002] p3s_calliope_spike: plan: order=pd_restore->sram_check->verify->stage2; returning -ENODEV" >> "${REAL_TMP}/dmesg.buf"
	case "\${MOCK_CASE:-default}" in
	verify_missing_fw)
		echo "[  200.000010] p3s_calliope_spike: step verify: MISSING calliope_sram.bin (rc=-2, skipping SRAM copy and HVC 0xc6000110)" >> "${REAL_TMP}/dmesg.buf"
		echo "[  200.000011] p3s_calliope_spike: step stage2: REFUSED (verify did not succeed in this insmod)" >> "${REAL_TMP}/dmesg.buf"
		echo "[  200.000012] p3s_calliope_spike: summary pd_restore=not_requested sram_check=not_requested verify=MISSING stage2=refused failed_step=none" >> "${REAL_TMP}/dmesg.buf"
		;;
	stage2_alone)
		echo "[  200.000011] p3s_calliope_spike: step stage2: REFUSED (verify did not succeed in this insmod)" >> "${REAL_TMP}/dmesg.buf"
		echo "[  200.000012] p3s_calliope_spike: summary pd_restore=not_requested sram_check=not_requested verify=not_requested stage2=refused failed_step=none" >> "${REAL_TMP}/dmesg.buf"
		;;
	pd_id_zero)
		echo "[  200.000010] p3s_calliope_spike: step pd_restore: fid=0xc6000108 arg1=0x1 arg2=0x0 arg3=0x0 arg4=0x0 a0=0x0 a1=0x0 a2=0x0 a3=0x0" >> "${REAL_TMP}/dmesg.buf"
		echo "[  200.000012] p3s_calliope_spike: summary pd_restore=ok sram_check=not_requested verify=not_requested stage2=not_requested failed_step=none" >> "${REAL_TMP}/dmesg.buf"
		;;
	earlier_fail)
		echo "[  200.000010] p3s_calliope_spike: step sram_check: FAILED guard check at 0x18e00000" >> "${REAL_TMP}/dmesg.buf"
		echo "[  200.000011] p3s_calliope_spike: step verify: REFUSED (prior requested step failed)" >> "${REAL_TMP}/dmesg.buf"
		echo "[  200.000012] p3s_calliope_spike: summary pd_restore=NOT_AVAILABLE sram_check=failed verify=refused stage2=refused failed_step=sram_check" >> "${REAL_TMP}/dmesg.buf"
		;;
	no_summary)
		;;
	*)
		echo "[  200.000005] p3s_calliope_spike: step plan: plan-only mode: no opt-in steps enabled" >> "${REAL_TMP}/dmesg.buf"
		echo "[  200.000012] p3s_calliope_spike: summary pd_restore=not_requested sram_check=not_requested verify=not_requested stage2=not_requested failed_step=none" >> "${REAL_TMP}/dmesg.buf"
		;;
	esac
	echo "[  200.000020] p3s_calliope_spike: done (returning -ENODEV so nothing stays loaded)" >> "${REAL_TMP}/dmesg.buf"
	if [ "\${MOCK_BOOT_DRIFT:-0}" = "1" ]; then
		printf 'boot-id-after-2222\n' > "${REAL_TMP}/boot_id"
	fi
	if [ "\${MOCK_INSMOD_ZERO:-0}" = "1" ]; then
		exit 0
	fi
	echo "insmod: ERROR: could not insert module \${KO_FILE}: No such device" >&2
	exit 1
	;;
*)
	echo "unexpected sudo command: \$*" >&2
	exit 1
	;;
esac
EOF
chmod +x "${FAKEBIN}/find" "${FAKEBIN}/lsmod" "${FAKEBIN}/uname" "${FAKEBIN}/sudo"

FAKE_SSH="${FAKEBIN}/fake-ssh"
cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
printf 'SSH_ARGS: %s\n' "\$*" >> "${REAL_TMP}/ssh_calls.log"
TARGET=""
CMD=""
while [ \$# -gt 0 ]; do
	case "\$1" in
	-p|-i|-o) shift 2 ;;
	*)
		if [ -z "\${TARGET}" ]; then TARGET="\$1"; else CMD="\$1"; fi
		shift
		;;
	esac
done
case "\${CMD}" in
*"cat > "*)
	cat > "${REAL_TMP}/remote/spike.ko"
	;;
*"bash -s -- "*)
	REMOTE_TAIL="\${CMD#*bash -s -- }"
	eval "set -- \${REMOTE_TAIL}"
	shift
	SCRIPT=\$(cat)
	SCRIPT="\${SCRIPT//\\/proc\\/sys\\/kernel\\/random\\/boot_id/${REAL_TMP}/boot_id}"
	PATH="${FAKEBIN}:\${PATH}" bash -c "\${SCRIPT}" "remote_spike" "${REAL_TMP}/remote/spike.ko" "\$@"
	;;
*)
	echo "unexpected remote command: \${CMD}" >&2
	exit 1
	;;
esac
EOF
chmod +x "${FAKE_SSH}"

# 4. Default --run passes zero module parameters to sudo insmod and handles unreadable pstore
: > "${REAL_TMP}/insmod_args.log"
DEF_LOG="${TMPDIR_ROOT}/logs/default.log"
DEF_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --ko "${MOD_DIR}/p3s_calliope_spike.ko" --log "${DEF_LOG}" rescue@10.0.0.2)
grep -q '^SPIKE_PASS ' <<< "${DEF_OUT}" || fail "expected SPIKE_PASS for default run: ${DEF_OUT}"
grep -qx 'INSMOD_ARGS:' "${REAL_TMP}/insmod_args.log" || fail "default --run must pass 0 params to insmod, got: $(cat "${REAL_TMP}/insmod_args.log")"
grep -q 'pstore_before=0' "${DEF_LOG}" || fail "expected pstore_before=0"
grep -q 'SPIKE_SUMMARY: .*pd_restore=not_requested .*stage2=not_requested' <<< "${DEF_OUT}" || fail "missing default summary: ${DEF_OUT}"
ok "default --run passes zero insmod params, tolerates unreadable pstore, and enforces summary"

# 5. Arg matrix on --run passes exact module parameters and preserves known_hosts
: > "${REAL_TMP}/insmod_args.log"
MAT_LOG="${TMPDIR_ROOT}/logs/matrix.log"
MAT_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" MOCK_CASE=verify_missing_fw "${TARGET}" --run --do-verify --do-stage2 --known-hosts "${TMPDIR_ROOT}/kh" --ko "${MOD_DIR}/p3s_calliope_spike.ko" --log "${MAT_LOG}" rescue@10.0.0.2)
grep -q '^SPIKE_PASS ' <<< "${MAT_OUT}" || fail "expected SPIKE_PASS: ${MAT_OUT}"
grep -qx 'INSMOD_ARGS:do_verify=1 do_stage2=1' "${REAL_TMP}/insmod_args.log" || fail "unexpected insmod args: $(cat "${REAL_TMP}/insmod_args.log")"
grep -q 'UserKnownHostsFile=' "${REAL_TMP}/ssh_calls.log" || fail "known_hosts should be preserved"
grep -q 'verify: MISSING calliope_sram.bin' "${MAT_LOG}" || fail "expected MISSING firmware log"
! grep -q 'fid=0xc6000110' "${MAT_LOG}" || fail "missing firmware must skip HVC 0xc6000110"
grep -q 'step stage2: REFUSED' "${MAT_LOG}" || fail "expected stage2 refused when verify missed firmware"
! grep -q 'fid=0xc6000102' "${MAT_LOG}" || fail "stage2 must not invoke HVC 0xc6000102 when verify missed firmware"
ok "--do-verify --do-stage2 without firmware skips 0xC6000110 and refuses 0xC6000102"

# 6. --do-stage2 alone refuses 0xC6000102 without verify
S2_LOG="${TMPDIR_ROOT}/logs/stage2-alone.log"
S2_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" MOCK_CASE=stage2_alone "${TARGET}" --run --do-stage2 --ko "${MOD_DIR}/p3s_calliope_spike.ko" --log "${S2_LOG}" rescue@10.0.0.2)
grep -q 'SPIKE_SUMMARY: .*verify=not_requested stage2=refused' <<< "${S2_OUT}" || fail "expected stage2=refused: ${S2_OUT}"
! grep -q 'fid=0xc6000102' "${S2_LOG}" || fail "stage2 alone must not call 0xc6000102"
ok "--do-stage2 alone reports refused without 0xC6000102"

# 7. Earlier step failure refuses later verify step
EF_LOG="${TMPDIR_ROOT}/logs/earlier-fail.log"
EF_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" MOCK_CASE=earlier_fail "${TARGET}" --run --do-pd-restore --do-sram-check --do-verify --ko "${MOD_DIR}/p3s_calliope_spike.ko" --log "${EF_LOG}" rescue@10.0.0.2)
grep -q 'SPIKE_SUMMARY: .*sram_check=failed verify=refused stage2=refused failed_step=sram_check' <<< "${EF_OUT}" || fail "expected earlier failure refusal summary: ${EF_OUT}"
ok "earlier step failure refuses later steps in wrapper summary"

# 7b. --run --do-pd-restore --pd-id 0 forwards pd_id_set=1 pd_id=0 and records pd_restore=ok
: > "${REAL_TMP}/insmod_args.log"
PD_LOG="${TMPDIR_ROOT}/logs/pd-id-zero.log"
PD_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" MOCK_CASE=pd_id_zero "${TARGET}" --run --do-pd-restore --pd-id 0 --ko "${MOD_DIR}/p3s_calliope_spike.ko" --log "${PD_LOG}" rescue@10.0.0.2)
grep -q '^SPIKE_PASS ' <<< "${PD_OUT}" || fail "expected SPIKE_PASS for --pd-id 0: ${PD_OUT}"
grep -qx 'INSMOD_ARGS:do_pd_restore=1 pd_id_set=1 pd_id=0' "${REAL_TMP}/insmod_args.log" || fail "unexpected insmod args for --pd-id 0: $(cat "${REAL_TMP}/insmod_args.log")"
grep -q 'fid=0xc6000108 arg1=0x1 arg2=0x0 arg3=0x0 arg4=0x0' "${PD_LOG}" || fail "missing 0xC6000108 (1,0,0,0) log"
grep -q 'SPIKE_SUMMARY: .*pd_restore=ok ' <<< "${PD_OUT}" || fail "expected pd_restore=ok: ${PD_OUT}"
ok "--run --do-pd-restore --pd-id 0 forwards pd_id_set=1 pd_id=0 to insmod"

# 8. Fail-closed negative controls: missing summary, rc=0 insmod, ring wrap, boot_id drift
for neg in \
	"MOCK_CASE=no_summary|spike_summary" \
	"MOCK_INSMOD_ZERO=1|verify" \
	"MOCK_DROP_START=1|verify" \
	"MOCK_BOOT_DRIFT=1|verify"; do
	IFS='|' read -r env_pair exp_stage <<< "${neg}"
	printf 'boot-id-before-1111\n' > "${REAL_TMP}/boot_id"
	NEG_LOG="${TMPDIR_ROOT}/logs/neg-${RANDOM}.log"
	NEG_OUT=""
	if NEG_OUT=$(env "${env_pair}" P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --ko "${MOD_DIR}/p3s_calliope_spike.ko" --log "${NEG_LOG}" rescue@10.0.0.2 2>&1); then
		fail "expected negative case '${env_pair}' to fail closed"
	fi
	grep -q "SPIKE_FAIL stage=${exp_stage}" <<< "${NEG_OUT}" || fail "expected SPIKE_FAIL stage=${exp_stage} for ${env_pair}, got: ${NEG_OUT}"
done
ok "fail-closed negative controls reject missing summary, insmod rc=0, ring wrap, and boot_id drift"

echo "ALL_TESTS_PASSED (${PASS})"
