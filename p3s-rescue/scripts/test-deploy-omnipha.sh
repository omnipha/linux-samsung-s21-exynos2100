#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression suite for p3s-rescue/scripts/deploy-omnipha.sh (#70).
#
# Verifies:
#   1. Static safety invariants (no pgrep -x comm truncation, no known_hosts rm, accept-new, pipefail).
#   2. Staged-tree preflight rejects unreadable/non-world-readable files (e.g. 0600 gschemas.compiled)
#      before SSH or touching /etc/p3s-use-omnipha.
#   3. Target missing rsync: auto falls back cleanly to tar-over-SSH; --transport rsync fails cleanly.
#   4. Target missing both rsync and tar fails preflight cleanly before touching flag.
#   5. tar-over-SSH transport pipeline obeys pipefail and aborts before touching flag on error.
#   6. Executable-path process check handles /opt/omnipha/*, enforces --unlocked in /proc/<pid>/cmdline, and preserves known_hosts.
#   7. Partial SSH failure after flag touch, failed --rollback, and soak failure rollback behavior.
#
# Usage: p3s-rescue/scripts/test-deploy-omnipha.sh

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
DEPLOY_BIN="${SCRIPT_DIR}/deploy-omnipha.sh"

PASS=0
FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

[ -x "${DEPLOY_BIN}" ] || { echo "FAIL: missing executable ${DEPLOY_BIN}" >&2; exit 1; }

TMP=$(mktemp -d "/tmp/p3s-test-deploy-omnipha.XXXXXX")
cleanup() {
    chmod -R u+rwX "${TMP}" 2>/dev/null || true
    rm -rf "${TMP}"
}
trap cleanup EXIT

make_valid_tree() {
    local t="$1"
    rm -rf "${t}"
    mkdir -p \
        "${t}/bin" \
        "${t}/libexec" \
        "${t}/lib/aarch64-linux-gnu" \
        "${t}/lib/systemd/user" \
        "${t}/share/applications" \
        "${t}/share/glib-2.0/schemas"
    : > "${t}/bin/keel"
    : > "${t}/bin/rudder"
    : > "${t}/bin/deck-session"
    : > "${t}/libexec/deck"
    : > "${t}/lib/aarch64-linux-gnu/libwayland-server.so.0"
    : > "${t}/share/glib-2.0/schemas/gschemas.compiled"
    printf '[Desktop Entry]\nExec=/opt/omnipha/libexec/deck --unlocked\n' > "${t}/share/applications/mobi.phosh.Shell.desktop"
    printf '[Service]\nExecStart=/opt/omnipha/libexec/deck --unlocked\n' > "${t}/lib/systemd/user/deck.service"
    chmod 0755 "${t}" "${t}/bin" "${t}/libexec" "${t}/lib" "${t}/lib/aarch64-linux-gnu" \
               "${t}/lib/systemd" "${t}/lib/systemd/user" \
               "${t}/share" "${t}/share/applications" "${t}/share/glib-2.0" "${t}/share/glib-2.0/schemas"
    chmod 0755 "${t}/bin/keel" "${t}/bin/rudder" "${t}/bin/deck-session" "${t}/libexec/deck"
    chmod 0644 "${t}/lib/aarch64-linux-gnu/libwayland-server.so.0" "${t}/share/glib-2.0/schemas/gschemas.compiled" \
               "${t}/share/applications/mobi.phosh.Shell.desktop" "${t}/lib/systemd/user/deck.service"
}

mkdir -p "${TMP}/mockbin"
make_valid_tree "${TMP}/tree"

cat > "${TMP}/mockbin/rsync" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_RSYNC_LOG}"
exit "${MOCK_RSYNC_RC:-0}"
EOF
chmod 0755 "${TMP}/mockbin/rsync"

cat > "${TMP}/mockbin/tar" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_TAR_LOG}"
if [ "${MOCK_TAR_FAIL:-0}" = "1" ]; then
    echo "mock tar read failure" >&2
    exit 2
