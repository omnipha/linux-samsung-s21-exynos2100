#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-abox-probe.sh (#60).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-abox-probe.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-abox-probe.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & CLI usage guards
[ -x "${TARGET}" ] || fail "p3s-abox-probe.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" --unknown-flag >/dev/null 2>&1; then
	fail "expected unknown flag to exit 2"
fi
if "${TARGET}" --port abc >/dev/null 2>&1; then
	fail "expected non-numeric port to exit 2"
fi
ok "executable, bash -n, and CLI argument guards pass"

# Prepare fake .ko + SHA256SUMS
MOD_DIR="${TMPDIR_ROOT}/mod"
mkdir -p "${MOD_DIR}"
printf 'FAKE_ELF_MODULE_BYTES\n' > "${MOD_DIR}/p3s_abox_probe.ko"
(cd "${MOD_DIR}" && sha256sum p3s_abox_probe.ko > SHA256SUMS)

# 2. Default --dry-run does not invoke SSH and validates SHA256SUMS
SSH_CALLED="${TMPDIR_ROOT}/ssh_called"
FAKE_SSH="${TMPDIR_ROOT}/fake-ssh"
cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
touch "${SSH_CALLED}"
exit 99
EOF
chmod +x "${FAKE_SSH}"

DRY_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${TMPDIR_ROOT}/dry.log" rescue@10.0.0.2)
[ ! -e "${SSH_CALLED}" ] || fail "dry-run unexpectedly invoked SSH"
[ ! -e "${TMPDIR_ROOT}/dry.log" ] || fail "dry-run should not execute or create run log"
grep -q '^DRY_RUN_OK ' <<< "${DRY_OUT}" || fail "missing DRY_RUN_OK: ${DRY_OUT}"
grep -q 'probe_s2mpu_rw=0' <<< "${DRY_OUT}" || fail "default must pass probe_s2mpu_rw=0"
grep -q 'probe_el2_log=0' <<< "${DRY_OUT}" || fail "default must pass probe_el2_log=0"
grep -q 'probe_el2_log_full=0' <<< "${DRY_OUT}" || fail "default must pass probe_el2_log_full=0"
ok "default --dry-run passes SHA256SUMS without invoking SSH"

DRY_EL2=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --probe-el2-log --ko "${MOD_DIR}/p3s_abox_probe.ko" rescue@10.0.0.2)
grep -q 'probe_el2_log=1' <<< "${DRY_EL2}" || fail "--probe-el2-log dry-run must pass probe_el2_log=1"
grep -q 'probe_el2_log_full=0' <<< "${DRY_EL2}" || fail "--probe-el2-log dry-run must keep probe_el2_log_full=0"
ok "--probe-el2-log --dry-run passes probe_el2_log=1 without invoking SSH"

DRY_EL2_FULL=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --probe-el2-log-full --ko "${MOD_DIR}/p3s_abox_probe.ko" rescue@10.0.0.2)
grep -q 'probe_el2_log_full=1' <<< "${DRY_EL2_FULL}" || fail "--probe-el2-log-full dry-run must pass probe_el2_log_full=1"
ok "--probe-el2-log-full --dry-run passes probe_el2_log_full=1 without invoking SSH"

# 3. Fail-closed on SHA-256 mismatch before SSH
BAD_DIR="${TMPDIR_ROOT}/bad-mod"
mkdir -p "${BAD_DIR}"
cp "${MOD_DIR}/p3s_abox_probe.ko" "${BAD_DIR}/p3s_abox_probe.ko"
printf '0000000000000000000000000000000000000000000000000000000000000000  p3s_abox_probe.ko\n' > "${BAD_DIR}/SHA256SUMS"
if P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --ko "${BAD_DIR}/p3s_abox_probe.ko" rescue@10.0.0.2 >/dev/null 2>&1; then
	fail "expected SHA256SUMS mismatch to fail closed"
fi
[ ! -e "${SSH_CALLED}" ] || fail "SHA256SUMS mismatch must fail before invoking SSH"
ok "SHA256SUMS mismatch fails closed before SSH"

# 4. --run success with fake SSH: upload + insmod (-ENODEV) + dmesg delta + preserved known_hosts
cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
set -euo pipefail
ARGS_FILE="${FAKE_SSH_LOG:?}"
printf 'ARGS: %s\n' "$*" >> "${ARGS_FILE}"
# Strip SSH options until target + cmd
TARGET=""
CMD=""
while [ $# -gt 0 ]; do
	case "$1" in
	-p|-i|-o) shift 2 ;;
	*)
		if [ -z "${TARGET}" ]; then
			TARGET="$1"
		else
			CMD="$1"
		fi
		shift
		;;
	esac
done

