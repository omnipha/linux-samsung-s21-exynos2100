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

# 1. Static checks
bash -n "${TARGET}"
if grep -Eq '^[^#]*\bpgrep\b' "${TARGET}"; then
    fail "deploy-omnipha-debs.sh must not use pgrep"
fi
grep -q 'Conflicts/Provides/Replaces resolution to apt' "${TARGET}" \
    || fail "missing explicit apt resolution comment"
ok "static syntax, no pgrep, and apt resolution comment passed"

# Setup fake debs & mock dpkg-deb
DEBS_DIR="${TMPDIR_ROOT}/debs"
mkdir -p "${DEBS_DIR}"
for p in keel rudder rudder-common deck deck-common deck-mobile-tweaks deck-plugins; do
    printf 'deb-%s\n' "${p}" > "${DEBS_DIR}/${p}_0.59.0-1_arm64.deb"
done
printf 'unlisted-extra\n' > "${DEBS_DIR}/Packages.gz"
(cd "${DEBS_DIR}" && sha256sum *.deb > SHA256SUMS)

MOCK_DPKG_DEB="${TMPDIR_ROOT}/mock-dpkg-deb"
cat > "${MOCK_DPKG_DEB}" <<'EOF'
#!/bin/bash
[ "$1" = "-I" ] && [ -r "$2" ] && exit 0
exit 1
EOF
chmod +x "${MOCK_DPKG_DEB}"

# 2. --dry-run (both install and --rollback): zero SSH, zero sudo, no secrets, ignores extra unlisted files
FORBID_BIN="${TMPDIR_ROOT}/forbid-bin"
mkdir -p "${FORBID_BIN}"
for cmd in ssh sudo; do
    cat > "${FORBID_BIN}/${cmd}" <<EOF
#!/bin/bash
echo "FORBIDDEN_${cmd^^}_CALLED" >&2
exit 99
EOF
    chmod +x "${FORBID_BIN}/${cmd}"
done

DRY_OUT=$(PATH="${FORBID_BIN}:${PATH}" P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run)
grep -q 'DRY-RUN packages:.*keel_0.59.0-1_arm64.deb.*deck_0.59.0-1_arm64.deb' <<< "${DRY_OUT}" || fail "dry-run missing debs"
! grep -qiE '(BEGIN .*PRIVATE KEY|psk=|wpa_passphrase)' <<< "${DRY_OUT}" || fail "dry-run printed secret-like text"

RB_DRY=$(PATH="${FORBID_BIN}:${PATH}" P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    "${TARGET}" --rollback --dry-run)
grep -q 'DRY-RUN rollback' <<< "${RB_DRY}" || fail "missing rollback dry-run"
ok "dry-run checks pass with SHA256SUMS + extra unlisted file, zero ssh/sudo, no secrets"

# 3. SHA256SUMS fail-closed checks + missing required deb
# 3a. Hash mismatch fails closed before SSH
printf 'tampered\n' > "${DEBS_DIR}/keel_0.59.0-1_arm64.deb"
if MISMATCH_OUT=$(P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run 2>&1); then
    fail "expected SHA256 mismatch to fail"
fi
grep -q 'SHA256 mismatch for keel_0.59.0-1_arm64.deb' <<< "${MISMATCH_OUT}" || fail "wrong mismatch msg: ${MISMATCH_OUT}"
printf 'deb-keel\n' > "${DEBS_DIR}/keel_0.59.0-1_arm64.deb"

# 3b. Listed-but-missing fails closed before SSH (even for an optional listed file)
printf '%s  missing-extra.deb\n' "0000000000000000000000000000000000000000000000000000000000000000" >> "${DEBS_DIR}/SHA256SUMS"
if LBM_OUT=$(P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run 2>&1); then
    fail "expected listed-but-missing to fail"
fi
grep -q 'SHA256SUMS lists missing or unreadable file: missing-extra.deb' <<< "${LBM_OUT}" || fail "wrong lbm msg: ${LBM_OUT}"
(cd "${DEBS_DIR}" && sha256sum *.deb > SHA256SUMS)

