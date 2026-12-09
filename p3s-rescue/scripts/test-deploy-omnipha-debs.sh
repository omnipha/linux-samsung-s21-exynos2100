#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/deploy-omnipha-debs.sh.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/deploy-omnipha-debs.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-deploy-debs.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

bash -n "${TARGET}"

DEBS_DIR="${TMPDIR_ROOT}/debs"
mkdir -p "${DEBS_DIR}"
for p in keel rudder rudder-common deck deck-common deck-mobile-tweaks deck-plugins; do
    touch "${DEBS_DIR}/${p}_0.59.0-1_arm64.deb"
done

MOCK_DPKG_DEB="${TMPDIR_ROOT}/mock-dpkg-deb"
cat > "${MOCK_DPKG_DEB}" <<'EOF'
#!/bin/bash
[ "$1" = "-I" ] && [ -r "$2" ] && exit 0
exit 1
EOF
chmod +x "${MOCK_DPKG_DEB}"

# 1. Dry-run succeeds when all required debs are valid
DRY_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run)
grep -q 'DRY-RUN packages:.*keel_0.59.0-1_arm64.deb.*deck_0.59.0-1_arm64.deb' <<< "${DRY_OUT}" || fail "dry-run missing debs"
ok "dry-run validates required debs"

# 2. Missing required package fails cleanly
rm -f "${DEBS_DIR}/rudder_0.59.0-1_arm64.deb"
if MISS_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run 2>&1); then
    fail "expected missing deb failure"
fi
grep -q "missing or unreadable required .deb for 'rudder'" <<< "${MISS_OUT}" || fail "missing expected error: ${MISS_OUT}"
ok "missing required deb rejected before SSH"
touch "${DEBS_DIR}/rudder_0.59.0-1_arm64.deb"

# 3. Verify failure arms and executes automatic rollback (tar stream + apt-get rollback)
SSH_LOG="${TMPDIR_ROOT}/ssh.log"
MOCK_SSH_FAIL="${TMPDIR_ROOT}/ssh-fail"
cat > "${MOCK_SSH_FAIL}" <<EOF
#!/bin/bash
set -euo pipefail
cmd="\${@: -1}"
echo "\${cmd}" >> "${SSH_LOG}"
if grep -q "tar -C '/tmp/omnipha-debs-" <<< "\${cmd}"; then
    cat >/dev/null
    exit 0
fi
if grep -q "tee /usr/local/bin/p3s-phosh-session" <<< "\${cmd}"; then
    cat >/dev/null
    exit 0
fi
if grep -q "WAIT='1'" <<< "\${cmd}"; then
    cat >/dev/null
    if grep -q "ROLLBACK_OK" <<< "\$(cat /dev/null 2>/dev/null || true)"; then
        exit 0
    fi
    # First WAIT is verification (fail), second is rollback verify (succeed)
    COUNT_FILE="${TMPDIR_ROOT}/wait_count"
    n=0
    [ -f "\${COUNT_FILE}" ] && n=\$(cat "\${COUNT_FILE}")
    n=\$((n + 1))
    echo "\${n}" > "\${COUNT_FILE}"
    if [ "\${n}" -eq 1 ]; then
        exit 1
    fi
    echo "ROLLBACK_OK phoc_pid=111 phosh_pid=222"
    exit 0
fi
if grep -qE '^bash -s$' <<< "\${cmd}"; then
    cat >> "${SSH_LOG}"
elif grep -qE '^WAIT=' <<< "\${cmd}" || grep -qE '(tar -C|tee /usr/local/bin/p3s-phosh-session)' <<< "\${cmd}"; then
    cat >/dev/null
fi
exit 0
EOF
chmod +x "${MOCK_SSH_FAIL}"

if P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_FAIL}" P3S_DEPLOY_WAIT_SECS=1 \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --host 10.0.0.2 >/dev/null 2>&1; then
    fail "expected deploy to fail when verification fails"
fi
grep -q 'phoc phosh phosh-common phosh-mobile-tweaks squeekboard' "${SSH_LOG}" || fail "rollback packages not installed"
ok "verification failure triggers stock Debian rollback"

# 4. --rollback dry-run and known_hosts preservation
KH="${TMPDIR_ROOT}/kh"
printf '10.0.0.2 ssh-ed25519 AAAA\n' > "${KH}"
RB_DRY=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" "${TARGET}" --known-hosts "${KH}" --rollback --dry-run)
grep -q 'DRY-RUN rollback' <<< "${RB_DRY}" || fail "missing rollback dry-run"
grep -q '10.0.0.2 ssh-ed25519 AAAA' "${KH}" || fail "known_hosts was modified!"
ok "rollback dry-run and known_hosts preservation passed"

echo "ALL_TESTS_PASSED (${PASS})"
