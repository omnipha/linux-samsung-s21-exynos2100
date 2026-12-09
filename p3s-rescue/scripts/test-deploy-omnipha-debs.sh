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
grep -q 'keel- rudder- rudder-common- deck- deck-common- deck-mobile-tweaks- deck-plugins-' "${TARGET}" \
    || fail "missing explicit omnipha package removals in rollback apt transaction"
ok "static syntax, no pgrep, apt resolution comment, and rollback removal list passed"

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
grep -q 'verify_wait=45s' <<< "${DRY_OUT}" || fail "dry-run missing default verify_wait=45s: ${DRY_OUT}"
grep -q "DRY-RUN accept: enabled settle=30s out_dir=${DEBS_DIR}/accept-" <<< "${DRY_OUT}" || fail "dry-run missing accept line: ${DRY_OUT}"
DRY_NOACC=$(PATH="${FORBID_BIN}:${PATH}" P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --no-accept --dry-run)
grep -q 'DRY-RUN accept: disabled (--no-accept)' <<< "${DRY_NOACC}" || fail "dry-run missing --no-accept line: ${DRY_NOACC}"
DRY_WAIT_OUT=$(PATH="${FORBID_BIN}:${PATH}" P3S_SSH_CMD="${FORBID_BIN}/ssh" P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" \
    P3S_VERIFY_WAIT=60 "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run)
grep -q 'verify_wait=60s' <<< "${DRY_WAIT_OUT}" || fail "dry-run did not honor P3S_VERIFY_WAIT=60: ${DRY_WAIT_OUT}"
if P3S_VERIFY_WAIT=bad "${TARGET}" --debs-dir "${DEBS_DIR}" --dry-run >/dev/null 2>&1; then
    fail "expected invalid P3S_VERIFY_WAIT=bad to fail"
fi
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
DCONF_LOG="${TMPDIR_ROOT}/dconf.log"
REMOTE_STUB_BIN="${TMPDIR_ROOT}/remote-bin"
NO_DCONF_BIN="${TMPDIR_ROOT}/no-dconf-bin"
TEST_RT_DIR="${TMPDIR_ROOT}/rt-1000"
mkdir -p "${REMOTE_STUB_BIN}" "${NO_DCONF_BIN}" "${TEST_RT_DIR}"
python3 - "${TEST_RT_DIR}/bus" <<'PYEOF'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
PYEOF
cat > "${REMOTE_STUB_BIN}/dconf" <<EOF
#!/bin/sh
printf '%s|%s|%s\n' "\${XDG_RUNTIME_DIR:-}" "\${DBUS_SESSION_BUS_ADDRESS:-}" "\$*" >> "${DCONF_LOG}"
if [ "\${P3S_TEST_DCONF_FAIL:-0}" = "1" ]; then
    echo "mock dconf failure" >&2
    exit 1
fi
exit 0
EOF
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
chmod +x "${REMOTE_STUB_BIN}/busctl" "${REMOTE_STUB_BIN}/id" "${REMOTE_STUB_BIN}/find" "${REMOTE_STUB_BIN}/dconf"
ln -sf "${REMOTE_STUB_BIN}/id" "${NO_DCONF_BIN}/id"
for util in bash env rm grep tr awk sed cat printf; do
    bin_path=$(command -v "${util}" || true)
    [ -n "${bin_path}" ] && ln -sf "${bin_path}" "${NO_DCONF_BIN}/${util}"
