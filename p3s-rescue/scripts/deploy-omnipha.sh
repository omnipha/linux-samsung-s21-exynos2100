#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Deploy the staged /opt/omnipha (keel/deck/rudder) tree to a booted p3s device
# over SSH, switch p3s-phosh-session via /etc/p3s-use-omnipha, restart greetd,
# verify process paths and stability, and roll back automatically on failure.
#
# Usage:
#   p3s-rescue/scripts/deploy-omnipha.sh <host> [--tree PATH] [--user rescue] \
#       [--transport auto|tar|rsync] [--soak-secs 15] [--dry-run] [--rollback]

set -euo pipefail
export PATH="/usr/sbin:/sbin:/usr/bin:/bin:${PATH}"

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=p3s-data-root.sh
. "${SCRIPT_DIR}/p3s-data-root.sh"
TREE="${P3S_OMNIPHA_TREE:-$(p3s_mb011_path "build/omnipha-opt")}"
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
RSYNC_CMD="${P3S_RSYNC_CMD:-rsync}"
TAR_CMD="${P3S_TAR_CMD:-tar}"
TRANSPORT="${P3S_OMNIPHA_TRANSPORT:-auto}"
SOAK_SECS="${P3S_OMNIPHA_SOAK_SECS:-15}"
DRY_RUN=0
DO_ROLLBACK=0
HOST="${P3S_SSH_HOST:-}"

usage() {
    cat <<'EOF'
Usage: p3s-rescue/scripts/deploy-omnipha.sh <host> [options]
  --tree PATH              Staged /opt/omnipha directory (default: $P3S_OMNIPHA_TREE or mb011/build/omnipha-opt)
  --user USER              SSH username (default: rescue)
  --transport MODE         Transfer mode: auto (default), tar, or rsync
  --soak-secs N            Post-start stability soak in seconds (default: 15)
  --dry-run                Validate local tree and print actions without touching the target
  --rollback               Remove /etc/p3s-use-omnipha and restart greetd on <host>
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
        --transport) require_arg "$@"; TRANSPORT="$2"; shift 2 ;;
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

case "${TRANSPORT}" in
    auto|tar|rsync) ;;
    *)
        echo "ERROR: --transport must be auto, tar, or rsync (got '${TRANSPORT}')" >&2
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
    if ! remote "set -euo pipefail; sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd"; then
        echo "ERROR: remote rollback failed on ${HOST}" >&2
        return 1
    fi
}

if [ "${DO_ROLLBACK}" = "1" ]; then
    if [ "${DRY_RUN}" = "1" ]; then
        echo "[DRY-RUN] ${SSH_CMD} ${SSH_USER}@${HOST} 'sudo -n rm -f /etc/p3s-use-omnipha && sudo -n systemctl restart greetd'"
        exit 0
    fi
    if ! command -v "${SSH_CMD}" >/dev/null 2>&1; then
        echo "ERROR: missing required host command: ${SSH_CMD}" >&2
        exit 1
    fi
    rollback_remote
    echo "PASS: rollback completed on ${HOST}"
    exit 0
fi

SESSION_SRC="${SCRIPT_DIR}/p3s-phosh-session"
if [ ! -r "${SESSION_SRC}" ] || [ ! -x "${SESSION_SRC}" ]; then
    echo "ERROR: missing readable/executable ${SESSION_SRC}" >&2
    exit 1
fi