case "${CMD}" in
*"cat > "*)
	cat > "${FAKE_UPLOAD_CAPTURE:?}"
	;;
*"bash -s -- "*)
	# Verify no caller deletes known_hosts, and run simulated remote target
	SCRIPT_BODY=$(cat)
	grep -q 'insmod' <<< "${SCRIPT_BODY}"
	cat <<'OUT'
META: kernel=7.3.0-p3s-rescue boot_before=boot-id-123 pstore_before=0
CMD: sudo -n insmod /tmp/p3s_abox_probe.123.ko probe_s2mpu_rw=0
INSMOD: rc=1 msg=insmod: ERROR: could not insert module /tmp/p3s_abox_probe.123.ko: No such device
META_AFTER: boot_after=boot-id-123 pstore_after=0 loaded=none
=== DMESG_DELTA_BEGIN ===
[  100.000001] p3s_abox_probe: start (probe_write=0 probe_s2mpu_rw=0)
[  100.000010] p3s_abox_probe: hvc stage2_enable(0xc6000120): a0=0x1
[  100.000020] p3s_abox_probe: done (returning -ENODEV so nothing stays loaded)
=== DMESG_DELTA_END ===
OUT
	;;
*)
	echo "unexpected remote command: ${CMD}" >&2
	exit 1
	;;
esac
EOF
chmod +x "${FAKE_SSH}"

KH_FILE="${TMPDIR_ROOT}/known_hosts"
printf '10.0.0.2 ssh-ed25519 AAAATESTKEY\n' > "${KH_FILE}"
RUN_LOG="${TMPDIR_ROOT}/logs/probe-run.log"
RUN_OUT=$(FAKE_SSH_LOG="${TMPDIR_ROOT}/ssh.args" \
	FAKE_UPLOAD_CAPTURE="${TMPDIR_ROOT}/uploaded.ko" \
	P3S_SSH_CMD="${FAKE_SSH}" \
	"${TARGET}" --run --known-hosts "${KH_FILE}" --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${RUN_LOG}" rescue@10.0.0.2)

grep -q '^PROBE_PASS ' <<< "${RUN_OUT}" || fail "expected PROBE_PASS: ${RUN_OUT}"
cmp -s "${MOD_DIR}/p3s_abox_probe.ko" "${TMPDIR_ROOT}/uploaded.ko" || fail "uploaded .ko bytes mismatched"
[ -s "${RUN_LOG}" ] || fail "missing run log ${RUN_LOG}"
grep -q 'p3s_abox_probe: hvc stage2_enable' "${RUN_LOG}" || fail "missing dmesg delta in log"
grep -q 'StrictHostKeyChecking=accept-new' "${TMPDIR_ROOT}/ssh.args" || fail "missing StrictHostKeyChecking=accept-new"
grep -q 'AAAATESTKEY' "${KH_FILE}" || fail "known_hosts was modified/deleted"
ok "--run uploads exact .ko, accepts -ENODEV insmod, logs dmesg delta, and preserves known_hosts"

# 5. Negative control: vermagic mismatch (insmod fails without completion line in dmesg) -> PROBE_FAIL
cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
set -euo pipefail
TARGET=""
CMD=""
while [ $# -gt 0 ]; do
	case "$1" in
	-p|-i|-o) shift 2 ;;
	*)
		if [ -z "${TARGET}" ]; then TARGET="$1"; else CMD="$1"; fi
		shift
		;;
	esac
done
case "${CMD}" in
*"cat > "*) cat >/dev/null ;;
*"bash -s -- "*)
	cat >/dev/null
	echo "META: kernel=7.3.0-p3s-rescue boot_before=b1 pstore_before=0"
	echo "INSMOD: rc=1 msg=Invalid module format"
	echo "=== DMESG_DELTA_BEGIN ==="
	echo "[  101.000000] p3s_abox_probe: disagrees about version of symbol module_layout"
	echo "=== DMESG_DELTA_END ==="
	echo "PROBE_ERR: missing completion marker in dmesg delta"
	exit 1
	;;
esac
EOF
chmod +x "${FAKE_SSH}"

if P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${TMPDIR_ROOT}/logs/probe-fail.log" rescue@10.0.0.2 >/dev/null 2>&1; then
	fail "expected missing completion marker / vermagic failure to exit non-zero"
fi
[ -s "${TMPDIR_ROOT}/logs/probe-fail.log" ] || fail "expected failure log to be written"
ok "negative control (vermagic mismatch / missing completion marker) exits non-zero and writes log"

# 6. Regression test: execute REAL remote script body with unreadable pstore (find rc 1)
REAL_TMP="${TMPDIR_ROOT}/real-remote"
FAKEBIN="${REAL_TMP}/bin"
mkdir -p "${FAKEBIN}" "${REAL_TMP}/remote"
printf '[    1.000000] Booting Linux\n' > "${REAL_TMP}/dmesg.buf"
: > "${REAL_TMP}/sudo.log"