done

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
if grep -q "^REMOTE_TMP=.*bash -s$" <<< "\${cmd}"; then
    script=\$(cat)
    grep -q 'apt-get install -d' <<< "\${script}" || { echo "MISSING_DEP_FETCH" >&2; exit 9; }
    grep -q 'apt-get -s' <<< "\${script}" || { echo "MISSING_DEP_SIM" >&2; exit 9; }
    grep -q 'ORIGIN' <<< "\${script}" || { echo "MISSING_ORIGIN_HANDLING" >&2; exit 9; }
    if [ "\${P3S_MOCK_SYMCHECK_FAIL:-0}" = "1" ]; then
        echo "PRECHECK_SYMBOL_FAIL" >> "${EVENTS_LOG}"
        echo "ERROR: PRECHECK_SYMBOL_FAIL: /usr/bin/keel: undefined symbol: wl_resource_post_error_vargs" >&2
        exit 1
    fi
    echo "PRECHECK_SYMBOLS" >> "${EVENTS_LOG}"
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
if grep -q "P3S_OSK_RESET=1" <<< "\${cmd}"; then
    script=\$(cat)
    echo "OSK_USER_RESET" >> "${EVENTS_LOG}"
    if [ "\${P3S_TEST_OSK_SSH_FAIL:-0}" = "1" ]; then
        exit 255
    fi
    if [ "\${P3S_TEST_NO_DCONF:-0}" = "1" ]; then
        PATH="${NO_DCONF_BIN}" eval "\${cmd%%bash -s}" bash -s <<< "\${script}"
    else
        PATH="${REMOTE_STUB_BIN}:\${PATH}" eval "\${cmd%%bash -s}" bash -s <<< "\${script}"
    fi
    exit \$?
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
if grep -q "P3S_ACCEPT_SETTLE=1" <<< "\${cmd}"; then
    echo "ACCEPT_SETTLE" >> "${EVENTS_LOG}"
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
[[ "${ORDER}" == *"PREFLIGHT_PRECACHE,STREAM_DEBS,PRECHECK_SYMBOLS,INSTALL_OMNIPHA_DEBS,SYNC_SESSION,OSK_USER_RESET,RESTART_GREETD,VERIFY_OMNIPHA,RB_REINSTALL_DEBIAN,RB_PURGE_OMNIPHA,RB_RM_FLAG,RB_RM_DECK_DROPIN,SYNC_SESSION,RESTART_GREETD,VERIFY_ROLLBACK"* ]] \
    || fail "unexpected step/rollback order: ${ORDER}"
ok "missing --unlocked detected via /proc/<pid>/exe scan and ordered rollback executed cleanly"

# 5b. Positive deploy verify succeeds with >15-char exe name, --unlocked, GetNameOwner busctl call, single OSK reset, and post-deploy accept PASS
ACCEPT_LOG="${TMPDIR_ROOT}/accept.log"
MOCK_ACCEPT="${TMPDIR_ROOT}/mock-accept"
cat > "${MOCK_ACCEPT}" <<EOF
#!/bin/bash
set -euo pipefail
printf 'ssh=%s|%s\n' "\${P3S_SSH_CMD:-}" "\$*" >> "${ACCEPT_LOG}"
echo "ACCEPT" >> "${EVENTS_LOG}"
if [ "\${P3S_MOCK_ACCEPT_FAIL:-0}" = "1" ]; then
    echo "OMNIPHA_ACCEPT_FAIL target=mock reason=test_forced_fail"
    exit 1
fi
echo "OMNIPHA_ACCEPT_PASS target=mock"
EOF
chmod +x "${MOCK_ACCEPT}"

KH="${TMPDIR_ROOT}/kh"
printf '10.0.0.2 ssh-ed25519 AAAA\n' > "${KH}"
: > "${EVENTS_LOG}"
: > "${BUSCTL_LOG}"
: > "${DCONF_LOG}"
: > "${ACCEPT_LOG}"
DEP_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_ACCEPT_CMD="${MOCK_ACCEPT}" P3S_ACCEPT_SETTLE_SECS=0 \
    P3S_RUNTIME_DIR="${TEST_RT_DIR}" \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --known-hosts "${KH}" --host 10.0.0.2)
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${DEP_OUT}" || fail "expected DEPLOY_PASS: ${DEP_OUT}"
grep -q 'OMNIPHA_DEBS_ACCEPT_PASS' <<< "${DEP_OUT}" || fail "expected ACCEPT_PASS: ${DEP_OUT}"
grep -q 'VERIFY_OK .*osk=:1.232' <<< "${DEP_OUT}" || fail "expected osk=:1.232 from GetNameOwner: ${DEP_OUT}"
grep -q 'OSK_USER_RESET: reset /mobi/phosh/osk/scaling' <<< "${DEP_OUT}" || fail "missing OSK_USER_RESET log: ${DEP_OUT}"
[ "$(wc -l < "${DCONF_LOG}")" -eq 1 ] || fail "expected dconf reset to be issued exactly once, got $(wc -l < "${DCONF_LOG}")"
grep -qxF "${TEST_RT_DIR}|unix:path=${TEST_RT_DIR}/bus|reset /mobi/phosh/osk/scaling" "${DCONF_LOG}" \
    || fail "unexpected dconf call or env: $(cat "${DCONF_LOG}")"
