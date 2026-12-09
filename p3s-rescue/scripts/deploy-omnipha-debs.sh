#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Stage and install Omnipha /usr .deb packages (keel, rudder, deck) onto a
# booted p3s device over SSH via tar-over-SSH + apt-get (replacing Debian
# phoc/phosh/squeekboard cleanly while preserving a full apt rollback path).
#
# Usage:
#   p3s-rescue/scripts/deploy-omnipha-debs.sh [--debs-dir PATH] [--host IP]
#     [--user NAME] [--known-hosts PATH] [--keep-opt-omnipha] [--rollback] [--dry-run]

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
DEBS_DIR="${P3S_OMNIPHA_DEBS_DIR:-/home/gregor/phone-second-life-data/mb011/build/omnipha-debs}"
HOST="${P3S_SSH_HOST:-192.168.178.155}"
USER="${P3S_SSH_USER:-rescue}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
ROLLBACK=0
DRY_RUN=0
KEEP_OPT=0
WAIT_SECS="${P3S_DEPLOY_WAIT_SECS:-25}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
DPKG_DEB_CMD="${P3S_DPKG_DEB_CMD:-dpkg-deb}"
SESSION_SRC="${SCRIPT_DIR}/p3s-phosh-session"

usage() {
    sed -n '2,12p' "$0"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --debs-dir) DEBS_DIR="$2"; shift 2 ;;
        --host) HOST="$2"; shift 2 ;;
        --user) USER="$2"; shift 2 ;;
        --known-hosts) KNOWN_HOSTS="$2"; shift 2 ;;
        --keep-opt-omnipha) KEEP_OPT=1; shift ;;
        --rollback) ROLLBACK=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
    esac
done

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes)
if [ -n "${KNOWN_HOSTS}" ]; then
    mkdir -p "$(dirname "${KNOWN_HOSTS}")"
    chmod 0700 "$(dirname "${KNOWN_HOSTS}")"
    if [ ! -e "${KNOWN_HOSTS}" ]; then
        : > "${KNOWN_HOSTS}"
        chmod 0600 "${KNOWN_HOSTS}"
    fi
    SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="${KNOWN_HOSTS}")
fi

run_ssh() {
    "${SSH_CMD}" "${SSH_OPTS[@]}" "${USER}@${HOST}" "$@"
}

REQUIRED_PREFIXES=(
    keel
    rudder
    rudder-common
    deck
    deck-common
    deck-mobile-tweaks
    deck-plugins
)

collect_debs() {
    local dir="$1"
    [ -d "${dir}" ] || { echo "ERROR: debs dir not found: ${dir}" >&2; return 1; }
    local prefix found=()
    for prefix in "${REQUIRED_PREFIXES[@]}"; do
        local match=""
        match=$(find "${dir}" -maxdepth 1 -type f -name "${prefix}_*.deb" ! -name '*-dbgsym_*.deb' | sort -V | tail -n1 || true)
        if [ -z "${match}" ] || [ ! -r "${match}" ]; then
            echo "ERROR: missing or unreadable required .deb for '${prefix}' in ${dir}" >&2
            return 1
        fi
        "${DPKG_DEB_CMD}" -I "${match}" >/dev/null 2>&1 || {
            echo "ERROR: invalid .deb archive: ${match}" >&2
            return 1
        }
        found+=("$(basename "${match}")")
    done
    # Also include any optional library packages built in the same directory
    local extra
    while IFS= read -r extra; do
        [ -n "${extra}" ] || continue
        local bn
        bn=$(basename "${extra}")
        case " ${found[*]} " in
            *" ${bn} "*) ;;
            *) [ -r "${extra}" ] && found+=("${bn}") ;;
        esac
    done < <(find "${dir}" -maxdepth 1 -type f -name 'libdeck-*.deb' ! -name '*-dbgsym_*.deb' | sort -V || true)
    printf '%s\n' "${found[@]}"
}

