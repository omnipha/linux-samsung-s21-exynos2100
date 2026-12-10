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
ok "default --dry-run passes SHA256SUMS without invoking SSH"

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

echo "ALL_TESTS_PASSED (${PASS})"