grep -qxF -- '--user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s sm.puri.OSK0' "${BUSCTL_LOG}" \
    || fail "busctl not invoked with GetNameOwner: $(cat "${BUSCTL_LOG}")"
grep -q '10.0.0.2 ssh-ed25519 AAAA' "${KH}" || fail "known_hosts modified"
[ "$(wc -l < "${ACCEPT_LOG}")" -eq 1 ] || fail "expected accept helper called once: $(cat "${ACCEPT_LOG}")"
grep -qF "ssh=${MOCK_SSH_RB}|--host 10.0.0.2 --user rescue --out-dir ${DEBS_DIR}/accept-" "${ACCEPT_LOG}" \
    || fail "accept helper missing target/out_dir: $(cat "${ACCEPT_LOG}")"
grep -qF -- "--known-hosts ${KH}" "${ACCEPT_LOG}" || fail "accept helper missing --known-hosts: $(cat "${ACCEPT_LOG}")"
DEP_ORDER=$(paste -sd',' "${EVENTS_LOG}")
[[ "${DEP_ORDER}" == *",VERIFY_OMNIPHA,ACCEPT" ]] || fail "accept did not run right after VERIFY_OMNIPHA: ${DEP_ORDER}"
ok "positive deploy issues single /mobi/phosh/osk/scaling reset before greetd and passes accept verification"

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

# 5f. Greeter-restart / delayed-start convergence within P3S_VERIFY_WAIT (succeeds after initial empty polls)
PROC_DELAYED="${TMPDIR_ROOT}/proc-delayed"
mkdir -p "${PROC_DELAYED}"
DELAY_STATE="${TMPDIR_ROOT}/delay-polls"
: > "${DELAY_STATE}"
cat > "${REMOTE_STUB_BIN}/sleep" <<EOF
#!/bin/sh
echo tick >> "${DELAY_STATE}"
if [ "\$(wc -l < "${DELAY_STATE}")" -ge 2 ]; then
    cp -a "${PROC_OMNI}/." "${PROC_DELAYED}/"
fi
exit 0
EOF
chmod +x "${REMOTE_STUB_BIN}/sleep"
: > "${EVENTS_LOG}"
DELAY_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_VERIFY_WAIT=6 \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_DELAYED}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --no-accept --host 10.0.0.2)
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${DELAY_OUT}" || fail "delayed greeter-restart deploy failed: ${DELAY_OUT}"
[ "$(wc -l < "${DELAY_STATE}")" -ge 2 ] || fail "expected >=2 delayed polls before success"
rm -f "${REMOTE_STUB_BIN}/sleep"
ok "greeter-restart / delayed session startup converges within P3S_VERIFY_WAIT without false rollback"

# 5g. Timeout captures recent journalctl and dynamic-link diagnostics before rollback runs
cat > "${REMOTE_STUB_BIN}/sudo" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-n" ] && shift
exec "$@"
EOF
cat > "${REMOTE_STUB_BIN}/journalctl" <<'EOF'
#!/bin/sh
echo "greetd[100]: greeter exited without creating a session"
echo "p3s-phosh-session[101]: Omnipha /usr session active (/usr/bin/deck-session)"
EOF
cat > "${REMOTE_STUB_BIN}/ldd" <<'EOF'
#!/bin/sh
echo "undefined symbol: wl_resource_post_error_vargs ($2)"
EOF
chmod +x "${REMOTE_STUB_BIN}/sudo" "${REMOTE_STUB_BIN}/journalctl" "${REMOTE_STUB_BIN}/ldd"
if DIAG_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_VERIFY_WAIT=1 \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_EXPECTED_PHOC_EXE="${FAKE_BINS}/phoc-stock" \
    P3S_EXPECTED_PHOSH_EXE="${FAKE_BINS}/phosh-stock" \
    P3S_PROC_DIR="${PROC_MISSING_UNLOCK}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --host 10.0.0.2 2>&1); then
    fail "expected timeout diagnostic check to fail and roll back"