sync_session_wrapper() {
    [ -r "${SESSION_SRC}" ] || { echo "ERROR: missing readable ${SESSION_SRC}" >&2; return 1; }
    run_ssh "set -euo pipefail; sudo -n tee /usr/local/bin/p3s-phosh-session >/dev/null && sudo -n chmod 0755 /usr/local/bin/p3s-phosh-session && sudo -n chown 0:0 /usr/local/bin/p3s-phosh-session" < "${SESSION_SRC}"
}

perform_rollback() {
    echo "Rolling back ${USER}@${HOST} to stock Debian phoc/phosh/squeekboard..." >&2
    run_ssh "bash -s" <<'EOS'
set -euo pipefail
sudo -n rm -f /etc/p3s-use-omnipha
sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    phoc phosh phosh-common phosh-mobile-tweaks squeekboard
sudo -n dpkg --purge keel rudder rudder-common deck deck-common deck-mobile-tweaks deck-plugins deck-dev libdeck-0.45-0 libdeck-0.45-dev gir1.2-deck-0-dev 2>/dev/null || true
if [ -d /etc/systemd/user/mobi.phosh.Shell.service.d ]; then
    printf '[Service]\nExecStart=\nExecStart=/usr/libexec/phosh --unlocked\n' | \
        sudo -n tee /etc/systemd/user/mobi.phosh.Shell.service.d/10-p3s-unlocked.conf >/dev/null
fi
sudo -n systemctl restart greetd.service
EOS
    sync_session_wrapper || true
    # Wait for Debian phoc + phosh + squeekboard
    run_ssh "WAIT='${WAIT_SECS}' bash -s" <<'EOS'
set -euo pipefail
deadline=$(( $(date +%s) + WAIT ))
while [ "$(date +%s)" -le "${deadline}" ]; do
    phoc_pid=$(pgrep -x phoc 2>/dev/null | head -n1 || true)
    phosh_pid=$(pgrep -x phosh 2>/dev/null | head -n1 || true)
    if [ -n "${phoc_pid}" ] && [ -n "${phosh_pid}" ]; then
        echo "ROLLBACK_OK phoc_pid=${phoc_pid} phosh_pid=${phosh_pid}"
        exit 0
    fi
    sleep 1
done
echo "ERROR: stock Debian phoc/phosh did not come up after rollback" >&2
exit 1
EOS
}

if [ "${ROLLBACK}" -eq 1 ]; then
    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "DRY-RUN rollback target=${USER}@${HOST}"
        exit 0
    fi
    perform_rollback
    echo "OMNIPHA_DEBS_ROLLBACK_PASS"
    exit 0
fi

DEB_RAW=$(collect_debs "${DEBS_DIR}")
mapfile -t DEB_FILES <<< "${DEB_RAW}"
[ -r "${SESSION_SRC}" ] || { echo "ERROR: missing ${SESSION_SRC}" >&2; exit 1; }

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "DRY-RUN install target=${USER}@${HOST} debs_dir=${DEBS_DIR} keep_opt=${KEEP_OPT}"
    echo "DRY-RUN packages: ${DEB_FILES[*]}"
    exit 0
fi

ROLLBACK_ARMED=0
on_err() {
    local rc=$?
    if [ "${ROLLBACK_ARMED}" -eq 1 ]; then
        echo "WARN: deployment step failed (rc=${rc}); invoking rollback..." >&2
        if ! perform_rollback; then
            echo "ERROR: automatic rollback also failed!" >&2
        fi
    fi
    exit "${rc}"
}
trap on_err ERR

# 1. Pre-flight on device: check sudo & pre-download Debian rollback packages into apt cache
echo "Pre-caching Debian rollback packages on ${HOST}..."
run_ssh "bash -s" <<'EOS'
set -euo pipefail
sudo -n true
sudo -n apt-get update -qq
sudo -n apt-get install -d -y --reinstall --no-install-recommends \
    phoc phosh phosh-common phosh-mobile-tweaks squeekboard >/dev/null
EOS