# 3c. Missing required deb fails cleanly
rm -f "${DEBS_DIR}/rudder_0.59.0-1_arm64.deb"
if MISS_OUT=$(P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run 2>&1); then
    fail "expected missing deb failure"
fi
grep -q "missing or unreadable required .deb for 'rudder'" <<< "${MISS_OUT}" || fail "missing deb msg: ${MISS_OUT}"
printf 'deb-rudder\n' > "${DEBS_DIR}/rudder_0.59.0-1_arm64.deb"

# 3d. Selected package omitted from SHA256SUMS fails closed before SSH (extra unlisted files still ignored)
(cd "${DEBS_DIR}" && sha256sum keel_*.deb rudder_*.deb deck*.deb > SHA256SUMS)
if UNLISTED_SEL_OUT=$(PATH="${FORBID_BIN}:${PATH}" P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run 2>&1); then
    fail "expected selected package missing from SHA256SUMS to fail closed"
fi
grep -q 'selected package not listed in .*/SHA256SUMS: rudder-common_0.59.0-1_arm64.deb' <<< "${UNLISTED_SEL_OUT}" \
    || fail "wrong unlisted-selected msg: ${UNLISTED_SEL_OUT}"
(cd "${DEBS_DIR}" && sha256sum *.deb > SHA256SUMS)
ok "SHA256SUMS mismatch, listed-but-missing, missing deb, and unlisted selected deb all fail closed before SSH"

# 4. Device low free space (< 300 MiB) aborts in preflight BEFORE rollback or apt mutation
LOW_LOG="${TMPDIR_ROOT}/low.log"
MOCK_SSH_LOW="${TMPDIR_ROOT}/ssh-low"
cat > "${MOCK_SSH_LOW}" <<EOF
#!/bin/bash
set -euo pipefail
cmd="\${@: -1}"
echo "\${cmd}" >> "${LOW_LOG}"
if grep -q "MIN_FREE_MIB=" <<< "\${cmd}"; then
    cat >/dev/null
    echo "ERROR: insufficient free space on /: 250 MiB < 300 MiB required" >&2
    exit 1
fi
echo "UNEXPECTED_AFTER_PREFLIGHT: \${cmd}" >&2
exit 9
EOF
chmod +x "${MOCK_SSH_LOW}"

if LOW_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_LOW}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --host 10.0.0.2 2>&1); then
    fail "expected low free space failure"
fi
grep -q 'insufficient free space' <<< "${LOW_OUT}" || fail "missing low-space error: ${LOW_OUT}"
[ "$(wc -l < "${LOW_LOG}")" -eq 1 ] || fail "preflight failure should not run further SSH steps (lines=$(wc -l < "${LOW_LOG}"))"
ok "low free space (<300 MiB) fails in preflight without triggering rollback or streaming"

# 5. Live /proc/<pid>/exe scanning (handles long >15-char exe names cleanly), rollback ordering & failure paths
# Build fake executables and /proc trees with real symlinks so readlink -f runs verbatim!
FAKE_BINS="${TMPDIR_ROOT}/fake-usr"
mkdir -p "${FAKE_BINS}"
for b in keel-long-binary deck-over-15-chars-exe rudder-long-binary phoc-stock phosh-stock; do
    printf '#!/bin/sh\nsleep 1\n' > "${FAKE_BINS}/${b}"
    chmod +x "${FAKE_BINS}/${b}"
done

PROC_OMNI="${TMPDIR_ROOT}/proc-omni"
mkdir -p "${PROC_OMNI}/101" "${PROC_OMNI}/102" "${PROC_OMNI}/103"
ln -s "${FAKE_BINS}/keel-long-binary" "${PROC_OMNI}/101/exe"
ln -s "${FAKE_BINS}/deck-over-15-chars-exe" "${PROC_OMNI}/102/exe"
printf '%s\0--unlocked\0' "${FAKE_BINS}/deck-over-15-chars-exe" > "${PROC_OMNI}/102/cmdline"
ln -s "${FAKE_BINS}/rudder-long-binary" "${PROC_OMNI}/103/exe"