fi
grep -q 'greeter exited without creating a session' <<< "${DIAG_OUT}" || fail "missing captured journalctl before rollback: ${DIAG_OUT}"
grep -q 'undefined symbol: wl_resource_post_error_vargs' <<< "${DIAG_OUT}" || fail "missing captured ldd diagnostic before rollback: ${DIAG_OUT}"
rm -f "${REMOTE_STUB_BIN}/sudo" "${REMOTE_STUB_BIN}/journalctl" "${REMOTE_STUB_BIN}/ldd"
ok "verification timeout captures journalctl and dynamic-link diagnostics before rollback"

# 5h. Pre-apt symbol/RUNPATH failure aborts cleanly BEFORE apt-get install and WITHOUT triggering rollback
: > "${EVENTS_LOG}"
if SYM_FAIL_OUT=$(P3S_MOCK_SYMCHECK_FAIL=1 P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --host 10.0.0.2 2>&1); then
    fail "expected pre-apt symbol check failure to abort"
fi
grep -q 'PRECHECK_SYMBOL_FAIL' <<< "${SYM_FAIL_OUT}" || fail "missing PRECHECK_SYMBOL_FAIL error: ${SYM_FAIL_OUT}"
SYM_ORDER=$(paste -sd',' "${EVENTS_LOG}")
[ "${SYM_ORDER}" = "PREFLIGHT_PRECACHE,STREAM_DEBS,PRECHECK_SYMBOL_FAIL" ] \
    || fail "pre-apt symbol failure touched apt or rollback unexpectedly: ${SYM_ORDER}"
ok "pre-apt symbol check fails closed before apt-get install and without triggering rollback"

# 5i. Best-effort OSK user reset when dconf is missing, dconf fails, or SSH reset fails: never fails deploy or triggers rollback
: > "${EVENTS_LOG}"
: > "${DCONF_LOG}"
NO_DCONF_OUT=$(P3S_TEST_NO_DCONF=1 P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_RUNTIME_DIR="${TEST_RT_DIR}" \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --no-accept --host 10.0.0.2 2>&1)
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${NO_DCONF_OUT}" || fail "missing dconf broke deploy: ${NO_DCONF_OUT}"
grep -q 'OSK_USER_RESET: skipped (dconf not installed)' <<< "${NO_DCONF_OUT}" || fail "missing dconf skip log: ${NO_DCONF_OUT}"
[ ! -s "${DCONF_LOG}" ] || fail "dconf should not run when missing: $(cat "${DCONF_LOG}")"
if grep -q 'VERIFY_ROLLBACK' "${EVENTS_LOG}"; then fail "missing dconf triggered rollback"; fi

: > "${EVENTS_LOG}"
: > "${DCONF_LOG}"
DCONF_FAIL_OUT=$(P3S_TEST_DCONF_FAIL=1 P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_RUNTIME_DIR="${TEST_RT_DIR}" \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --no-accept --host 10.0.0.2 2>&1)
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${DCONF_FAIL_OUT}" || fail "failed dconf reset broke deploy: ${DCONF_FAIL_OUT}"
[ "$(wc -l < "${DCONF_LOG}")" -eq 1 ] || fail "expected 1 dconf call on failure test, got $(wc -l < "${DCONF_LOG}")"
if grep -q 'VERIFY_ROLLBACK' "${EVENTS_LOG}"; then fail "failed dconf triggered rollback"; fi

: > "${EVENTS_LOG}"
OSK_SSH_FAIL_OUT=$(P3S_TEST_OSK_SSH_FAIL=1 P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --no-accept --host 10.0.0.2 2>&1)
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${OSK_SSH_FAIL_OUT}" || fail "SSH OSK reset failure broke deploy: ${OSK_SSH_FAIL_OUT}"
grep -q 'WARN: per-user OSK scaling reset returned non-zero' <<< "${OSK_SSH_FAIL_OUT}" || fail "missing best-effort warning: ${OSK_SSH_FAIL_OUT}"
if grep -q 'VERIFY_ROLLBACK' "${EVENTS_LOG}"; then fail "SSH OSK reset failure triggered rollback"; fi
ok "missing dconf, failing dconf reset, and SSH reset failure all skip harmlessly without rollback"