cat > "${FAKEBIN}/find" <<'EOF'
#!/bin/bash
echo "find: '/sys/fs/pstore': Permission denied" >&2
exit 1
EOF
cat > "${FAKEBIN}/lsmod" <<'EOF'
#!/bin/bash
echo "Module                  Size  Used by"
EOF
cat > "${FAKEBIN}/uname" <<'EOF'
#!/bin/bash
echo "7.3.0-p3s-rescue"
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
	[ -s "\${KO_FILE}" ]
	if [ "\${MOCK_DROP_START_MARKER:-0}" != "1" ]; then
		echo "[  120.000001] p3s_abox_probe: start (probe_write=0 probe_s2mpu_rw=0)" >> "${REAL_TMP}/dmesg.buf"
	fi
	echo "[  120.000010] p3s_abox_probe: hvc set_s2mpu_noaccess(idx=4): a0=0x0" >> "${REAL_TMP}/dmesg.buf"
	if [ "\${MOCK_OMIT_EL2_SUMMARY:-0}" != "1" ]; then
		case " \$* " in
		*" probe_el2_log_full=1 "*)
			echo "[  120.000015] p3s_abox_probe: hvc get_el2_log_full: summary complete=0 pages=1 hvc_calls=2 lines=1 meaningful=0 self_notices=1 bytes=4096 dmesg_est=120 truncated=0 last_a0=0x0 stop=incomplete_self_notice_loop" >> "${REAL_TMP}/dmesg.buf"
			;;
		*" probe_el2_log=1 "*)
			echo "[  120.000015] p3s_abox_probe: hvc get_el2_log_single: summary complete=0 pages=1 hvc_calls=1 lines=24 meaningful=24 self_notices=0 bytes=4096 dmesg_est=1024 truncated=1 last_a0=0x0 stop=incomplete_single_page_line_cap" >> "${REAL_TMP}/dmesg.buf"
			;;
		esac
	fi
	echo "[  120.000020] p3s_abox_probe: done (returning -ENODEV so nothing stays loaded)" >> "${REAL_TMP}/dmesg.buf"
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

cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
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
	cat > "${REAL_TMP}/remote/probe.ko"
	;;
*"bash -s -- "*)
	REMOTE_TAIL="\${CMD#*bash -s -- }"
	eval "set -- \${REMOTE_TAIL}"
	PATH="${FAKEBIN}:\${PATH}" bash -s -- "${REAL_TMP}/remote/probe.ko" "\${2:-0}" "\${3:-0}" "\${4:-0}"
	;;
*)
	echo "unexpected remote command: \${CMD}" >&2
	exit 1
	;;
esac
EOF
chmod +x "${FAKE_SSH}"

PSTORE_LOG="${TMPDIR_ROOT}/logs/pstore-unreadable.log"
PSTORE_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${PSTORE_LOG}" rescue@10.0.0.2)
grep -q '^PROBE_PASS ' <<< "${PSTORE_OUT}" || fail "expected PROBE_PASS when pstore find returns rc 1: ${PSTORE_OUT}"
grep -q 'pstore_before=0' "${PSTORE_LOG}" || fail "expected pstore_before=0 in log"
grep -q 'pstore_after=0' "${PSTORE_LOG}" || fail "expected pstore_after=0 in log"
grep -q 'SUDO: -n find /sys/fs/pstore' "${REAL_TMP}/sudo.log" || fail "expected sudo -n find /sys/fs/pstore to be invoked"
grep -q 'probe_el2_log_full=0' "${PSTORE_LOG}" || fail "default --run must pass probe_el2_log_full=0 remotely"
grep -q 'p3s_abox_probe: hvc set_s2mpu_noaccess' "${PSTORE_LOG}" || fail "expected insmod output in dmesg delta"
ok "unreadable pstore (find rc 1) with real remote script reaches insmod and passes (default full=0)"