PROC_MISSING_UNLOCK="${TMPDIR_ROOT}/proc-no-unlock"
cp -a "${PROC_OMNI}" "${PROC_MISSING_UNLOCK}"
printf '%s\0' "${FAKE_BINS}/deck-over-15-chars-exe" > "${PROC_MISSING_UNLOCK}/102/cmdline"

PROC_STOCK="${TMPDIR_ROOT}/proc-stock"
mkdir -p "${PROC_STOCK}/201" "${PROC_STOCK}/202"
ln -s "${FAKE_BINS}/phoc-stock" "${PROC_STOCK}/201/exe"
ln -s "${FAKE_BINS}/phosh-stock" "${PROC_STOCK}/202/exe"

PROC_EMPTY="${TMPDIR_ROOT}/proc-empty"
mkdir -p "${PROC_EMPTY}"

# 5a. Deploy failure (missing --unlocked) triggers rollback in exact order, restoring p3s-phosh-session
#     and removing /etc/p3s-use-omnipha + deck 10-p3s-unlocked.conf BEFORE systemctl restart greetd.
EVENTS_LOG="${TMPDIR_ROOT}/events.log"
BUSCTL_LOG="${TMPDIR_ROOT}/busctl.log"
REMOTE_STUB_BIN="${TMPDIR_ROOT}/remote-bin"
mkdir -p "${REMOTE_STUB_BIN}"
cat > "${REMOTE_STUB_BIN}/busctl" <<EOF
#!/bin/sh
echo "\$*" >> "${BUSCTL_LOG}"
case " \$* " in
    *" get-name-owner "*)
        echo "Unknown command verb get-name-owner" >&2
        exit 1
        ;;
esac
if [ "\$*" = "--user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s sm.puri.OSK0" ]; then
    if [ "\${P3S_TEST_EMPTY_OSK:-0}" = "1" ]; then
        echo 's ""'
    else
        echo 's ":1.232"'
    fi
    exit 0
fi
exit 1
EOF
cat > "${REMOTE_STUB_BIN}/id" <<'EOF'
#!/bin/sh
echo "1000"
EOF
cat > "${REMOTE_STUB_BIN}/find" <<EOF
#!/bin/sh
echo "/run/user/1000/wayland-0"
EOF
chmod +x "${REMOTE_STUB_BIN}/busctl" "${REMOTE_STUB_BIN}/id" "${REMOTE_STUB_BIN}/find"

MOCK_SSH_RB="${TMPDIR_ROOT}/ssh-rb"
cat > "${MOCK_SSH_RB}" <<EOF
#!/bin/bash
set -euo pipefail
cmd="\${@: -1}"
if grep -q "MIN_FREE_MIB=" <<< "\${cmd}"; then
    script=\$(cat)
    grep -q 'apt-get install -d -y --reinstall --no-install-recommends' <<< "\${script}" || { echo "MISSING_PRECACHE" >&2; exit 9; }
    echo "PREFLIGHT_PRECACHE" >> "${EVENTS_LOG}"
    exit 0
fi
if grep -q "tar -C '/tmp/omnipha-debs-" <<< "\${cmd}"; then
    cat >/dev/null
    echo "STREAM_DEBS" >> "${EVENTS_LOG}"
    exit 0
fi
if grep -q "DEBIAN_FRONTEND=noninteractive apt-get install" <<< "\${cmd}"; then
    echo "INSTALL_OMNIPHA_DEBS" >> "${EVENTS_LOG}"
    exit 0
fi
if grep -q "tee /usr/local/bin/p3s-phosh-session" <<< "\${cmd}"; then
    cat >/dev/null
    echo "SYNC_SESSION" >> "${EVENTS_LOG}"
    exit 0
fi
if grep -q "systemctl restart greetd.service" <<< "\${cmd}"; then
    echo "RESTART_GREETD" >> "${EVENTS_LOG}"
    exit 0
