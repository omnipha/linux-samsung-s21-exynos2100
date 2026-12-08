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

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --tree) TREE="$2"; shift 2 ;;
        --user) SSH_USER="$2"; shift 2 ;;
        --soak-secs) SOAK_SECS="$2"; shift 2 ;;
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

if [ -z "${HOST}" ]; then
    echo "ERROR: <host> is required" >&2
    usage >&2
    exit 2
fi

LOGDIR="${P3S_LOGDIR:-/tmp/p3s-deploy-omnipha}"
mkdir -p "${LOGDIR}"
KH="${LOGDIR}/known_hosts"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="${KH}")

remote() {
    ssh "${SSH_OPTS[@]}" "${SSH_USER}@${HOST}" "$@"
}

rollback_remote() {
    echo "ROLLBACK: removing /etc/p3s-use-omnipha and restarting greetd on ${HOST}..." >&2
    remote "sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd" || true
}

if [ "${DO_ROLLBACK}" = "1" ]; then
    if [ "${DRY_RUN}" = "1" ]; then
        echo "[DRY-RUN] ssh ${SSH_USER}@${HOST} 'sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd'"
        exit 0
    fi
    rollback_remote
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
    echo "[DRY-RUN] Would rsync ${TREE}/ -> ${SSH_USER}@${HOST}:/tmp/p3s-omnipha-stage/ and install to /opt/omnipha"
    echo "[DRY-RUN] Would install ${SESSION_SRC} -> /usr/local/bin/p3s-phosh-session"
    echo "[DRY-RUN] Would create /etc/p3s-use-omnipha and run: sudo -n systemctl restart greetd"
    echo "[DRY-RUN] Would verify /proc/<pid>/exe under /opt/omnipha/ for phoc, phosh, phosh-osk-stevia and soak ${SOAK_SECS}s"
    echo "[DRY-RUN] On failure, would roll back: rm -f /etc/p3s-use-omnipha && systemctl restart greetd"
    exit 0
fi

for cmd in rsync ssh; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        echo "ERROR: missing required host command: ${cmd}" >&2
        exit 1
    fi
done

rm -f "${KH}"
echo "Syncing ${TREE}/ to ${SSH_USER}@${HOST}:/opt/omnipha ..."
remote "rm -rf /tmp/p3s-omnipha-stage && mkdir -p /tmp/p3s-omnipha-stage"
rsync -a --delete -e "ssh ${SSH_OPTS[*]}" "${TREE}/" "${SSH_USER}@${HOST}:/tmp/p3s-omnipha-stage/"

remote "sudo -n rsync -a --delete /tmp/p3s-omnipha-stage/ /opt/omnipha/ && sudo -n chown -R 0:0 /opt/omnipha && rm -rf /tmp/p3s-omnipha-stage"
remote "sudo -n tee /usr/local/bin/p3s-phosh-session >/dev/null && sudo -n chmod 0755 /usr/local/bin/p3s-phosh-session && sudo -n chown 0:0 /usr/local/bin/p3s-phosh-session" < "${SESSION_SRC}"

ARMED_ROLLBACK=0
on_err() {
    if [ "${ARMED_ROLLBACK}" = "1" ]; then
        rollback_remote
    fi
}
trap on_err ERR

echo "Enabling /etc/p3s-use-omnipha and restarting greetd on ${HOST}..."
remote "sudo -n touch /etc/p3s-use-omnipha && sudo -n systemctl restart greetd"
ARMED_ROLLBACK=1

verify_procs() {
    remote 'bash -s' <<'EOF'
set -euo pipefail
check_exe() {
    local name="$1" expected="$2" pid exe
    for pid in $(pgrep -x "${name}" || true); do
        exe=$(readlink -f "/proc/${pid}/exe" 2>/dev/null || true)
        if [ "${exe}" = "${expected}" ]; then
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

FOUND=0
for _ in $(seq 1 30); do
    if verify_procs; then
        FOUND=1
        break
    fi
    sleep 1
done
if [ "${FOUND}" != "1" ]; then
    echo "ERROR: Omnipha processes failed to start under /opt/omnipha/ within 30s" >&2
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
