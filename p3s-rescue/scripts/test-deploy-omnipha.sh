#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression suite for p3s-rescue/scripts/deploy-omnipha.sh (#70).
#
# Verifies:
#   1. Static safety invariants (no pgrep -x comm truncation, no known_hosts rm, accept-new).
#   2. Executable-path process check handles 15-char comm-truncated phosh-osk-stevia.
#   3. Partial SSH failure after /etc/p3s-use-omnipha creation triggers rollback.
#   4. Failed --rollback returns non-zero without reporting success; working --rollback removes flag.
#   5. Process verification / soak failures automatically roll back.
#   6. SSH known_hosts entries are preserved across repeated runs.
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
trap 'rm -rf "${TMP}"' EXIT

mkdir -p \
    "${TMP}/tree/bin" \
    "${TMP}/tree/libexec" \
    "${TMP}/tree/lib/aarch64-linux-gnu" \
    "${TMP}/tree/share/glib-2.0/schemas" \
    "${TMP}/mockbin" \
    "${TMP}/log"
: > "${TMP}/tree/bin/phoc"
: > "${TMP}/tree/bin/phosh-osk-stevia"
: > "${TMP}/tree/bin/phosh-session"
: > "${TMP}/tree/libexec/phosh"
: > "${TMP}/tree/lib/aarch64-linux-gnu/libwayland-server.so.0"
: > "${TMP}/tree/share/glib-2.0/schemas/gschemas.compiled"
chmod 0755 "${TMP}/tree/bin/phoc" "${TMP}/tree/bin/phosh-osk-stevia" "${TMP}/tree/bin/phosh-session" "${TMP}/tree/libexec/phosh"

cat > "${TMP}/mockbin/rsync" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_RSYNC_LOG}"
exit "${MOCK_RSYNC_RC:-0}"
EOF
chmod 0755 "${TMP}/mockbin/rsync"

cat > "${TMP}/mockbin/pgrep" <<'EOF'
#!/bin/bash
# Simulate real Linux kernel 15-byte /proc/<pid>/comm truncation:
# a 16-char process name like "phosh-osk-stevia" never matches pgrep -x.
exit 1
EOF
chmod 0755 "${TMP}/mockbin/pgrep"

cat > "${TMP}/mockbin/readlink" <<'EOF'
#!/bin/bash
# Map fake test symlinks pointing at ${MOCK_OPT_ROOT}/... back to /opt/omnipha/...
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
ARGS=()
HOST_SPEC=""
REMOTE_CMD=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o)
            ARGS+=("$1" "$2")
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
    "bash -s")
        # Execute the real remote verification snippet against simulated /proc with
        # broken pgrep -x (15-char comm limit) and fake /proc/<pid>/exe symlinks.
        SCRIPT_BODY=$(cat)
        if [ "${MOCK_SOAK_FAIL:-0}" = "1" ] && [ -f "${MOCK_VERIFY_ONCE}" ]; then
            rm -f "${MOCK_PROC_DIR}/103/exe"
        fi
        : > "${MOCK_VERIFY_ONCE}"
        PATH="${MOCK_BIN_DIR}:${PATH}" P3S_PROC_DIR="${MOCK_PROC_DIR}" \
            MOCK_OPT_ROOT="${MOCK_OPT_ROOT}" bash -s <<< "${SCRIPT_BODY}"
        exit $?
        ;;
    *)
        # Drain stdin if any (e.g. tee /usr/local/bin/p3s-phosh-session)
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
             "${d}/fakeopt/opt/omnipha/bin" "${d}/fakeopt/opt/omnipha/libexec"
    : > "${d}/fakeopt/opt/omnipha/bin/phoc"
    : > "${d}/fakeopt/opt/omnipha/libexec/phosh"
    : > "${d}/fakeopt/opt/omnipha/bin/phosh-osk-stevia"
    printf 'phoc\n' > "${d}/proc/101/comm"
    printf 'phosh\n' > "${d}/proc/102/comm"
    printf 'phosh-osk-stevi\n' > "${d}/proc/103/comm"
    ln -s "${d}/fakeopt/opt/omnipha/bin/phoc" "${d}/proc/101/exe"
    ln -s "${d}/fakeopt/opt/omnipha/libexec/phosh" "${d}/proc/102/exe"
    ln -s "${d}/fakeopt/opt/omnipha/bin/phosh-osk-stevia" "${d}/proc/103/exe"
    : > "${d}/ssh_opts.log"
    : > "${d}/ssh_cmd.log"
    : > "${d}/rsync.log"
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
   && grep -q 'StrictHostKeyChecking=accept-new' "${DEPLOY_BIN}"; then
    ok "deploy-omnipha.sh preserves known_hosts and uses StrictHostKeyChecking=accept-new"
else
    bad "deploy-omnipha.sh deletes known_hosts or weakens host-key checking"
fi

echo "### test 1: 15-char comm-truncated phosh-osk-stevia verified by /proc/*/exe + known_hosts preserved"
C1="${TMP}/c1"
setup_case "${C1}"
KH_FILE="${C1}/known_hosts"
MARKER="192.0.2.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockHostKeyDoNotDelete"
printf '%s\n' "${MARKER}" > "${KH_FILE}"

