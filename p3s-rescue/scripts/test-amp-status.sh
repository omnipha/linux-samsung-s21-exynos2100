#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-amp-status.sh (#60).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-amp-status.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-amp-status.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & invalid CLI usage guards
[ -x "${TARGET}" ] || fail "p3s-amp-status.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" --unknown-flag >/dev/null 2>&1; then
	fail "expected unknown flag to exit 2"
fi
if "${TARGET}" --port xyz >/dev/null 2>&1; then
	fail "expected non-numeric port to exit 2"
fi
ok "executable, bash -n, and CLI guards pass"

# 2. Default --dry-run does not invoke SSH or create logs
SSH_CALLED="${TMPDIR_ROOT}/ssh_called"
FAKE_SSH="${TMPDIR_ROOT}/fake-ssh"
cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
touch "${SSH_CALLED}"
exit 99
EOF
chmod +x "${FAKE_SSH}"

DRY_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --log "${TMPDIR_ROOT}/dry.log" rescue@10.0.0.2)
[ ! -e "${SSH_CALLED}" ] || fail "dry-run unexpectedly invoked SSH"
[ ! -e "${TMPDIR_ROOT}/dry.log" ] || fail "dry-run must not write a log"
grep -q '^DRY_RUN_OK ' <<< "${DRY_OUT}" || fail "missing DRY_RUN_OK: ${DRY_OUT}"
ok "default --dry-run prints plan without invoking SSH"

# 3. Direct unit tests of shared p3s_amp_classify_facts
P3S_AMP_SOURCE_ONLY=1 source "${TARGET}"

OUT=$(p3s_amp_classify_facts "cs35l41" "cs35l41")
grep -q '^AMP_RESULT=PASS reason=both_amps_bound_cs35l41 devs=3-0040:cs35l41,3-0041:cs35l41$' <<< "${OUT}" || fail "unit both bound wrong: ${OUT}"

OUT=$(p3s_amp_classify_facts "cs35l41" "unbound")
grep -q '^AMP_RESULT=FAIL stage=verify reason=amp_not_bound bound_40=cs35l41 bound_41=unbound$' <<< "${OUT}" || fail "unit one unbound wrong: ${OUT}"

OUT=$(p3s_amp_classify_facts "missing" "cs35l41")
grep -q '^AMP_RESULT=FAIL stage=verify reason=amp_not_bound bound_40=missing bound_41=cs35l41$' <<< "${OUT}" || fail "unit one missing wrong: ${OUT}"
ok "direct unit tests on shared p3s_amp_classify_facts verify PASS/FAIL rules"