fi
exec /bin/tar "$@"
EOF
chmod 0755 "${TMP}/mockbin/tar"

cat > "${TMP}/mockbin/pgrep" <<'EOF'
#!/bin/bash
# Simulate real Linux kernel 15-byte /proc/<pid>/comm truncation:
# "phosh-osk-stevia" is truncated to "phosh-osk-stevi", so pgrep -x fails.
exit 1
EOF
chmod 0755 "${TMP}/mockbin/pgrep"

cat > "${TMP}/mockbin/readlink" <<'EOF'
#!/bin/bash
# Map test /proc/<pid>/exe targets pointing inside MOCK_OPT_ROOT back to /opt/omnipha/...
out=$(/usr/bin/readlink "$@") || exit $?
if [ -n "${MOCK_OPT_ROOT:-}" ]; then
    out="${out#"${MOCK_OPT_ROOT}"}"
fi
printf '%s\n' "${out}"
EOF
chmod 0755 "${TMP}/mockbin/readlink"

cat > "${TMP}/mockbin/ssh" <<'EOF'
#!/bin/bash
set -u
HOST_SPEC=""
REMOTE_CMD=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o)
            printf '%s\n' "$2" >> "${MOCK_SSH_OPTS_LOG}"
            shift 2
            ;;
        *)
            if [ -z "${HOST_SPEC}" ]; then
                HOST_SPEC="$1"
                shift
            else
                REMOTE_CMD="$*"
                break
            fi
            ;;
    esac
done
printf '%s\n' "${REMOTE_CMD}" >> "${MOCK_SSH_CMD_LOG}"

case "${REMOTE_CMD}" in
    *"HAVE_RSYNC="*)
        printf 'HAVE_RSYNC=%s\nHAVE_TAR=%s\n' "${MOCK_HAVE_RSYNC:-1}" "${MOCK_HAVE_TAR:-1}"
        exit 0
        ;;
    *"tar -xf - -C /tmp/p3s-omnipha-stage"*)
        if [ "${MOCK_REMOTE_TAR_FAIL:-0}" = "1" ]; then
            cat >/dev/null
            echo "mock remote tar extraction error" >&2
            exit 2
        fi
        mkdir -p "${MOCK_REMOTE_STAGE_DIR}"
        /bin/tar -xf - -C "${MOCK_REMOTE_STAGE_DIR}"
        exit $?
        ;;
    *"sudo -n touch /etc/p3s-use-omnipha && sudo -n systemctl restart greetd"*)
        : > "${MOCK_REMOTE_FLAG}"
        if [ "${MOCK_GREETD_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        exit 0
        ;;
    *"sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd"*)
        if [ "${MOCK_ROLLBACK_FAIL:-0}" = "1" ]; then
            exit 255
        fi
        rm -f "${MOCK_REMOTE_FLAG}"
        exit 0
        ;;
    "bash -o pipefail -s")
        SCRIPT_BODY=$(cat)
        if [ "${MOCK_SOAK_FAIL:-0}" = "1" ] && [ -f "${MOCK_VERIFY_ONCE}" ]; then
            rm -f "${MOCK_PROC_DIR}/103/exe"
        fi
        : > "${MOCK_VERIFY_ONCE}"
        PATH="${MOCK_BIN_DIR}:${PATH}" P3S_PROC_DIR="${MOCK_PROC_DIR}" \
            MOCK_OPT_ROOT="${MOCK_OPT_ROOT}" bash -o pipefail -s <<< "${SCRIPT_BODY}"
        exit $?
        ;;
    *)
        if [ ! -t 0 ]; then
            cat >/dev/null
        fi
        exit 0
        ;;
esac
EOF
chmod 0755 "${TMP}/mockbin/ssh"