# 6b. --run --probe-el2-log-full forwards probe_el2_log_full=1 and prints honest incomplete EL2_LOG_CAPTURE
: > "${REAL_TMP}/sudo.log"
FULL_LOG="${TMPDIR_ROOT}/logs/el2-full.log"
FULL_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --probe-el2-log-full --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${FULL_LOG}" rescue@10.0.0.2)
grep -q '^PROBE_PASS ' <<< "${FULL_OUT}" || fail "expected PROBE_PASS for --probe-el2-log-full: ${FULL_OUT}"
grep -q 'CMD: .*probe_el2_log_full=1' "${FULL_LOG}" || fail "missing probe_el2_log_full=1 in CMD log: $(cat "${FULL_LOG}")"
grep -q 'SUDO: -n insmod .*probe_el2_log_full=1' "${REAL_TMP}/sudo.log" || fail "missing probe_el2_log_full=1 in remote sudo insmod args: $(cat "${REAL_TMP}/sudo.log")"
grep -q 'EL2_LOG_CAPTURE: status=incomplete .*stop=incomplete_self_notice_loop' <<< "${FULL_OUT}" || fail "missing EL2_LOG_CAPTURE incomplete line: ${FULL_OUT}"
grep -q 'EL2_LOG_CAPTURE: status=incomplete .*stop=incomplete_self_notice_loop' "${FULL_LOG}" || fail "missing EL2_LOG_CAPTURE in log"
ok "--run --probe-el2-log-full forwards probe_el2_log_full=1 and emits honest incomplete EL2_LOG_CAPTURE"

# 6c. --run --probe-el2-log checks single-page summary and incomplete status
SINGLE_LOG="${TMPDIR_ROOT}/logs/el2-single.log"
SINGLE_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --probe-el2-log --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${SINGLE_LOG}" rescue@10.0.0.2)
grep -q '^PROBE_PASS ' <<< "${SINGLE_OUT}" || fail "expected PROBE_PASS for --probe-el2-log: ${SINGLE_OUT}"
grep -q 'EL2_LOG_CAPTURE: status=incomplete .*stop=incomplete_single_page_line_cap' <<< "${SINGLE_OUT}" || fail "missing single-page EL2_LOG_CAPTURE: ${SINGLE_OUT}"
ok "--run --probe-el2-log emits honest incomplete single-page EL2_LOG_CAPTURE"

# 6d. Missing EL2 summary fails closed at stage=el2_log_summary
NOSUM_LOG="${TMPDIR_ROOT}/logs/el2-missing-summary.log"
NOSUM_OUT=""
if NOSUM_OUT=$(MOCK_OMIT_EL2_SUMMARY=1 P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --probe-el2-log-full --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${NOSUM_LOG}" rescue@10.0.0.2 2>&1); then
	fail "expected missing EL2 summary to exit non-zero"
fi
grep -q 'PROBE_FAIL stage=el2_log_summary' <<< "${NOSUM_OUT}" || fail "expected PROBE_FAIL stage=el2_log_summary: ${NOSUM_OUT}"
ok "missing EL2 summary line fails closed at stage=el2_log_summary"

# 6e. Dmesg ring wrap (missing start marker) fails closed at stage=verify
WRAP_LOG="${TMPDIR_ROOT}/logs/ring-wrap.log"
WRAP_OUT=""
if WRAP_OUT=$(MOCK_DROP_START_MARKER=1 P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${WRAP_LOG}" rescue@10.0.0.2 2>&1); then
	fail "expected dmesg ring wrap to exit non-zero"
fi
grep -q 'PROBE_FAIL stage=verify' <<< "${WRAP_OUT}" || fail "expected PROBE_FAIL stage=verify on ring wrap: ${WRAP_OUT}"
grep -q 'missing start marker' "${WRAP_LOG}" || fail "expected missing start marker diagnostic in log"
ok "dmesg ring wrap (missing start marker) fails closed at stage=verify"

# 7. Remote stage failure visibility: failing dmesg prints stage and stderr into log
cat > "${FAKEBIN}/sudo" <<EOF
#!/bin/bash
if [ "\${1:-}" = "-n" ]; then shift; fi
case "\${1:-}" in
true) exit 0 ;;
find) shift; exec "${FAKEBIN}/find" "\$@" ;;
dmesg) echo "dmesg: read kernel buffer failed: Operation not permitted" >&2; exit 1 ;;
*) exit 1 ;;
esac
EOF
chmod +x "${FAKEBIN}/sudo"

ERR_LOG="${TMPDIR_ROOT}/logs/dmesg-fail.log"
ERR_OUT=""
if ERR_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --ko "${MOD_DIR}/p3s_abox_probe.ko" --log "${ERR_LOG}" rescue@10.0.0.2 2>&1); then
	fail "expected failing dmesg to exit non-zero"
fi
grep -q 'PROBE_ERR stage=dmesg_before rc=1' "${ERR_LOG}" || fail "missing PROBE_ERR stage=dmesg_before in log: $(cat "${ERR_LOG}")"
grep -q 'Operation not permitted' "${ERR_LOG}" || fail "missing remote stderr in log"
grep -q 'PROBE_FAIL stage=dmesg_before' <<< "${ERR_OUT}" || fail "missing PROBE_FAIL stage=dmesg_before on output: ${ERR_OUT}"
ok "failing remote stage surfaces stderr and PROBE_ERR stage name loudly"

echo "ALL_TESTS_PASSED (${PASS})"