setup_fake_remote() {
	local name="$1"
	local root="${TMPDIR_ROOT}/${name}"
	local bin="${root}/bin"
	mkdir -p "${bin}" "${root}/sys/bus/i2c/devices/3-0040" \
		"${root}/sys/bus/i2c/devices/3-0041" \
		"${root}/sys/bus/i2c/drivers/cs35l41" \
		"${root}/sys/kernel/debug/regmap/3-0040" \
		"${root}/sys/kernel/debug/regmap/3-0041" \
		"${root}/proc/asound"

	printf 'cs35l40\n' > "${root}/sys/bus/i2c/devices/3-0040/name"
	printf 'cs35l40\n' > "${root}/sys/bus/i2c/devices/3-0041/name"
	ln -sfn "${root}/sys/bus/i2c/drivers/cs35l41" "${root}/sys/bus/i2c/devices/3-0040/driver"
	ln -sfn "${root}/sys/bus/i2c/drivers/cs35l41" "${root}/sys/bus/i2c/devices/3-0041/driver"
	printf '%s\n' '--- no soundcards ---' > "${root}/proc/asound/cards"
	printf '0000: 00035a40\n' > "${root}/sys/kernel/debug/regmap/3-0040/registers"
	printf '0000: 00035a40\n' > "${root}/sys/kernel/debug/regmap/3-0041/registers"

	cat > "${bin}/uname" <<'EOF'
#!/bin/bash
echo "7.3.0-p3s-rescue"
EOF
	cat > "${bin}/readlink" <<EOF
#!/bin/bash
arg="\${@: -1}"
if [[ "\${arg}" == /sys/* ]]; then
	/bin/readlink -f "${root}\${arg}"
else
	/bin/readlink "\$@"
fi
EOF
	cat > "${bin}/cat" <<EOF
#!/bin/bash
if [ "\${1:-}" = "/proc/asound/cards" ] || [[ "\${1:-}" == /sys/* ]]; then
	/bin/cat "${root}\$1"
else
	/bin/cat "\$@"
fi
EOF
	chmod +x "${bin}/uname" "${bin}/readlink" "${bin}/cat"
	echo "${root}"
}

make_rewriting_ssh() {
	local root="$1"
	local ssh_log="$2"
	cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
printf 'ARGS: %s\n' "\$*" >> "${ssh_log}"
while [ \$# -gt 0 ]; do
	case "\$1" in
	-p|-i|-o) shift 2 ;;
	*) shift ;;
	esac
done
SCRIPT=\$(cat)
SCRIPT=\${SCRIPT//\/sys\/bus\/i2c/${root}\/sys\/bus\/i2c}
SCRIPT=\${SCRIPT//\/sys\/kernel\/debug/${root}\/sys\/kernel\/debug}
SCRIPT=\${SCRIPT//\/proc\/asound/${root}\/proc\/asound}
PATH="${root}/bin:\${PATH}" bash -s <<< "\${SCRIPT}"
EOF
	chmod +x "${FAKE_SSH}"
}

# 4. Positive case: both amps bound -> AMP_RESULT=PASS + AMP_PASS, preserves known_hosts
R1=$(setup_fake_remote "pos")
cat > "${R1}/bin/sudo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-n" ]; then shift; fi
case "${1:-}" in
true) exit 0 ;;
dmesg)
	cat <<'KMSG'
[    0.420000] cs35l41 3-0040: Cirrus Logic CS35L41 (35a40), Revision: A0
[    0.540000] cs35l41 3-0041: Subsystem ID not found
[    0.550000] cs35l41 3-0041: Cirrus Logic CS35L41 (35a40), Revision: A0
KMSG
	;;
test) shift; /usr/bin/test "$@" ;;
cat) shift; /bin/cat "$@" ;;
*) exit 1 ;;
esac
EOF
chmod +x "${R1}/bin/sudo"
make_rewriting_ssh "${R1}" "${R1}/ssh.args"

KH_FILE="${TMPDIR_ROOT}/known_hosts"
printf '10.0.0.2 ssh-ed25519 AAAATESTKEY\n' > "${KH_FILE}"
POS_LOG="${TMPDIR_ROOT}/pos.log"
POS_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --known-hosts "${KH_FILE}" --log "${POS_LOG}" rescue@10.0.0.2)
grep -q '^AMP_PASS reason=both_amps_bound_cs35l41 ' <<< "${POS_OUT}" || fail "expected AMP_PASS: ${POS_OUT}"
grep -q '^AMP_RESULT=PASS reason=both_amps_bound_cs35l41 devs=3-0040:cs35l41,3-0041:cs35l41$' "${POS_LOG}" || fail "missing AMP_RESULT=PASS in log"
grep -q '0000: 00035a40' "${POS_LOG}" || fail "missing regmap registers dump"
grep -q 'StrictHostKeyChecking=accept-new' "${R1}/ssh.args" || fail "missing accept-new option"
grep -q 'AAAATESTKEY' "${KH_FILE}" || fail "known_hosts modified"
ok "positive read-only run emits AMP_RESULT=PASS, reads registers/dmesg, and preserves known_hosts"

# 5. Unreadable / absent debugfs regmap tolerates failure cleanly -> AMP_PASS
R2=$(setup_fake_remote "unreadable-debugfs")
rm -rf "${R2}/sys/kernel/debug/regmap"
cat > "${R2}/bin/sudo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-n" ]; then shift; fi
case "${1:-}" in
true) exit 0 ;;
dmesg) echo "[    0.420000] cs35l41 3-0040: Cirrus Logic CS35L41 (35a40), Revision: A0" ;;
test|cat) echo "Permission denied" >&2; exit 1 ;;
*) exit 1 ;;
esac
EOF
chmod +x "${R2}/bin/sudo"
make_rewriting_ssh "${R2}" "${R2}/ssh.args"

DBG_LOG="${TMPDIR_ROOT}/dbg.log"
DBG_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${DBG_LOG}" rescue@10.0.0.2)
grep -q '^AMP_PASS ' <<< "${DBG_OUT}" || fail "unreadable debugfs should still pass: ${DBG_OUT}"
grep -q 'absent_or_unreadable' "${DBG_LOG}" || fail "missing absent_or_unreadable marker in log"
ok "unreadable/absent debugfs regmap tolerated cleanly under set -euo pipefail"

# 6. Negative control: 3-0041 unbound -> AMP_FAIL stage=verify reason=amp_not_bound
R3=$(setup_fake_remote "unbound")
rm -f "${R3}/sys/bus/i2c/devices/3-0041/driver"
cp "${R1}/bin/sudo" "${R3}/bin/sudo"
make_rewriting_ssh "${R3}" "${R3}/ssh.args"

UNB_LOG="${TMPDIR_ROOT}/unbound.log"
UNB_OUT=""
if UNB_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${UNB_LOG}" rescue@10.0.0.2 2>&1); then
	fail "expected unbound 3-0041 to fail"
fi
grep -q '^AMP_RESULT=FAIL stage=verify reason=amp_not_bound ' "${UNB_LOG}" || fail "missing AMP_RESULT=FAIL in log"
grep -q 'AMP_FAIL stage=verify reason=amp_not_bound ' <<< "${UNB_OUT}" || fail "missing AMP_FAIL stage=verify on output: ${UNB_OUT}"
ok "unbound speaker amp fails closed with AMP_RESULT=FAIL and AMP_FAIL stage=verify"

# 7. Failing remote dmesg stage & SSH failure -> AMP_FAIL
R4=$(setup_fake_remote "dmesg-fail")
cat > "${R4}/bin/sudo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-n" ]; then shift; fi
case "${1:-}" in
true) exit 0 ;;
dmesg) echo "dmesg: Operation not permitted" >&2; exit 1 ;;
*) exit 1 ;;
esac
EOF
chmod +x "${R4}/bin/sudo"
make_rewriting_ssh "${R4}" "${R4}/ssh.args"

DMFAIL_LOG="${TMPDIR_ROOT}/dmfail.log"
DMFAIL_OUT=""
if DMFAIL_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${DMFAIL_LOG}" rescue@10.0.0.2 2>&1); then
	fail "expected failing dmesg to fail"
fi
grep -q 'AMP_ERR stage=dmesg_cs35l41' "${DMFAIL_LOG}" || fail "missing AMP_ERR stage=dmesg_cs35l41 in log"
grep -q 'AMP_FAIL stage=dmesg_cs35l41' <<< "${DMFAIL_OUT}" || fail "missing AMP_FAIL stage=dmesg_cs35l41 on output"

cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
echo "ssh: connect to host 10.0.0.2 port 22: Connection timed out" >&2
exit 255
EOF
chmod +x "${FAKE_SSH}"
SSHFAIL_OUT=""
if SSHFAIL_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/sshfail.log" rescue@10.0.0.2 2>&1); then
	fail "expected SSH rc=255 failure to exit 1"
fi
grep -q 'AMP_FAIL stage=remote_exec rc=255 ' <<< "${SSHFAIL_OUT}" || fail "missing SSH rc=255 fail: ${SSHFAIL_OUT}"
ok "failing remote stage and SSH failure exit non-zero with AMP_FAIL"

# 8. Missing, truncated, malformed, and duplicate remote terminal markers -> AMP_FAIL stage=result_marker
for kind in missing truncated malformed duplicate; do
	cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
cat >/dev/null
case "${kind}" in
missing)
	echo "META: kernel=7.3.0-p3s-rescue"
	;;
truncated)
	echo "META: kernel=7.3.0-p3s-rescue"
	echo "AMP_DEV 3-0040: name=cs35l40 driver=cs35l41"
	;;
malformed)
	echo "AMP_RESULT=PASS"
	;;
duplicate)
	echo "AMP_RESULT=FAIL stage=verify reason=amp_not_bound"
	echo "AMP_RESULT=PASS reason=both_amps_bound_cs35l41 devs=3-0040:cs35l41,3-0041:cs35l41"
	;;
esac
EOF
	chmod +x "${FAKE_SSH}"
	MK_OUT=""
	if MK_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/mk-${kind}.log" rescue@10.0.0.2 2>&1); then
		fail "expected ${kind} remote output/marker to fail non-zero"
	fi
	grep -q 'AMP_FAIL stage=result_marker ' <<< "${MK_OUT}" || fail "expected stage=result_marker for ${kind}: ${MK_OUT}"
done
ok "missing, truncated, malformed, and duplicate remote output/markers fail closed (AMP_FAIL)"

echo "ALL_TESTS_PASSED (${PASS})"