setup_case() {
    local d="$1"
    rm -rf "${d}"
    mkdir -p "${d}/proc/101" "${d}/proc/102" "${d}/proc/103" \
             "${d}/fakeopt/opt/omnipha/bin" "${d}/fakeopt/opt/omnipha/libexec" \
             "${d}/remote_stage"
    : > "${d}/fakeopt/opt/omnipha/bin/keel"
    : > "${d}/fakeopt/opt/omnipha/libexec/deck"
    : > "${d}/fakeopt/opt/omnipha/bin/rudder"
    printf 'keel\n' > "${d}/proc/101/comm"
    printf 'deck\n' > "${d}/proc/102/comm"
    printf 'rudder\n' > "${d}/proc/103/comm"
    printf '/opt/omnipha/libexec/deck\0--unlocked\0' > "${d}/proc/102/cmdline"
    ln -s "${d}/fakeopt/opt/omnipha/bin/keel" "${d}/proc/101/exe"
    ln -s "${d}/fakeopt/opt/omnipha/libexec/deck" "${d}/proc/102/exe"
    ln -s "${d}/fakeopt/opt/omnipha/bin/rudder" "${d}/proc/103/exe"
    : > "${d}/ssh_opts.log"
    : > "${d}/ssh_cmd.log"
    : > "${d}/rsync.log"
    : > "${d}/tar.log"
}

echo "### static checks on deploy-omnipha.sh"
if bash -n "${DEPLOY_BIN}"; then
    ok "deploy-omnipha.sh passes bash -n"
else
    bad "deploy-omnipha.sh failed bash -n"
fi
if ! grep -q 'pgrep -x' "${DEPLOY_BIN}"; then
    ok "deploy-omnipha.sh avoids pgrep -x 15-char comm truncation"
else
    bad "deploy-omnipha.sh still contains pgrep -x"
fi
if ! grep -Eq 'rm[[:space:]]+-f[[:space:]]+"?\$\{?KH' "${DEPLOY_BIN}" \
   && grep -q 'StrictHostKeyChecking=accept-new' "${DEPLOY_BIN}" \
   && grep -q 'set -euo pipefail' "${DEPLOY_BIN}"; then
    ok "deploy-omnipha.sh preserves known_hosts, enforces accept-new, and enables pipefail"
else
    bad "deploy-omnipha.sh deletes known_hosts, weakens host-key checking, or lacks pipefail"
fi

echo "### test 1: 0600 gschemas.compiled / unreadable staged files rejected before SSH or flag"
T1_TREE="${TMP}/t1_tree"
make_valid_tree "${T1_TREE}"
chmod 0600 "${T1_TREE}/share/glib-2.0/schemas/gschemas.compiled"
C1="${TMP}/c1"
setup_case "${C1}"
OUT1=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C1}/fakeopt" \
    MOCK_PROC_DIR="${C1}/proc" \
    MOCK_REMOTE_FLAG="${C1}/remote_flag" \
    MOCK_REMOTE_STAGE_DIR="${C1}/remote_stage" \
    MOCK_VERIFY_ONCE="${C1}/verify_once" \
    MOCK_SSH_OPTS_LOG="${C1}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C1}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C1}/rsync.log" \
    MOCK_TAR_LOG="${C1}/tar.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${C1}/known_hosts" \
    P3S_LOGDIR="${C1}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${T1_TREE}" --soak-secs 0 2>&1
)
RC1=$?
if [ "${RC1}" -ne 0 ] \
   && echo "${OUT1}" | grep -q 'gschemas\.compiled' \
   && echo "${OUT1}" | grep -q 'chmod -R a+rX' \
   && [ ! -s "${C1}/ssh_cmd.log" ] \
   && [ ! -e "${C1}/remote_flag" ]; then
    ok "0600 gschemas.compiled rejected cleanly in preflight before touching SSH or flag"
else
    echo "${OUT1}"
    bad "test 1 failed (rc=${RC1})"
fi