validate_staged_tree() {
    if [ ! -d "${TREE}" ] || [ ! -r "${TREE}" ] || [ ! -x "${TREE}" ]; then
        echo "ERROR: staged tree missing or unreadable directory: ${TREE}" >&2
        echo "Remediation: ensure ${TREE} exists and run: sudo chmod -R a+rX '${TREE}'" >&2
        return 1
    fi

    local req
    for req in \
        bin/keel \
        bin/rudder \
        bin/deck-session \
        libexec/deck \
        lib/aarch64-linux-gnu/libwayland-server.so.0 \
        share/glib-2.0/schemas/gschemas.compiled \
        share/applications/mobi.phosh.Shell.desktop \
        lib/systemd/user/deck.service; do
        if [ ! -e "${TREE}/${req}" ]; then
            echo "ERROR: staged tree ${TREE} missing required file: ${req}" >&2
            return 1
        fi
        if [ ! -r "${TREE}/${req}" ]; then
            echo "ERROR: staged file not readable by caller: ${TREE}/${req}" >&2
            echo "Remediation: sudo chmod -R a+rX '${TREE}'" >&2
            return 1
        fi
    done

    if ! grep -Eq '^Exec=.*/libexec/deck[[:space:]].*--unlocked([[:space:]]|$)' "${TREE}/share/applications/mobi.phosh.Shell.desktop"; then
        echo "ERROR: staged ${TREE}/share/applications/mobi.phosh.Shell.desktop missing --unlocked" >&2
        return 1
    fi
    if ! grep -Eq '^ExecStart=.*/libexec/deck[[:space:]].*--unlocked([[:space:]]|$)' "${TREE}/lib/systemd/user/deck.service"; then
        echo "ERROR: staged ${TREE}/lib/systemd/user/deck.service missing --unlocked" >&2
        return 1
    fi

    local bad_entries find_rc=0
    bad_entries=$(find "${TREE}" \( \
        \( -type d \( ! -perm -0005 -o ! -readable -o ! -executable \) \) -o \
        \( -type f \( ! -perm -0004 -o ! -readable \) \) -o \
        \( \( -path '*/bin/*' -o -path '*/libexec/*' \) -type f ! -perm -0005 \) \
    \) 2>&1) || find_rc=$?

    if [ "${find_rc}" -ne 0 ] || [ -n "${bad_entries}" ]; then
        echo "ERROR: staged tree ${TREE} contains unreadable or unprivileged-unusable files (session user 'rescue' requires o+r / o+rx):" >&2
        printf '%s\n' "${bad_entries}" | head -n 20 >&2
        echo "Remediation: sudo chmod -R a+rX '${TREE}'" >&2
        return 1
    fi
}

validate_staged_tree

if [ "${DRY_RUN}" = "1" ]; then
    echo "[DRY-RUN] Staged tree verified (readable & world-usable): ${TREE}"
    echo "[DRY-RUN] Transport mode: ${TRANSPORT} (auto probes target rsync/tar before touching /etc/p3s-use-omnipha)"
    echo "[DRY-RUN] Would preserve SSH host keys in ${KH}"
    echo "[DRY-RUN] Would stage ${TREE}/ -> /opt/omnipha on ${SSH_USER}@${HOST} via tar-over-SSH or rsync"
    echo "[DRY-RUN] Would install ${SESSION_SRC} -> /usr/local/bin/p3s-phosh-session"
    echo "[DRY-RUN] Would arm rollback, create /etc/p3s-use-omnipha, and run: sudo -n systemctl restart greetd"
    echo "[DRY-RUN] Would verify /proc/<pid>/exe under /opt/omnipha/ for keel, deck (--unlocked), rudder and soak ${SOAK_SECS}s"
    echo "[DRY-RUN] On failure, would roll back: rm -f /etc/p3s-use-omnipha && systemctl restart greetd"
    exit 0
fi

if ! command -v "${SSH_CMD}" >/dev/null 2>&1; then
    echo "ERROR: missing required host command: ${SSH_CMD}" >&2
    exit 1
fi

echo "Running target preflight on ${SSH_USER}@${HOST} (known_hosts=${KH}) ..."
PREFLIGHT_OUT=""
if ! PREFLIGHT_OUT=$(remote "set -euo pipefail; sudo -n true; printf 'HAVE_RSYNC=%s\nHAVE_TAR=%s\n' \"\$(command -v rsync >/dev/null 2>&1 && echo 1 || echo 0)\" \"\$(command -v tar >/dev/null 2>&1 && echo 1 || echo 0)\""); then
    echo "ERROR: target preflight failed on ${HOST} (check SSH connectivity, host key in ${KH}, and passwordless sudo)" >&2
    exit 1
fi

HAVE_RSYNC=0
HAVE_TAR=0
while IFS='=' read -r k v; do
    case "${k}" in
        HAVE_RSYNC) HAVE_RSYNC="${v}" ;;
        HAVE_TAR) HAVE_TAR="${v}" ;;
    esac
done <<< "${PREFLIGHT_OUT}"

