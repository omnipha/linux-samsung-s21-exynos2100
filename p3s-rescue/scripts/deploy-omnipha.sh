#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Deploy the staged /opt/omnipha (keel/deck/rudder) tree to a booted p3s device
# over SSH, switch p3s-phosh-session via /etc/p3s-use-omnipha, restart greetd,
# verify process paths and stability, and roll back automatically on failure.
#
# Usage:
#   p3s-rescue/scripts/deploy-omnipha.sh <host> [--tree PATH] [--user rescue] \
#       [--soak-secs 15] [--dry-run] [--rollback]

set -euo pipefail
export PATH="/usr/sbin:/sbin:/usr/bin:/bin:${PATH}"

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TREE="${P3S_OMNIPHA_TREE:-/home/gregor/phone-second-life-data/mb011/build/omnipha-opt}"
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
RSYNC_CMD="${P3S_RSYNC_CMD:-rsync}"
SOAK_SECS="${P3S_OMNIPHA_SOAK_SECS:-15}"
DRY_RUN=0
DO_ROLLBACK=0
HOST="${P3S_SSH_HOST:-}"

usage() {
    cat <<'EOF'
Usage: p3s-rescue/scripts/deploy-omnipha.sh <host> [options]
  --tree PATH       Staged /opt/omnipha directory (default: $P3S_OMNIPHA_TREE or mb011/build/omnipha-opt)
  --user USER       SSH username (default: rescue)
  --soak-secs N     Post-start stability soak in seconds (default: 15)
  --dry-run         Validate local tree and print actions without touching the target
  --rollback        Remove /etc/p3s-use-omnipha and restart greetd on <host>
EOF
}

require_arg() {
    if [ "$#" -lt 2 ]; then
        echo "ERROR: $1 requires an argument" >&2
        usage >&2
        exit 2
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --tree) require_arg "$@"; TREE="$2"; shift 2 ;;
        --user) require_arg "$@"; SSH_USER="$2"; shift 2 ;;
        --soak-secs) require_arg "$@"; SOAK_SECS="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --rollback) DO_ROLLBACK=1; shift ;;
        -*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)
            if [ -z "${HOST}" ]; then
                HOST="$1"
                shift
            else
                echo "ERROR: unexpected extra argument: $1" >&2
                usage >&2
                exit 2
            fi
            ;;
    esac
done

case "${SOAK_SECS}" in
    ''|*[!0-9]*)
        echo "ERROR: --soak-secs must be a non-negative integer (got '${SOAK_SECS}')" >&2
        exit 2
        ;;
esac

if [ -z "${HOST}" ]; then
    echo "ERROR: <host> is required" >&2
    usage >&2
    exit 2
fi

LOGDIR="${P3S_LOGDIR:-/tmp/p3s-deploy-omnipha}"
mkdir -p "${LOGDIR}"
STATE_DIR="${P3S_STATE_DIR:-${XDG_STATE_HOME:-${HOME}/.local/state}/p3s}"
if [ -n "${P3S_KNOWN_HOSTS:-}" ]; then
    KH="${P3S_KNOWN_HOSTS}"
elif mkdir -p "${STATE_DIR}" 2>/dev/null && [ -w "${STATE_DIR}" ]; then
    KH="${STATE_DIR}/known_hosts"
else
    KH="${LOGDIR}/known_hosts"
fi
mkdir -p "$(dirname -- "${KH}")"
touch "${KH}"
chmod 0600 "${KH}" 2>/dev/null || true

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=${KH}")

remote() {
    "${SSH_CMD}" "${SSH_OPTS[@]}" "${SSH_USER}@${HOST}" "$@"
}

rollback_remote() {
    echo "ROLLBACK: removing /etc/p3s-use-omnipha and restarting greetd on ${HOST}..." >&2
    if ! remote "sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd"; then
        echo "ERROR: remote rollback failed on ${HOST}" >&2
        return 1
    fi
}

if [ "${DO_ROLLBACK}" = "1" ]; then
    if [ "${DRY_RUN}" = "1" ]; then
        echo "[DRY-RUN] ssh ${SSH_USER}@${HOST} 'sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd'"
        exit 0
    fi
    rollback_remote
    echo "PASS: rollback completed on ${HOST}"
    exit 0
fi

SESSION_SRC="${SCRIPT_DIR}/p3s-phosh-session"
if [ ! -x "${SESSION_SRC}" ]; then
    echo "ERROR: missing executable ${SESSION_SRC}" >&2
    exit 1
fi

for req in \
    bin/phoc \
    bin/phosh-osk-stevia \
    bin/phosh-session \
    libexec/phosh \
    lib/aarch64-linux-gnu/libwayland-server.so.0 \
    share/glib-2.0/schemas/gschemas.compiled; do
    if [ ! -e "${TREE}/${req}" ]; then
        echo "ERROR: staged tree ${TREE} missing required file: ${req}" >&2
        exit 1
    fi
done