chmod 0000 "${T1_TREE}/lib/aarch64-linux-gnu/libwayland-server.so.0"
OUT1B=$(
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_KNOWN_HOSTS="${C1}/known_hosts" \
    P3S_LOGDIR="${C1}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${T1_TREE}" --dry-run 2>&1
)
RC1B=$?
if [ "${RC1B}" -ne 0 ] && echo "${OUT1B}" | grep -q 'not readable'; then
    ok "unreadable (0000) staged file rejected even in --dry-run with remediation"
else
    echo "${OUT1B}"
    bad "test 1b failed (rc=${RC1B})"
fi

echo "### test 2: target missing rsync falls back to tar-over-SSH, verifies /proc/*/exe for keel/deck/rudder, preserves known_hosts"
C2="${TMP}/c2"
setup_case "${C2}"
KH_FILE="${C2}/known_hosts"
MARKER="192.0.2.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockHostKeyDoNotDelete"
printf '%s\n' "${MARKER}" > "${KH_FILE}"

OUT2=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C2}/fakeopt" \
    MOCK_PROC_DIR="${C2}/proc" \
    MOCK_REMOTE_FLAG="${C2}/remote_flag" \
    MOCK_REMOTE_STAGE_DIR="${C2}/remote_stage" \
    MOCK_VERIFY_ONCE="${C2}/verify_once" \
    MOCK_HAVE_RSYNC=0 \
    MOCK_HAVE_TAR=1 \
    MOCK_SSH_OPTS_LOG="${C2}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C2}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C2}/rsync.log" \
    MOCK_TAR_LOG="${C2}/tar.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${KH_FILE}" \
    P3S_LOGDIR="${C2}/log" \
    P3S_OMNIPHA_WAIT_TRIES=2 \
    P3S_OMNIPHA_POLL_SECS=0 \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 0 2>&1
)
RC2=$?
if [ "${RC2}" -eq 0 ] \
   && echo "${OUT2}" | grep -q 'lacks rsync; falling back to tar-over-SSH' \
   && echo "${OUT2}" | grep -q 'rudder:103:/opt/omnipha/bin/rudder' \
   && echo "${OUT2}" | grep -q 'PASS: /opt/omnipha active' \
   && [ ! -s "${C2}/rsync.log" ] \
   && [ -s "${C2}/tar.log" ] \
   && [ -r "${C2}/remote_stage/share/glib-2.0/schemas/gschemas.compiled" ] \
   && [ -e "${C2}/remote_flag" ] \
   && grep -q 'P3S_OSK_RESET=1' "${C2}/ssh_cmd.log" \
   && grep -qxF "${MARKER}" "${KH_FILE}" \
   && grep -q "^UserKnownHostsFile=${KH_FILE}$" "${C2}/ssh_opts.log"; then
    ok "target missing rsync uses tar-over-SSH, verifies /proc/*/exe with 15-char comm, and preserves known_hosts"
else
    echo "${OUT2}"
    bad "test 2 failed (rc=${RC2})"
fi

echo "### test 3: --transport rsync fails cleanly before flag when target lacks rsync; missing both tools fails preflight"
C3="${TMP}/c3"
setup_case "${C3}"
OUT3A=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_HAVE_RSYNC=0 \
    MOCK_HAVE_TAR=1 \
    MOCK_REMOTE_FLAG="${C3}/remote_flag" \
    MOCK_SSH_OPTS_LOG="${C3}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C3}/ssh_cmd.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${C3}/known_hosts" \
    P3S_LOGDIR="${C3}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --transport rsync --soak-secs 0 2>&1
)
RC3A=$?
if [ "${RC3A}" -ne 0 ] \
   && echo "${OUT3A}" | grep -q 'does not have rsync installed' \
   && [ ! -e "${C3}/remote_flag" ]; then
    ok "--transport rsync fails cleanly in preflight when target lacks rsync"
else
    echo "${OUT3A}"
    bad "test 3a failed (rc=${RC3A})"
fi