OUT1=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C1}/fakeopt" \
    MOCK_PROC_DIR="${C1}/proc" \
    MOCK_REMOTE_FLAG="${C1}/remote_flag" \
    MOCK_VERIFY_ONCE="${C1}/verify_once" \
    MOCK_SSH_OPTS_LOG="${C1}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C1}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C1}/rsync.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_KNOWN_HOSTS="${KH_FILE}" \
    P3S_LOGDIR="${C1}/log" \
    P3S_OMNIPHA_WAIT_TRIES=2 \
    P3S_OMNIPHA_POLL_SECS=0 \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 0 2>&1
)
RC1=$?
if [ "${RC1}" -eq 0 ] \
   && echo "${OUT1}" | grep -q 'phosh-osk-stevia:103:/opt/omnipha/bin/phosh-osk-stevia' \
   && echo "${OUT1}" | grep -q 'PASS: /opt/omnipha active' \
   && [ -e "${C1}/remote_flag" ] \
   && grep -qxF "${MARKER}" "${KH_FILE}" \
   && grep -q "^UserKnownHostsFile=${KH_FILE}$" "${C1}/ssh_opts.log" \
   && grep -q '^StrictHostKeyChecking=accept-new$' "${C1}/ssh_opts.log"; then
    ok "executable-path check passes with 15-char truncated comm and preserves known_hosts"
else
    echo "${OUT1}"
    bad "test 1 failed (rc=${RC1})"
fi

echo "### test 2: partial SSH failure (touch succeeds, systemctl restart greetd fails) rolls back"
C2="${TMP}/c2"
setup_case "${C2}"
OUT2=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C2}/fakeopt" \
    MOCK_PROC_DIR="${C2}/proc" \
    MOCK_REMOTE_FLAG="${C2}/remote_flag" \
    MOCK_VERIFY_ONCE="${C2}/verify_once" \
    MOCK_SSH_OPTS_LOG="${C2}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C2}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C2}/rsync.log" \
    MOCK_GREETD_FAIL=1 \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_KNOWN_HOSTS="${C2}/known_hosts" \
    P3S_LOGDIR="${C2}/log" \
    P3S_OMNIPHA_WAIT_TRIES=2 \
    P3S_OMNIPHA_POLL_SECS=0 \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 0 2>&1
)
RC2=$?
if [ "${RC2}" -ne 0 ] \
   && [ ! -e "${C2}/remote_flag" ] \
   && grep -q 'sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd' "${C2}/ssh_cmd.log"; then
    ok "partial SSH failure after flag creation triggers automatic rollback"
else
    echo "${OUT2}"
    bad "test 2 failed (rc=${RC2}, flag_exists=$( [ -e "${C2}/remote_flag" ] && echo yes || echo no ))"
fi

echo "### test 3: --rollback reports failure when SSH rollback fails, succeeds when SSH works"
C3="${TMP}/c3"
setup_case "${C3}"
: > "${C3}/remote_flag"
OUT3A=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_REMOTE_FLAG="${C3}/remote_flag" \
    MOCK_ROLLBACK_FAIL=1 \
    MOCK_SSH_OPTS_LOG="${C3}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C3}/ssh_cmd.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_KNOWN_HOSTS="${C3}/known_hosts" \
    P3S_LOGDIR="${C3}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --rollback 2>&1
)
RC3A=$?
if [ "${RC3A}" -ne 0 ] \
   && [ -e "${C3}/remote_flag" ] \
   && ! echo "${OUT3A}" | grep -q 'PASS:'; then
    ok "--rollback fails non-zero and avoids false PASS when remote rollback fails"
else
    echo "${OUT3A}"
    bad "test 3a failed (rc=${RC3A})"
fi

OUT3B=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_REMOTE_FLAG="${C3}/remote_flag" \
    MOCK_ROLLBACK_FAIL=0 \
    MOCK_SSH_OPTS_LOG="${C3}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C3}/ssh_cmd.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_KNOWN_HOSTS="${C3}/known_hosts" \
    P3S_LOGDIR="${C3}/log" \
    "${DEPLOY_BIN}" 192.0.2.10 --rollback 2>&1
)
RC3B=$?
if [ "${RC3B}" -eq 0 ] \
   && [ ! -e "${C3}/remote_flag" ] \
   && echo "${OUT3B}" | grep -q 'PASS: rollback completed'; then
    ok "--rollback succeeds and removes remote flag when SSH succeeds"
else
    echo "${OUT3B}"
    bad "test 3b failed (rc=${RC3B})"
fi

echo "### test 4: soak failure rolls back flag and keeps known_hosts"
C4="${TMP}/c4"
setup_case "${C4}"
printf '%s\n' "${MARKER}" > "${C4}/known_hosts"
OUT4=$(
    MOCK_BIN_DIR="${TMP}/mockbin" \
    MOCK_OPT_ROOT="${C4}/fakeopt" \
    MOCK_PROC_DIR="${C4}/proc" \
    MOCK_REMOTE_FLAG="${C4}/remote_flag" \
    MOCK_VERIFY_ONCE="${C4}/verify_once" \
    MOCK_SOAK_FAIL=1 \
    MOCK_SSH_OPTS_LOG="${C4}/ssh_opts.log" \
    MOCK_SSH_CMD_LOG="${C4}/ssh_cmd.log" \
    MOCK_RSYNC_LOG="${C4}/rsync.log" \
    P3S_SSH_CMD="${TMP}/mockbin/ssh" \
    P3S_RSYNC_CMD="${TMP}/mockbin/rsync" \
    P3S_KNOWN_HOSTS="${C4}/known_hosts" \
    P3S_LOGDIR="${C4}/log" \
    P3S_OMNIPHA_WAIT_TRIES=2 \
    P3S_OMNIPHA_POLL_SECS=0 \
    "${DEPLOY_BIN}" 192.0.2.10 --tree "${TMP}/tree" --soak-secs 1 2>&1
)
RC4=$?
if [ "${RC4}" -ne 0 ] \
   && [ ! -e "${C4}/remote_flag" ] \
   && grep -qxF "${MARKER}" "${C4}/known_hosts"; then
    ok "post-start soak failure automatically rolls back and preserves known_hosts"
else
    echo "${OUT4}"
    bad "test 4 failed (rc=${RC4})"
fi

echo
echo "Summary: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