if [ "${DRY_RUN}" = "1" ]; then
    echo "[DRY-RUN] Staged tree verified: ${TREE}"
    echo "[DRY-RUN] Would preserve SSH host keys in ${KH}"
    echo "[DRY-RUN] Would rsync ${TREE}/ -> ${SSH_USER}@${HOST}:/tmp/p3s-omnipha-stage/ and install to /opt/omnipha"
    echo "[DRY-RUN] Would install ${SESSION_SRC} -> /usr/local/bin/p3s-phosh-session"
    echo "[DRY-RUN] Would arm rollback, create /etc/p3s-use-omnipha, and run: sudo -n systemctl restart greetd"
    echo "[DRY-RUN] Would verify /proc/<pid>/exe under /opt/omnipha/ for phoc, phosh, phosh-osk-stevia and soak ${SOAK_SECS}s"
    echo "[DRY-RUN] On failure, would roll back: rm -f /etc/p3s-use-omnipha && systemctl restart greetd"
    exit 0
fi

for cmd in "${RSYNC_CMD}" "${SSH_CMD}"; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        echo "ERROR: missing required host command: ${cmd}" >&2
        exit 1
    fi
done

echo "Syncing ${TREE}/ to ${SSH_USER}@${HOST}:/opt/omnipha (known_hosts=${KH}) ..."
remote "rm -rf /tmp/p3s-omnipha-stage && mkdir -p /tmp/p3s-omnipha-stage"
"${RSYNC_CMD}" -a --delete -e "${SSH_CMD} ${SSH_OPTS[*]}" "${TREE}/" "${SSH_USER}@${HOST}:/tmp/p3s-omnipha-stage/"

remote "sudo -n rsync -a --delete /tmp/p3s-omnipha-stage/ /opt/omnipha/ && sudo -n chown -R 0:0 /opt/omnipha && rm -rf /tmp/p3s-omnipha-stage"
remote "sudo -n tee /usr/local/bin/p3s-phosh-session >/dev/null && sudo -n chmod 0755 /usr/local/bin/p3s-phosh-session && sudo -n chown 0:0 /usr/local/bin/p3s-phosh-session" < "${SESSION_SRC}"

ARMED_ROLLBACK=0
on_exit() {
    local rc=$?
    trap - EXIT INT TERM
    if [ "${rc}" -ne 0 ] && [ "${ARMED_ROLLBACK}" = "1" ]; then
        rollback_remote || true
    fi
    exit "${rc}"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Arm rollback before creating /etc/p3s-use-omnipha so any partial SSH failure
# (e.g. flag created before greetd restart fails or disconnects) cleans up.
ARMED_ROLLBACK=1
echo "Enabling /etc/p3s-use-omnipha and restarting greetd on ${HOST}..."
remote "sudo -n touch /etc/p3s-use-omnipha && sudo -n systemctl restart greetd"

verify_procs() {
    remote 'bash -s' <<'EOF'
set -euo pipefail
PROC_DIR="${P3S_PROC_DIR:-/proc}"
check_exe() {
    local name="$1" expected="$2" proc_exe pid exe
    for proc_exe in "${PROC_DIR}"/[0-9]*/exe; do
        [ -e "${proc_exe}" ] || continue
        exe=$(readlink -f "${proc_exe}" 2>/dev/null || true)
        if [ "${exe}" = "${expected}" ]; then
            pid=${proc_exe#"${PROC_DIR}/"}
            pid=${pid%/exe}
            echo "${name}:${pid}:${exe}"
            return 0
        fi
    done
    return 1
}
check_exe phoc /opt/omnipha/bin/phoc
check_exe phosh /opt/omnipha/libexec/phosh
# rudder can be started on-demand via D-Bus or immediately by systemd; trigger/verify D-Bus activation if not already up
if ! check_exe phosh-osk-stevia /opt/omnipha/bin/phosh-osk-stevia >/dev/null 2>&1; then
    USER_UID=$(id -u rescue)
    sudo -u rescue XDG_RUNTIME_DIR="/run/user/${USER_UID}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${USER_UID}/bus" \
        gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus \
        --method org.freedesktop.DBus.StartServiceByName sm.puri.OSK0 0 >/dev/null 2>&1 || true
    sleep 1
fi
check_exe phosh-osk-stevia /opt/omnipha/bin/phosh-osk-stevia
EOF
}

WAIT_TRIES="${P3S_OMNIPHA_WAIT_TRIES:-30}"
FOUND=0
for _ in $(seq 1 "${WAIT_TRIES}"); do
    if verify_procs; then
        FOUND=1
        break
    fi
    sleep "${P3S_OMNIPHA_POLL_SECS:-1}"
done
if [ "${FOUND}" != "1" ]; then
    echo "ERROR: Omnipha processes failed to start under /opt/omnipha/ within ${WAIT_TRIES} polls" >&2
    exit 1
fi

if [ "${SOAK_SECS}" -gt 0 ]; then
    echo "Soaking for ${SOAK_SECS}s..."
    sleep "${SOAK_SECS}"
    verify_procs
fi

echo "Collecting touchscreen IRQ & D-Bus OSK snapshot..."
remote 'grep -iE "touch|fts|sec_ts|synaptics|goodix" /proc/interrupts | head -n 5 || true'
remote 'USER_UID=$(id -u rescue); sudo -u rescue XDG_RUNTIME_DIR="/run/user/${USER_UID}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${USER_UID}/bus" gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.GetNameOwner sm.puri.OSK0 || true'

ARMED_ROLLBACK=0
echo "PASS: /opt/omnipha active and verified on ${HOST}"