# 5j. Integrated post-deploy accept: PASS with --accept-out-dir + settle wait, FAIL without rollback, and --no-accept
CUSTOM_ACC_OUT="${TMPDIR_ROOT}/custom-accept-out"
: > "${EVENTS_LOG}"
: > "${ACCEPT_LOG}"
cat > "${REMOTE_STUB_BIN}/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "${REMOTE_STUB_BIN}/sleep"
ACC_PASS_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_ACCEPT_CMD="${MOCK_ACCEPT}" P3S_ACCEPT_SETTLE_SECS=2 \
    P3S_RUNTIME_DIR="${TEST_RT_DIR}" \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --accept-out-dir "${CUSTOM_ACC_OUT}" --host 10.0.0.2)
grep -q 'SETTLE_OK' <<< "${ACC_PASS_OUT}" || fail "missing SETTLE_OK in settle run: ${ACC_PASS_OUT}"
grep -q "OMNIPHA_DEBS_ACCEPT_PASS out_dir=${CUSTOM_ACC_OUT}" <<< "${ACC_PASS_OUT}" || fail "missing ACCEPT_PASS custom out_dir: ${ACC_PASS_OUT}"
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${ACC_PASS_OUT}" || fail "missing DEPLOY_PASS after accept PASS: ${ACC_PASS_OUT}"
grep -qF -- "--out-dir ${CUSTOM_ACC_OUT}" "${ACCEPT_LOG}" || fail "accept script missed --accept-out-dir: $(cat "${ACCEPT_LOG}")"
rm -f "${REMOTE_STUB_BIN}/sleep"

: > "${EVENTS_LOG}"
: > "${ACCEPT_LOG}"
if ACC_FAIL_OUT=$(P3S_MOCK_ACCEPT_FAIL=1 P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_ACCEPT_CMD="${MOCK_ACCEPT}" P3S_ACCEPT_SETTLE_SECS=0 \
    P3S_RUNTIME_DIR="${TEST_RT_DIR}" \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --accept-out-dir "${CUSTOM_ACC_OUT}" --host 10.0.0.2 2>&1); then
    fail "expected accept failure to cause non-zero exit"
fi
grep -q 'ERROR: post-deploy acceptance FAILED.*keeping verified /usr Omnipha shell without automatic rollback' <<< "${ACC_FAIL_OUT}" \
    || fail "accept failure missing loud non-rollback error: ${ACC_FAIL_OUT}"
if grep -qE '(OMNIPHA_DEBS_DEPLOY_PASS|OMNIPHA_DEBS_ACCEPT_PASS|PASS)' <<< "${ACC_FAIL_OUT}"; then
    fail "accept failure must never print PASS: ${ACC_FAIL_OUT}"
fi
if grep -qE '(VERIFY_ROLLBACK|RB_REINSTALL_DEBIAN|RB_PURGE_OMNIPHA)' "${EVENTS_LOG}"; then
    fail "accept failure must NOT trigger rollback (events=$(cat "${EVENTS_LOG}"))"
fi

: > "${EVENTS_LOG}"
: > "${ACCEPT_LOG}"
NO_ACC_OUT=$(P3S_DPKG_DEB_CMD="${MOCK_DPKG_DEB}" P3S_SSH_CMD="${MOCK_SSH_RB}" P3S_DEPLOY_WAIT_SECS=1 \
    P3S_ACCEPT_CMD="${MOCK_ACCEPT}" P3S_ACCEPT_SETTLE_SECS=0 \
    P3S_RUNTIME_DIR="${TEST_RT_DIR}" \
    P3S_EXPECTED_KEEL_EXE="${FAKE_BINS}/keel-long-binary" \
    P3S_EXPECTED_DECK_EXE="${FAKE_BINS}/deck-over-15-chars-exe" \
    P3S_EXPECTED_RUDDER_EXE="${FAKE_BINS}/rudder-long-binary" \
    P3S_PROC_DIR="${PROC_OMNI}" \
    "${TARGET}" --debs-dir "${DEBS_DIR}" --no-accept --host 10.0.0.2)