SELECTED_TRANSPORT=""
case "${TRANSPORT}" in
    rsync)
        if ! command -v "${RSYNC_CMD}" >/dev/null 2>&1; then
            echo "ERROR: --transport rsync requested but host lacks ${RSYNC_CMD}" >&2
            exit 1
        fi
        if [ "${HAVE_RSYNC}" != "1" ]; then
            echo "ERROR: target ${HOST} does not have rsync installed (install rsync on target or use default --transport auto / --transport tar)" >&2
            exit 1
        fi
        SELECTED_TRANSPORT="rsync"
        ;;
    tar)
        if ! command -v "${TAR_CMD}" >/dev/null 2>&1; then
            echo "ERROR: --transport tar requested but host lacks ${TAR_CMD}" >&2
            exit 1
        fi
        if [ "${HAVE_TAR}" != "1" ]; then
            echo "ERROR: target ${HOST} does not have tar installed" >&2
            exit 1
        fi
        SELECTED_TRANSPORT="tar"
        ;;
    auto)
        if [ "${HAVE_RSYNC}" = "1" ] && command -v "${RSYNC_CMD}" >/dev/null 2>&1; then
            SELECTED_TRANSPORT="rsync"
        elif [ "${HAVE_TAR}" = "1" ] && command -v "${TAR_CMD}" >/dev/null 2>&1; then
            if [ "${HAVE_RSYNC}" != "1" ]; then
                echo "Preflight: target ${HOST} lacks rsync; falling back to tar-over-SSH transport"
            fi
            SELECTED_TRANSPORT="tar"
        else
            echo "ERROR: no supported transport available (target HAVE_RSYNC=${HAVE_RSYNC} HAVE_TAR=${HAVE_TAR})" >&2
            echo "Remediation: ensure tar (or rsync on both host and target) is installed before retrying" >&2
            exit 1
        fi
        ;;
esac

echo "Syncing ${TREE}/ to ${SSH_USER}@${HOST}:/opt/omnipha via ${SELECTED_TRANSPORT} ..."
if [ "${SELECTED_TRANSPORT}" = "rsync" ]; then
    remote "set -euo pipefail; rm -rf /tmp/p3s-omnipha-stage && mkdir -p /tmp/p3s-omnipha-stage"
    "${RSYNC_CMD}" -a --delete -e "${SSH_CMD} ${SSH_OPTS[*]}" "${TREE}/" "${SSH_USER}@${HOST}:/tmp/p3s-omnipha-stage/"
    remote "set -euo pipefail; sudo -n rsync -a --delete /tmp/p3s-omnipha-stage/ /opt/omnipha/ && sudo -n chown -R 0:0 /opt/omnipha && sudo -n chmod -R a+rX /opt/omnipha && rm -rf /tmp/p3s-omnipha-stage"
else
    remote "set -euo pipefail; rm -rf /tmp/p3s-omnipha-stage && mkdir -p /tmp/p3s-omnipha-stage"
    (
        set -euo pipefail
        "${TAR_CMD}" -C "${TREE}" -cf - . | \
            remote "set -euo pipefail; tar -xf - -C /tmp/p3s-omnipha-stage"
    )
    remote "set -euo pipefail; sudo -n rm -rf /opt/omnipha.new /opt/omnipha.old && sudo -n cp -a /tmp/p3s-omnipha-stage /opt/omnipha.new && sudo -n chown -R 0:0 /opt/omnipha.new && sudo -n chmod -R a+rX /opt/omnipha.new && if [ -e /opt/omnipha ]; then sudo -n mv /opt/omnipha /opt/omnipha.old; fi && sudo -n mv /opt/omnipha.new /opt/omnipha && sudo -n rm -rf /opt/omnipha.old /tmp/p3s-omnipha-stage"
fi

(
    set -euo pipefail
    cat "${SESSION_SRC}" | remote "set -euo pipefail; sudo -n tee /usr/local/bin/p3s-phosh-session >/dev/null && sudo -n chmod 0755 /usr/local/bin/p3s-phosh-session && sudo -n chown 0:0 /usr/local/bin/p3s-phosh-session"
)

echo "Resetting stale per-user /mobi/phosh/osk/scaling override on ${HOST} (best effort)..."
if ! remote "P3S_OSK_RESET=1 P3S_SESSION_USER='${SSH_USER}' P3S_RUNTIME_DIR='${P3S_RUNTIME_DIR:-}' bash -s" <<'EOS'
set -u
if ! command -v dconf >/dev/null 2>&1; then
    echo "OSK_USER_RESET: skipped (dconf not installed)"
    exit 0
fi
session_user="${P3S_SESSION_USER:-rescue}"
uid_num=$(id -u 2>/dev/null || echo "")
if [ -z "${uid_num}" ] || [ "${uid_num}" = "0" ]; then
    uid_num=$(id -u "${session_user}" 2>/dev/null || id -u rescue 2>/dev/null || echo 1000)