OUT3B=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_HAVE_RSYNC=0 \
    MOCK_HAVE_TAR=0 \
    MOCK_REMOTE_FLAG="${C3}/remote_flag" \
    MOCK_SSH_OPTS_LOG="${C3}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C3}/ssh_cmd.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${C3}/known_hosts" \
    P3S_LOGDIR="${C3}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 0 2>&1
)
RC3B=$?
if [ "${RC3B}" -ne 0 ] \
   && echo "${OUT3B}" | grep -q 'no supported transport available' \
   && [ ! -e "${C3}/remote_flag" ]; then
    ok "missing both rsync and tar fails preflight cleanly before touching flag"
else
    echo "${OUT3B}"
    bad "test 3b failed (rc=${RC3B})"
fi

echo "### test 4: tar-over-SSH pipeline failure (pipefail) aborts before touching /etc/p3s-use-omnipha"
C4="${TMP}/c4"
setup_case "${C4}"
OUT4=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_HAVE_RSYNC=0 \
    MOCK_HAVE_TAR=1 \
    MOCK_TAR_FAIL=1 \
    MOCK_REMOTE_FLAG="${C4}/remote_flag" \
    MOCK_REMOTE_STAGE_DIR="${C4}/remote_stage" \
    MOCK_SSH_OPTS_LOG="${C4}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C4}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C4}/rsync.log" \
    MOCK_TAR_LOG="${C4}/tar.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${C4}/known_hosts" \
    P3S_LOGDIR="${C4}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 0 2>&1
)
RC4=$?
if [ "${RC4}" -ne 0 ] && [ ! -e "${C4}/remote_flag" ]; then
    ok "tar pipeline failure aborts via pipefail before creating flag"
else
    echo "${OUT4}"
    bad "test 4 failed (rc=${RC4})"
fi

echo "### test 5: partial SSH failure after flag touch, --rollback failure/success, and soak failure rollback"
C5="${TMP}/c5"
setup_case "${C5}"
OUT5A=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C5}/fakeopt" \
    MOCK_PROC_DIR="${C5}/proc" \
    MOCK_REMOTE_FLAG="${C5}/remote_flag" \
    MOCK_VERIFY_ONCE="${C5}/verify_once" \
    MOCK_GREETD_FAIL=1 \
    MOCK_SSH_OPTS_LOG="${C5}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C5}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C5}/rsync.log" \
    MOCK_TAR_LOG="${C5}/tar.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${C5}/known_hosts" \
    P3S_LOGDIR="${C5}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 0 2>&1
)
RC5A=$?
if [ "${RC5A}" -ne 0 ] && [ ! -e "${C5}/remote_flag" ]; then
    ok "partial SSH failure after flag touch triggers automatic rollback"
else
    echo "${OUT5A}"
    bad "test 5a failed (rc=${RC5A})"
fi

: > "${C5}/remote_flag"
OUT5B=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_REMOTE_FLAG="${C5}/remote_flag" \
    MOCK_ROLLBACK_FAIL=1 \
    MOCK_SSH_OPTS_LOG="${C5}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C5}/ssh_cmd.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_KNOWN_HOSTS="${C5}/known_hosts" \
    P3S_LOGDIR="${C5}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --rollback 2>&1
)
RC5B=$?
if [ "${RC5B}" -ne 0 ] && [ -e "${C5}/remote_flag" ] && ! echo "${OUT5B}" | grep -q 'PASS:'; then
    ok "--rollback fails non-zero without PASS when remote rollback fails"
else
    echo "${OUT5B}"
    bad "test 5b failed (rc=${RC5B})"
fi

OUT5C=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_REMOTE_FLAG="${C5}/remote_flag" \
    MOCK_ROLLBACK_FAIL=0 \
    MOCK_SSH_OPTS_LOG="${C5}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C5}/ssh_cmd.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_KNOWN_HOSTS="${C5}/known_hosts" \
    P3S_LOGDIR="${C5}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --rollback 2>&1
)
RC5C=$?
if [ "${RC5C}" -eq 0 ] && [ ! -e "${C5}/remote_flag" ] && echo "${OUT5C}" | grep -q 'PASS: rollback completed'; then
    ok "--rollback succeeds and removes remote flag when SSH succeeds"