grep -q 'Skipping post-deploy acceptance (--no-accept)' <<< "${NO_ACC_OUT}" || fail "missing --no-accept log: ${NO_ACC_OUT}"
grep -q 'OMNIPHA_DEBS_DEPLOY_PASS' <<< "${NO_ACC_OUT}" || fail "--no-accept failed to pass deploy: ${NO_ACC_OUT}"
[ ! -s "${ACCEPT_LOG}" ] || fail "--no-accept unexpectedly invoked accept helper: $(cat "${ACCEPT_LOG}")"
ok "integrated accept PASS, accept FAIL without rollback, and --no-accept cases pass"

if [ -n "${P3S_REAL_TX_ROOT:-}" ]; then
    REAL_ROOT="${P3S_REAL_TX_ROOT}"
    REAL_DEBS="${P3S_REAL_TX_DEBS:-/home/gregor/phone-second-life-data/mb011/build/omnipha-debs}"
    [ -d "${REAL_ROOT}" ] || fail "P3S_REAL_TX_ROOT not found: ${REAL_ROOT}"
    [ "$(id -u)" -eq 0 ] || fail "P3S_REAL_TX_ROOT requires root (run with sudo -n env P3S_REAL_TX_ROOT=...)"

    tx_cleanup() {
        rm -f "${REAL_ROOT}/etc/apt/apt.conf.d/99offline" "${REAL_ROOT}/usr/local/bin/systemctl"
        umount -R "${REAL_ROOT}/dev" 2>/dev/null || true
        umount "${REAL_ROOT}/sys" 2>/dev/null || true
        umount "${REAL_ROOT}/proc" 2>/dev/null || true
    }
    trap 'tx_cleanup; rm -rf "${TMPDIR_ROOT}"' EXIT

    cp -L /etc/resolv.conf "${REAL_ROOT}/etc/resolv.conf"
    mount -t proc proc "${REAL_ROOT}/proc" 2>/dev/null || true
    mount -t sysfs sys "${REAL_ROOT}/sys" 2>/dev/null || true
    mount --bind /dev "${REAL_ROOT}/dev" 2>/dev/null || true
    mount -t devpts devpts "${REAL_ROOT}/dev/pts" 2>/dev/null || true
    mkdir -p "${REAL_ROOT}/opt/tx-stubs" "${REAL_ROOT}/opt/tx-proc" "${REAL_ROOT}/run/user/1000" "${REAL_ROOT}/usr/local/bin"
    : > "${REAL_ROOT}/run/user/1000/wayland-0"
    : > "${REAL_ROOT}/run/user/1000/bus"
    : > "${REAL_ROOT}/tmp/tx-systemctl.log"
    touch "${REAL_ROOT}/etc/p3s-use-omnipha"

    cat > "${REAL_ROOT}/usr/local/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> /tmp/tx-systemctl.log
rm -rf /opt/tx-proc/[0-9]*
if [ -x /usr/bin/keel ] && [ -x /usr/libexec/deck ] && [ -x /usr/bin/rudder ]; then
    mkdir -p /opt/tx-proc/101 /opt/tx-proc/102 /opt/tx-proc/103
    ln -s /usr/bin/keel /opt/tx-proc/101/exe
    ln -s /usr/libexec/deck /opt/tx-proc/102/exe
    printf "/usr/libexec/deck\0--unlocked\0" > /opt/tx-proc/102/cmdline
    ln -s /usr/bin/rudder /opt/tx-proc/103/exe
elif [ -x /usr/bin/phoc ] && [ -x /usr/libexec/phosh ]; then
    mkdir -p /opt/tx-proc/201 /opt/tx-proc/202
    ln -s /usr/bin/phoc /opt/tx-proc/201/exe
    ln -s /usr/libexec/phosh /opt/tx-proc/202/exe
fi
exit 0
EOF
    cat > "${REAL_ROOT}/opt/tx-stubs/busctl" <<'EOF'
#!/bin/sh
if [ "$*" = "--user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s sm.puri.OSK0" ]; then
    [ -L /usr/share/applications/sm.puri.OSK0.desktop ] && [ -e /usr/share/applications/sm.puri.OSK0.desktop ] && { echo 's ":1.232"'; exit 0; }
fi
exit 1
EOF
    cat > "${REAL_ROOT}/opt/tx-stubs/id" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-u" ] && [ $# -eq 1 ] && { echo 1000; exit 0; }