# 2. Stream verified .deb files to /tmp/omnipha-debs via tar-over-SSH
REMOTE_TMP="/tmp/omnipha-debs-$$"
echo "Streaming ${#DEB_FILES[@]} .deb packages from ${DEBS_DIR} to ${HOST}:${REMOTE_TMP}..."
tar -C "${DEBS_DIR}" -cf - "${DEB_FILES[@]}" | \
    run_ssh "set -euo pipefail; rm -rf '${REMOTE_TMP}' && mkdir -p '${REMOTE_TMP}' && chmod 0755 '${REMOTE_TMP}' && tar -C '${REMOTE_TMP}' -xf - && chmod 0644 '${REMOTE_TMP}'/*.deb"

# 3. Install .deb packages atomically via apt-get and clear legacy /etc/p3s-use-omnipha
ROLLBACK_ARMED=1
echo "Installing Omnipha /usr .deb packages on ${HOST}..."
run_ssh "set -euo pipefail
sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --allow-downgrades '${REMOTE_TMP}'/*.deb
sudo -n rm -f /etc/p3s-use-omnipha
sudo -n mkdir -p /etc/systemd/user/mobi.phosh.Shell.service.d
printf '[Service]\nExecStart=\nExecStart=/usr/libexec/deck --unlocked\n' | \
    sudo -n tee /etc/systemd/user/mobi.phosh.Shell.service.d/10-p3s-unlocked.conf >/dev/null
rm -rf '${REMOTE_TMP}'"
sync_session_wrapper

echo "Restarting greetd.service on ${HOST}..."
run_ssh "sudo -n systemctl restart greetd.service"

# 4. Verify live /usr processes (--unlocked deck, keel, rudder) and DBus OSK owner
run_ssh "WAIT='${WAIT_SECS}' bash -s" <<'EOS'
set -euo pipefail
uid_num=$(id -u)
rt_dir="/run/user/${uid_num}"
deadline=$(( $(date +%s) + WAIT ))

check_exe() {
    local proc="$1" expected="$2" p exe
    p=$(pgrep -x "${proc}" 2>/dev/null | head -n1 || true)
    [ -n "${p}" ] || return 1
    exe=$(readlink -f "/proc/${p}/exe" 2>/dev/null || true)
    [ "${exe}" = "${expected}" ] || return 1
    echo "${p}"
}

while [ "$(date +%s)" -le "${deadline}" ]; do
    keel_pid=$(check_exe keel /usr/bin/keel || true)
    deck_pid=$(check_exe deck /usr/libexec/deck || true)
    rudder_pid=$(check_exe rudder /usr/bin/rudder || true)
    wl_sock=$(find "${rt_dir}" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
    if [ -n "${keel_pid}" ] && [ -n "${deck_pid}" ] && [ -n "${rudder_pid}" ] && [ -n "${wl_sock}" ]; then
        cmdline=$(tr '\0' ' ' < "/proc/${deck_pid}/cmdline" 2>/dev/null || true)
        case "${cmdline}" in
            *--unlocked*) ;;
            *) echo "ERROR: deck cmdline lacks --unlocked: ${cmdline}" >&2; exit 1 ;;
        esac
        osk_owner=$(XDG_RUNTIME_DIR="${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=${rt_dir}/bus" \
            busctl --user get-name-owner sm.puri.OSK0 2>/dev/null || true)
        if [ -n "${osk_owner}" ]; then
            echo "VERIFY_OK keel=${keel_pid} deck=${deck_pid} rudder=${rudder_pid} wayland=$(basename "${wl_sock}") osk=${osk_owner}"
            exit 0
        fi
    fi
    sleep 1
done

echo "ERROR: /usr/bin/keel + /usr/libexec/deck (--unlocked) + /usr/bin/rudder failed verification within ${WAIT}s" >&2
ps -eo pid,comm,args | grep -E 'keel|deck|rudder|phoc|phosh|squeekboard' || true
exit 1
EOS

ROLLBACK_ARMED=0
if [ "${KEEP_OPT}" -eq 0 ]; then
    run_ssh "sudo -n rm -rf /opt/omnipha /run/p3s-omnipha-units" >/dev/null 2>&1 || true
fi

echo "OMNIPHA_DEBS_DEPLOY_PASS"