fi
if grep -q "EXPECTED_KEEL=" <<< "\${cmd}"; then
    # Run the real embedded remote verify script against PROC_MISSING_UNLOCK
    echo "VERIFY_OMNIPHA" >> "${EVENTS_LOG}"
    PATH="${REMOTE_STUB_BIN}:\${PATH}" eval "\${cmd%%bash -s}" bash -s <<< "\$(cat)"
    exit \$?
fi
if grep -q "EXPECTED_PHOC=" <<< "\${cmd}"; then
    echo "VERIFY_ROLLBACK" >> "${EVENTS_LOG}"
    PATH="${REMOTE_STUB_BIN}:\${PATH}" eval "\${cmd%%bash -s}" bash -s <<< "\$(cat)"
    exit \$?
fi
if grep -qE '^bash -s$' <<< "\${cmd}"; then
    script=\$(cat)
    # Record rollback steps in order for strict ordering assertion
    if grep -q 'apt-get install -y --reinstall' <<< "\${script}"; then
        if [ "\${P3S_MOCK_RB_APT_FAIL:-0}" = "1" ]; then
            echo "RB_APT_FAIL" >> "${EVENTS_LOG}"
            echo "E: Failed to reinstall stock Debian packages" >&2
            exit 100
        fi
        echo "RB_REINSTALL_DEBIAN" >> "${EVENTS_LOG}"
        grep -q 'dpkg --purge' <<< "\${script}" && echo "RB_PURGE_OMNIPHA" >> "${EVENTS_LOG}"
        grep -q 'rm -f /etc/p3s-use-omnipha' <<< "\${script}" && echo "RB_RM_FLAG" >> "${EVENTS_LOG}"
        grep -q '10-p3s-unlocked.conf' <<< "\${script}" && echo "RB_RM_DECK_DROPIN" >> "${EVENTS_LOG}"
    fi
    exit 0
fi
exit 0
EOF
chmod +x "${MOCK_SSH_RB}"

if P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_EXPECTED_PHOC_EXE="${FAKE_BINS}/phoc-stock" \
    P3S_EXPECTED_PHOSH_EXE="${FAKE_BINS}/phosh-stock" \
    P3S_PROC_DIR="${PROC_MISSING_UNLOCK}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --host 10.0.0.2 >/dev/null 2>&1; then
    fail "expected missing --unlocked in /proc/cmdline to fail and trigger rollback"
fi
# Check exact rollback ordering: reinstall+purge+rm_flag+rm_dropin -> SYNC_SESSION -> RESTART_GREETD -> VERIFY_ROLLBACK
ORDER=$(paste -sd',' "${EVENTS_LOG}")
[[ "${ORDER}" == *"PREFLIGHT_PRECACHE,STREAM_DEBS,INSTALL_OMNIPHA_DEBS,SYNC_SESSION,RESTART_GREETD,VERIFY_OMNIPHA,RB_REINSTALL_DEBIAN,RB_PURGE_OMNIPHA,RB_RM_FLAG,RB_RM_DECK_DROPIN,SYNC_SESSION,RESTART_GREETD,VERIFY_ROLLBACK"* ]] \
    || fail "unexpected step/rollback order: ${ORDER}"
ok "missing --unlocked detected via /proc/<pid>/exe scan and ordered rollback executed cleanly"

# 5b. Positive deploy verify succeeds with >15-char exe name, --unlocked, and GetNameOwner busctl call
KH="${TMPDIR_ROOT}/kh"
printf '10.0.0.2 ssh-ed25519 AAAA\n' > "${KH}"
: > "${EVENTS_LOG}"
: > "${BUSCTL_LOG}"
DEP_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --known-hosts "${KH}" --host 10.0.0.2)
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${DEP_OUT}" || fail "expected DEPLOY_PASS: ${DEP_OUT}"
grep -q 'VERIFY_OK .*osk=:1.232' <<< "${DEP_OUT}" || fail "expected osk=:1.232 from GetNameOwner: ${DEP_OUT}"
grep -qxF -- '--user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s sm.puri.OSK0' "${BUSCTL_LOG}" \
    || fail "busctl not invoked with GetNameOwner: $(cat "${BUSCTL_LOG}")"