exec /usr/bin/id "$@"
EOF
    chmod 0755 "${REAL_ROOT}/usr/local/bin/systemctl" "${REAL_ROOT}/opt/tx-stubs/busctl" "${REAL_ROOT}/opt/tx-stubs/id"

    REAL_SSH="${TMPDIR_ROOT}/tx-ssh"
    cat > "${REAL_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
cmd="\${@: -1}"
exec chroot "${REAL_ROOT}" /usr/bin/env -i LC_ALL=C.UTF-8 HOME=/root \
    PATH="/opt/tx-stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    /bin/bash -c "\${cmd}"
EOF
    chmod 0755 "${REAL_SSH}"

    # 6a. Real install transaction
    rm -f "${REAL_ROOT}/etc/apt/apt.conf.d/99offline"
    P3S_SSH_CMD="${REAL_SSH}" P3S_PROC_DIR=/opt/tx-proc P3S_DEPLOY_WAIT_SECS=2 \
        "${TARGET}" --debs-dir "${REAL_DEBS}" --no-accept --host tx-chroot --user root >/dev/null
    for pkg in keel rudder rudder-common deck deck-common deck-mobile-tweaks deck-plugins; do
        st=$(chroot "${REAL_ROOT}" dpkg-query -W -f='${db:Status-Abbrev}' "${pkg}" 2>/dev/null || true)
        [ "${st}" = "ii " ] || fail "real-tx install: expected ${pkg} ii, got '${st}'"
    done
    for conflict_pkg in phoc phosh phosh-common phosh-mobile-tweaks; do
        st=$(chroot "${REAL_ROOT}" dpkg-query -W -f='${db:Status-Abbrev}' "${conflict_pkg}" 2>/dev/null || true)
        [ "${st}" != "ii " ] || fail "real-tx install: conflicting ${conflict_pkg} still ii"
    done
    grep -qxF 'ExecStart=/usr/libexec/deck --unlocked' "${REAL_ROOT}/etc/systemd/user/mobi.phosh.Shell.service.d/10-p3s-unlocked.conf" \
        || fail "real-tx install: unlocked drop-in missing deck --unlocked"
    [ ! -e "${REAL_ROOT}/etc/p3s-use-omnipha" ] || fail "real-tx install: /etc/p3s-use-omnipha still present"
    ok "real-tx: apt-get install replaced phoc/phosh with all 7 Omnipha packages + --unlocked drop-in"

    # 6b. Real offline rollback transaction
    printf 'Acquire::http::Proxy "http://127.0.0.1:9";\n' > "${REAL_ROOT}/etc/apt/apt.conf.d/99offline"
    P3S_SSH_CMD="${REAL_SSH}" P3S_PROC_DIR=/opt/tx-proc P3S_DEPLOY_WAIT_SECS=2 \
        "${TARGET}" --debs-dir "${REAL_DEBS}" --host tx-chroot --user root --rollback >/dev/null
    for stock_pkg in phoc phosh phosh-common phosh-mobile-tweaks squeekboard; do
        st=$(chroot "${REAL_ROOT}" dpkg-query -W -f='${db:Status-Abbrev}' "${stock_pkg}" 2>/dev/null || true)
        [ "${st}" = "ii " ] || fail "real-tx rollback: expected ${stock_pkg} ii, got '${st}'"
    done
    for omni_pkg in keel rudder rudder-common deck deck-common deck-mobile-tweaks deck-plugins; do
        if chroot "${REAL_ROOT}" dpkg-query -W "${omni_pkg}" >/dev/null 2>&1; then
            fail "real-tx rollback: ${omni_pkg} not purged"
        fi
    done
    [ ! -e "${REAL_ROOT}/etc/p3s-use-omnipha" ] || fail "real-tx rollback: flag still present"
    [ ! -e "${REAL_ROOT}/etc/systemd/user/mobi.phosh.Shell.service.d/10-p3s-unlocked.conf" ] \
        || fail "real-tx rollback: deck drop-in still present"
    ok "real-tx: offline rollback restored stock Phosh stack and purged all Omnipha packages + drop-in"

    # 6c. Real failed rollback (delete cached phoc*.deb while offline after installing debs) must exit non-zero without PASS/ROLLBACK_OK
    rm -f "${REAL_ROOT}/etc/apt/apt.conf.d/99offline"
    P3S_SSH_CMD="${REAL_SSH}" P3S_PROC_DIR=/opt/tx-proc P3S_DEPLOY_WAIT_SECS=2 \
        "${TARGET}" --debs-dir "${REAL_DEBS}" --no-accept --host tx-chroot --user root >/dev/null
    rm -f "${REAL_ROOT}"/var/cache/apt/archives/phoc_*.deb
    printf 'Acquire::http::Proxy "http://127.0.0.1:9";\n' > "${REAL_ROOT}/etc/apt/apt.conf.d/99offline"
    : > "${REAL_ROOT}/tmp/tx-systemctl.log"
    if REAL_RB_FAIL=$(P3S_SSH_CMD="${REAL_SSH}" P3S_PROC_DIR=/opt/tx-proc P3S_DEPLOY_WAIT_SECS=1 \
        "${TARGET}" --debs-dir "${REAL_DEBS}" --host tx-chroot --user root --rollback 2>&1); then
        fail "real-tx failed rollback unexpectedly exited 0"
    fi
    if grep -qE '(ROLLBACK_OK|PASS)' <<< "${REAL_RB_FAIL}"; then
        fail "real-tx failed rollback must never print ROLLBACK_OK or PASS"
    fi
    [ ! -s "${REAL_ROOT}/tmp/tx-systemctl.log" ] || fail "real-tx failed rollback still called systemctl"
    ok "real-tx: failed rollback apt step exited non-zero without systemctl restart or PASS/ROLLBACK_OK"

    # Restore tx root cleanly to stock before exit
    rm -f "${REAL_ROOT}/etc/apt/apt.conf.d/99offline"
    P3S_SSH_CMD="${REAL_SSH}" P3S_PROC_DIR=/opt/tx-proc P3S_DEPLOY_WAIT_SECS=2 \
        "${TARGET}" --debs-dir "${REAL_DEBS}" --host tx-chroot --user root --rollback >/dev/null

    # 6d. Real pre-apt symbol/RUNPATH check rejects broken omnipha-debs-v6 BEFORE apt-get install, leaving stock phoc/phosh intact
    BROKEN_DEBS="${P3S_REAL_TX_BROKEN_DEBS:-/home/gregor/phone-second-life-data/mb011/build/omnipha-debs-v6}"
    if [ -d "${BROKEN_DEBS}" ]; then
        : > "${REAL_ROOT}/tmp/tx-systemctl.log"
        if REAL_SYM_FAIL=$(P3S_SSH_CMD="${REAL_SSH}" P3S_PROC_DIR=/opt/tx-proc P3S_DEPLOY_WAIT_SECS=2 \
            "${TARGET}" --debs-dir "${BROKEN_DEBS}" --host tx-chroot --user root 2>&1); then
            fail "real-tx broken-debs (${BROKEN_DEBS}) unexpectedly exited 0"
        fi
        grep -q 'PRECHECK_SYMBOL_FAIL' <<< "${REAL_SYM_FAIL}" || fail "real-tx broken-debs missing PRECHECK_SYMBOL_FAIL: ${REAL_SYM_FAIL}"
        [ ! -s "${REAL_ROOT}/tmp/tx-systemctl.log" ] || fail "real-tx broken-debs still invoked systemctl restart"
        for stock_pkg in phoc phosh phosh-common phosh-mobile-tweaks squeekboard; do
            st=$(chroot "${REAL_ROOT}" dpkg-query -W -f='${db:Status-Abbrev}' "${stock_pkg}" 2>/dev/null || true)
            [ "${st}" = "ii " ] || fail "real-tx broken-debs altered stock package ${stock_pkg} (got '${st}')"
        done
        if chroot "${REAL_ROOT}" dpkg-query -W keel >/dev/null 2>&1; then
            fail "real-tx broken-debs installed keel despite PRECHECK_SYMBOL_FAIL"
        fi
        ok "real-tx: pre-apt ELF/ldd check rejected broken omnipha-debs-v6 before apt-get, leaving stock Phosh intact"
    fi
fi

echo "ALL_TESTS_PASSED (${PASS})"