fi
rt_dir="${P3S_RUNTIME_DIR:-/run/user/${uid_num}}"
bus_sock="${rt_dir}/bus"
run_as_session() {
    if [ "$(id -u 2>/dev/null || echo 1000)" = "0" ] && id -u "${session_user}" >/dev/null 2>&1; then
        sudo -n -u "${session_user}" env "$@"
    else
        env "$@"
    fi
}
if [ -S "${bus_sock}" ]; then
    if run_as_session XDG_RUNTIME_DIR="${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=${bus_sock}" \
        dconf reset /mobi/phosh/osk/scaling 2>/dev/null; then
        echo "OSK_USER_RESET: reset /mobi/phosh/osk/scaling (${session_user}, uid=${uid_num})"
    else
        echo "OSK_USER_RESET: skipped (dconf reset failed for uid=${uid_num})"
    fi
elif command -v dbus-run-session >/dev/null 2>&1; then
    if run_as_session XDG_RUNTIME_DIR="${rt_dir}" \
        dbus-run-session -- dconf reset /mobi/phosh/osk/scaling 2>/dev/null; then
        echo "OSK_USER_RESET: reset /mobi/phosh/osk/scaling via dbus-run-session (uid=${uid_num})"
    else
        echo "OSK_USER_RESET: skipped (dconf reset failed via dbus-run-session for uid=${uid_num})"
    fi
elif run_as_session XDG_RUNTIME_DIR="${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=${bus_sock}" \
    dconf reset /mobi/phosh/osk/scaling 2>/dev/null; then
    echo "OSK_USER_RESET: reset /mobi/phosh/osk/scaling (uid=${uid_num})"
else
    echo "OSK_USER_RESET: skipped (dconf reset unavailable for uid=${uid_num})"
fi
exit 0
EOS
then
    echo "WARN: per-user OSK scaling reset returned non-zero (best-effort; continuing deploy)" >&2
fi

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
remote "set -euo pipefail; sudo -n touch /etc/p3s-use-omnipha && sudo -n systemctl restart greetd"

verify_procs() {
    remote 'bash -o pipefail -s' <<'EOF'
set -euo pipefail
PROC_DIR="${P3S_PROC_DIR:-/proc}"
check_exe() {
    local name="$1" expected="$2" require_arg="${3:-}" proc_exe pid exe
    for proc_exe in "${PROC_DIR}"/[0-9]*/exe; do
        [ -e "${proc_exe}" ] || continue
        exe=$(readlink -f "${proc_exe}" 2>/dev/null || true)
        if [ "${exe}" = "${expected}" ]; then
            pid=${proc_exe#"${PROC_DIR}/"}
            pid=${pid%/exe}
            if [ -n "${require_arg}" ]; then
                if [ ! -r "${PROC_DIR}/${pid}/cmdline" ] \
                   || ! tr '\0' '\n' < "${PROC_DIR}/${pid}/cmdline" | grep -qxF -- "${require_arg}"; then
                    echo "ERROR: ${name} pid=${pid} (${exe}) missing required arg '${require_arg}' in ${PROC_DIR}/${pid}/cmdline" >&2
                    return 1
                fi
            fi
            echo "${name}:${pid}:${exe}"
            return 0
        fi
    done
    return 1
}
check_exe keel /opt/omnipha/bin/keel
check_exe deck /opt/omnipha/libexec/deck --unlocked
# rudder can be started on-demand via D-Bus or immediately by systemd; trigger/verify D-Bus activation if not already up
if ! check_exe rudder /opt/omnipha/bin/rudder >/dev/null 2>&1; then
    USER_UID=$(id -u rescue)
    sudo -u rescue XDG_RUNTIME_DIR="/run/user/${USER_UID}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${USER_UID}/bus" \
        gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus \
        --method org.freedesktop.DBus.StartServiceByName sm.puri.OSK0 0 >/dev/null 2>&1 || true
    sleep 1
fi
check_exe rudder /opt/omnipha/bin/rudder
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
remote 'set -euo pipefail; grep -iE "touch|fts|sec_ts|synaptics|goodix" /proc/interrupts | head -n 5 || true' </dev/null
remote 'set -euo pipefail; USER_UID=$(id -u rescue); sudo -u rescue XDG_RUNTIME_DIR="/run/user/${USER_UID}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${USER_UID}/bus" gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.GetNameOwner sm.puri.OSK0 || true' </dev/null

ARMED_ROLLBACK=0
echo "PASS: /opt/omnipha active and verified on ${HOST}"