else
    echo "${OUT5C}"
    bad "test 5c failed (rc=${RC5C})"
fi

C6="${TMP}/c6"
setup_case "${C6}"
printf '%s\n' "${MARKER}" > "${C6}/known_hosts"
OUT6=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C6}/fakeopt" \
    MOCK_PROC_DIR="${C6}/proc" \
    MOCK_REMOTE_FLAG="${C6}/remote_flag" \
    MOCK_VERIFY_ONCE="${C6}/verify_once" \
    MOCK_SOAK_FAIL=1 \
    MOCK_SSH_OPTS_LOG="${C6}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C6}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C6}/rsync.log" \
    MOCK_TAR_LOG="${C6}/tar.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${C6}/known_hosts" \
    P3S_LOGDIR="${C6}/log" \
    P3S_OMNIPHA_WAIT_TRIES=2 \
    P3S_OMNIPHA_POLL_SECS=0 \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 1 2>&1
)
RC6=$?
if [ "${RC6}" -ne 0 ] && [ ! -e "${C6}/remote_flag" ] && grep -qxF "${MARKER}" "${C6}/known_hosts"; then
    ok "post-start soak failure automatically rolls back and preserves known_hosts"
else
    echo "${OUT6}"
    bad "test 6 failed (rc=${RC6})"
fi

echo "### test 7: missing --unlocked in staged files or /proc/<pid>/cmdline rejected and rolled back"
T7_TREE="${TMP}/t7_tree"
make_valid_tree "${T7_TREE}"
printf '[Service]\nExecStart=/opt/omnipha/libexec/deck\n' > "${T7_TREE}/lib/systemd/user/deck.service"
OUT7A=$(
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_KNOWN_HOSTS="${C6}/known_hosts" \
    P3S_LOGDIR="${C6}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${T7_TREE}" --dry-run 2>&1
)
RC7A=$?
if [ "${RC7A}" -ne 0 ] && echo "${OUT7A}" | grep -q 'missing --unlocked'; then
    ok "staged deck.service missing --unlocked rejected in preflight"
else
    echo "${OUT7A}"
    bad "test 7a failed (rc=${RC7A})"
fi

C7="${TMP}/c7"
setup_case "${C7}"
printf '/opt/omnipha/libexec/deck\0' > "${C7}/proc/102/cmdline"
OUT7B=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C7}/fakeopt" \
    MOCK_PROC_DIR="${C7}/proc" \
    MOCK_REMOTE_FLAG="${C7}/remote_flag" \
    MOCK_REMOTE_STAGE_DIR="${C7}/remote_stage" \
    MOCK_VERIFY_ONCE="${C7}/verify_once" \
    MOCK_SSH_OPTS_LOG="${C7}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C7}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C7}/rsync.log" \
    MOCK_TAR_LOG="${C7}/tar.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_TAR_CMD="${TMP}/mockbin/tar" \
    P3S_KNOWN_HOSTS="${C7}/known_hosts" \
    P3S_LOGDIR="${C7}/log" \
    P3S_OMNIPHA_WAIT_TRIES=2 \
    P3S_OMNIPHA_POLL_SECS=0 \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 0 2>&1
)
RC7B=$?
if [ "${RC7B}" -ne 0 ] \
   && echo "${OUT7B}" | grep -q 'missing required arg .*--unlocked' \
   && [ ! -e "${C7}/remote_flag" ]; then
    ok "missing --unlocked in /proc/<pid>/cmdline triggers failure and automatic rollback"
else
    echo "${OUT7B}"
    bad "test 7b failed (rc=${RC7B})"
fi

echo
echo "Summary: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