grep -q '10.0.0.2 ssh-ed25519 AAAA' "${KH}" || fail "known_hosts modified"
ok "positive deploy succeeds with GetNameOwner busctl call and >15-char exe scan"

# 5b-neg. Empty busctl GetNameOwner owner fails verification and triggers rollback
: > "${EVENTS_LOG}"
if P3S_TEST_EMPTY_OSK=1 P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_EXPECTED_PHOC_EXE="${FAKE_BINS}/phoc-stock" \
    P3S_EXPECTED_PHOSH_EXE="${FAKE_BINS}/phosh-stock" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --host 10.0.0.2 >/dev/null 2>&1; then
    fail "expected empty OSK owner to fail verification"
fi
grep -q 'VERIFY_ROLLBACK' "${EVENTS_LOG}" || fail "expected rollback when OSK owner empty"
ok "empty OSK owner rejected cleanly and triggered rollback"

# 5c. Rollback verify uses /proc/<pid>/exe scan: fails non-zero (never PASS) when stock phoc/phosh absent
if RB_FAIL_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_EXPECTED_PHOC_EXE="${FAKE_BINS}/phoc-stock" \
    P3S_EXPECTED_PHOSH_EXE="${FAKE_BINS}/phosh-stock" \
    P3S_PROC_DIR="${PROC_EMPTY}" \
    "${TARGET}" --rollback --host 10.0.0.2 2>&1); then
    fail "expected rollback to fail non-zero when stock phoc/phosh missing"
fi
if grep -q 'PASS' <<< "${RB_FAIL_OUT}"; then
    fail "failed rollback must never print PASS: ${RB_FAIL_OUT}"
fi
ok "rollback failure exits non-zero without printing PASS"

# 5d. Rollback verify succeeds when stock phoc + phosh exist in /proc/<pid>/exe
RB_OK_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_EXPECTED_PHOC_EXE="${FAKE_BINS}/phoc-stock" \
    P3S_EXPECTED_PHOSH_EXE="${FAKE_BINS}/phosh-stock" \
    P3S_PROC_DIR="${PROC_STOCK}" \
    "${TARGET}" --rollback --host 10.0.0.2)
grep -q 'OMNIPHA_DEBS_ROLLBACK_PASS' <<< "${RB_OK_OUT}" || fail "expected rollback PASS: ${RB_OK_OUT}"
ok "rollback succeeds with /proc/<pid>/exe scan for stock phoc + phosh"

# 5e. Automatic rollback stops strictly on intermediate apt failure (errexit preserved, no greetd restart/ROLLBACK_OK/PASS)
: > "${EVENTS_LOG}"
if RB_APT_FAIL_OUT=$(P3S_MOCK_RB_APT_FAIL=1 P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_EXPECTED_PHOC_EXE="${FAKE_BINS}/phoc-stock" \
    P3S_EXPECTED_PHOSH_EXE="${FAKE_BINS}/phosh-stock" \
    P3S_PROC_DIR="${PROC_MISSING_UNLOCK}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --host 10.0.0.2 2>&1); then
    fail "expected automatic rollback apt failure to exit non-zero"
fi
if grep -qE '(ROLLBACK_OK|PASS)' <<< "${RB_APT_FAIL_OUT}"; then
    fail "failed automatic rollback must never print ROLLBACK_OK or PASS: ${RB_APT_FAIL_OUT}"
fi
RB_ORDER=$(paste -sd',' "${EVENTS_LOG}")
if [[ "${RB_ORDER}" != *"VERIFY_OMNIPHA,RB_APT_FAIL" ]]; then
    fail "rollback did not abort immediately at RB_APT_FAIL (events=${RB_ORDER})"
fi
ok "automatic rollback preserves errexit, stops at failed apt reinstall, and never prints ROLLBACK_OK/PASS"

echo "ALL_TESTS_PASSED (${PASS})"
