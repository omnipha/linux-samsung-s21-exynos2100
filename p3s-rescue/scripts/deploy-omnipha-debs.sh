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

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
DEBS_DIR="${P3S_OMNIPHA_DEBS_DIR:-/home/gregor/phone-second-life-data/mb011/build/omnipha-debs}"
HOST="${P3S_SSH_HOST:-192.168.178.155}"
USER="${P3S_SSH_USER:-rescue}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
ROLLBACK=0
DRY_RUN=0
KEEP_OPT=0
WAIT_SECS="${P3S_VERIFY_WAIT:-${P3S_DEPLOY_WAIT_SECS:-45}}"
MIN_FREE_MIB="${P3S_DEPLOY_MIN_FREE_MIB:-300}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"
DPKG_DEB_CMD="${P3S_DPKG_DEB_CMD:-dpkg-deb}"
SHA256_CMD="${P3S_SHA256_CMD:-sha256sum}"
SESSION_SRC="${SCRIPT_DIR}/p3s-phosh-session"

EXPECTED_KEEL_EXE="${P3S_EXPECTED_KEEL_EXE:-/usr/bin/keel}"
EXPECTED_DECK_EXE="${P3S_EXPECTED_DECK_EXE:-/usr/libexec/deck}"
EXPECTED_RUDDER_EXE="${P3S_EXPECTED_RUDDER_EXE:-/usr/bin/rudder}"
EXPECTED_PHOC_EXE="${P3S_EXPECTED_PHOC_EXE:-/usr/bin/phoc}"
EXPECTED_PHOSH_EXE="${P3S_EXPECTED_PHOSH_EXE:-/usr/libexec/phosh}"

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

case "${MIN_FREE_MIB}" in
    ''|*[!0-9]*) echo "ERROR: invalid P3S_DEPLOY_MIN_FREE_MIB='${MIN_FREE_MIB}'" >&2; exit 2 ;;
esac
case "${WAIT_SECS}" in
    ''|*[!0-9]*) echo "ERROR: invalid P3S_VERIFY_WAIT / P3S_DEPLOY_WAIT_SECS='${WAIT_SECS}'" >&2; exit 2 ;;
esac

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes)
if [ -n "${KNOWN_HOSTS}" ] && [ "${DRY_RUN}" -eq 0 ]; then
    mkdir -p "$(dirname "${KNOWN_HOSTS}")"
    chmod 0700 "$(dirname "${KNOWN_HOSTS}")"
    if [ ! -e "${KNOWN_HOSTS}" ]; then
        : > "${KNOWN_HOSTS}"
        chmod 0600 "${KNOWN_HOSTS}"
    fi
    SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="${KNOWN_HOSTS}")
elif [ -n "${KNOWN_HOSTS}" ]; then
    SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="${KNOWN_HOSTS}")
fi

run_ssh() {
    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "ERROR: SSH attempted during --dry-run" >&2
        return 1
    fi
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

verify_sha256sums() {
    local dir="$1"
    shift
    local sums_file="${dir}/SHA256SUMS"
    [ -e "${sums_file}" ] || return 0
    [ -r "${sums_file}" ] || { echo "ERROR: unreadable SHA256SUMS: ${sums_file}" >&2; return 1; }

    declare -A expected_hashes=()
    local line hash fname clean_name
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
            ''|'#'*) continue ;;
        esac
        if [[ "${line}" =~ ^([0-9A-Fa-f]{64})[[:space:]]+\*?(.+)$ ]]; then
            hash="${BASH_REMATCH[1],,}"
            fname="${BASH_REMATCH[2]}"
            clean_name="${fname#./}"
        else
            echo "ERROR: malformed line in ${sums_file}: ${line}" >&2
            return 1
        fi
        # Listed-but-missing must fail closed; extra unlisted files on disk are ignored.
        if [ ! -f "${dir}/${clean_name}" ] || [ ! -r "${dir}/${clean_name}" ]; then
            echo "ERROR: SHA256SUMS lists missing or unreadable file: ${clean_name}" >&2
            return 1
        fi
        expected_hashes["${clean_name}"]="${hash}"
    done < "${sums_file}"

    # Verify every file listed in SHA256SUMS AND every selected .deb present in SHA256SUMS.
    local target actual
    for target in "${!expected_hashes[@]}"; do
        actual=$("${SHA256_CMD}" "${dir}/${target}" | awk '{print tolower($1)}')
        if [ "${actual}" != "${expected_hashes[${target}]}" ]; then
            echo "ERROR: SHA256 mismatch for ${target} (expected ${expected_hashes[${target}]}, got ${actual})" >&2
            return 1
        fi
    done

    local sel
    for sel in "$@"; do
        if [ -z "${expected_hashes[${sel}]:-}" ]; then
            echo "ERROR: selected package not listed in ${sums_file}: ${sel}" >&2
            return 1
        fi
    done
    return 0
}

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
    # Include any optional library packages built in the same directory
    local extra
    while IFS= read -r extra; do
        [ -n "${extra}" ] || continue
        local bn
        bn=$(basename "${extra}")
        case " ${found[*]} " in
            *" ${bn} "*) ;;
            *) [ -r "${extra}" ] && found+=("${bn}") ;;
        esac
    done < <(find "${dir}" -maxdepth 1 -type f -name 'libdeck-*.deb' ! -name '*-dbgsym_*.deb' ! -name '*-dev_*.deb' | sort -V || true)

    verify_sha256sums "${dir}" "${found[@]}" || return 1
    printf '%s\n' "${found[@]}"
}

sync_session_wrapper() {
    [ -r "${SESSION_SRC}" ] || { echo "ERROR: missing readable ${SESSION_SRC}" >&2; return 1; }
    run_ssh "set -Eeuo pipefail; sudo -n tee /usr/local/bin/p3s-phosh-session >/dev/null && sudo -n chmod 0755 /usr/local/bin/p3s-phosh-session && sudo -n chown 0:0 /usr/local/bin/p3s-phosh-session" < "${SESSION_SRC}"
}

# Shared remote /proc/<pid>/exe matcher (avoids 15-char task comm truncation).
# Args: check_exe <expected_exe> [required_cmdline_arg]
PROC_CHECK_HELPER='
check_exe() {
    local expected="$1" require_arg="${2:-}" proc_dir="${P3S_PROC_DIR:-/proc}"
    local proc_exe exe pid
    for proc_exe in "${proc_dir}"/[0-9]*/exe; do
        [ -e "${proc_exe}" ] || continue
        exe=$(readlink -f "${proc_exe}" 2>/dev/null || true)
        if [ "${exe}" = "${expected}" ]; then
            pid=${proc_exe#"${proc_dir}/"}
            pid=${pid%/exe}
            if [ -n "${require_arg}" ]; then
                if [ ! -r "${proc_dir}/${pid}/cmdline" ] \
                   || ! tr "\0" "\n" < "${proc_dir}/${pid}/cmdline" | grep -qxF -- "${require_arg}"; then
                    return 1
                fi
            fi
            echo "${pid}"
            return 0
        fi
    done
    return 1
}
'

perform_rollback() {
    echo "Rolling back ${USER}@${HOST} to stock Debian phoc/phosh/squeekboard..." >&2
    # 1) Reinstall stock Debian packages while removing Omnipha packages (including deck-, so apt
    #    does not pull Debian's unrelated 'deck' package offline/online). Tolerates already-newest.
    # 2) Purge any remaining config-files/extra Omnipha packages.
    # 3) Remove /etc/p3s-use-omnipha and any deck-pointing 10-p3s-unlocked.conf drop-ins BEFORE greetd restart.
    run_ssh "bash -s" <<'EOS'
set -Eeuo pipefail
sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall --no-install-recommends \
    phoc phosh phosh-common phosh-mobile-tweaks squeekboard \
    keel- rudder- rudder-common- deck- deck-common- deck-mobile-tweaks- deck-plugins-

to_purge=()
for pkg in keel rudder rudder-common deck deck-common deck-mobile-tweaks deck-plugins deck-dev deck-doc rudder-doc rudder-uim libdeck-0.45-0 libdeck-0.45-dev gir1.2-deck-0-dev; do
    if dpkg-query -W -f='${Status}\n' "${pkg}" 2>/dev/null | grep -Eq ' (installed|config-files)$'; then
        to_purge+=("${pkg}")
    fi
done
if [ "${#to_purge[@]}" -gt 0 ]; then
    sudo -n dpkg --purge "${to_purge[@]}"
fi

sudo -n rm -f /etc/p3s-use-omnipha
for dropin in /etc/systemd/user/mobi.phosh.Shell.service.d/10-p3s-unlocked.conf \
              /etc/systemd/user/deck.service.d/10-p3s-unlocked.conf; do
    if [ -f "${dropin}" ] && grep -q 'deck' "${dropin}" 2>/dev/null; then
        sudo -n rm -f "${dropin}"
    fi
done
sudo -n rm -rf /run/p3s-omnipha-units
EOS

    # 4) Restore repo p3s-phosh-session BEFORE restarting greetd.
    sync_session_wrapper

    # 5) Restart greetd after flag/drop-ins/session wrapper are restored.
    run_ssh "sudo -n systemctl restart greetd.service"

    # 6) Verify stock phoc + phosh via exact /proc/<pid>/exe scan.
    run_ssh "WAIT='${WAIT_SECS}' EXPECTED_PHOC='${EXPECTED_PHOC_EXE}' EXPECTED_PHOSH='${EXPECTED_PHOSH_EXE}' P3S_PROC_DIR='${P3S_PROC_DIR:-/proc}' bash -s" <<EOS
set -Eeuo pipefail
${PROC_CHECK_HELPER}
deadline=\$(( \$(date +%s) + WAIT ))
while [ "\$(date +%s)" -le "\${deadline}" ]; do
    phoc_pid=\$(check_exe "\${EXPECTED_PHOC}" || true)
    phosh_pid=\$(check_exe "\${EXPECTED_PHOSH}" || true)
    if [ -n "\${phoc_pid}" ] && [ -n "\${phosh_pid}" ]; then
        echo "ROLLBACK_OK phoc_pid=\${phoc_pid} phosh_pid=\${phosh_pid}"
        exit 0
    fi
    sleep 1
done
echo "ERROR: stock Debian \${EXPECTED_PHOC} + \${EXPECTED_PHOSH} did not come up after rollback" >&2
exit 1
EOS
}

if [ "${ROLLBACK}" -eq 1 ]; then
    if [ "${DRY_RUN}" -eq 1 ]; then
        [ -r "${SESSION_SRC}" ] || { echo "ERROR: missing readable ${SESSION_SRC}" >&2; exit 1; }
        echo "DRY-RUN rollback target=${USER}@${HOST} verify_phoc=${EXPECTED_PHOC_EXE} verify_phosh=${EXPECTED_PHOSH_EXE}"
        exit 0
    fi
    perform_rollback
    echo "OMNIPHA_DEBS_ROLLBACK_PASS"
    exit 0
fi

DEB_RAW=$(collect_debs "${DEBS_DIR}")
mapfile -t DEB_FILES <<< "${DEB_RAW}"
[ -r "${SESSION_SRC}" ] || { echo "ERROR: missing readable ${SESSION_SRC}" >&2; exit 1; }

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "DRY-RUN install target=${USER}@${HOST} debs_dir=${DEBS_DIR} keep_opt=${KEEP_OPT} min_free_mib=${MIN_FREE_MIB} verify_wait=${WAIT_SECS}s"
    echo "DRY-RUN verify_exes: ${EXPECTED_KEEL_EXE} ${EXPECTED_DECK_EXE}(--unlocked) ${EXPECTED_RUDDER_EXE}"
    echo "DRY-RUN packages: ${DEB_FILES[*]}"
    exit 0
fi

ROLLBACK_ARMED=0
REMOTE_TMP=""
on_err() {
    local rc=$?
    trap - ERR
    if [ "${ROLLBACK_ARMED}" -eq 1 ]; then
        ROLLBACK_ARMED=0
        echo "WARN: deployment step failed (rc=${rc}); invoking rollback..." >&2
        # Call directly (never under if/!/||/&&) so errexit stays active inside every rollback step.
        perform_rollback
    fi
    exit "${rc}"
}
trap on_err ERR

# 1. Read-only device preflight BEFORE arming rollback:
#    - check sudo -n
#    - check / free space >= MIN_FREE_MIB (fail cleanly before any mutation)
#    - pre-cache Debian rollback packages into /var/cache/apt/archives for offline rollback
echo "Running preflight (free space >= ${MIN_FREE_MIB} MiB & apt rollback cache) on ${HOST}..."
run_ssh "MIN_FREE_MIB='${MIN_FREE_MIB}' bash -s" <<'EOS'
set -Eeuo pipefail
sudo -n true
free_mib=$(df -Pm / | awk 'NR==2 {print $4}')
case "${free_mib}" in
    ''|*[!0-9]*)
        echo "ERROR: unable to determine free space on /: '${free_mib}'" >&2
        exit 1
        ;;
esac
if [ "${free_mib}" -lt "${MIN_FREE_MIB}" ]; then
    echo "ERROR: insufficient free space on /: ${free_mib} MiB < ${MIN_FREE_MIB} MiB required" >&2
    exit 1
fi
echo "PREFLIGHT_DISK_OK free_mib=${free_mib}"
sudo -n apt-get update -qq
sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -d -y --reinstall --no-install-recommends \
    phoc phosh phosh-common phosh-mobile-tweaks squeekboard >/dev/null
EOS

# 2. Arm rollback BEFORE the first mutating device step, then stream verified .deb files.
ROLLBACK_ARMED=1
REMOTE_TMP="/tmp/omnipha-debs-$$"
echo "Streaming ${#DEB_FILES[@]} .deb packages from ${DEBS_DIR} to ${HOST}:${REMOTE_TMP}..."
tar -C "${DEBS_DIR}" -cf - "${DEB_FILES[@]}" | \
    run_ssh "set -Eeuo pipefail; rm -rf '${REMOTE_TMP}' && mkdir -p '${REMOTE_TMP}' && chmod 0755 '${REMOTE_TMP}' && tar -C '${REMOTE_TMP}' -xf - && chmod 0644 '${REMOTE_TMP}'/*.deb"

# 3. Install .deb packages via apt-get (leaving Conflicts/Provides/Replaces resolution to apt cleanly),
#    clear legacy /etc/p3s-use-omnipha, and configure --unlocked drop-in for deck.
echo "Installing Omnipha /usr .deb packages on ${HOST}..."
run_ssh "set -Eeuo pipefail
sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --allow-downgrades '${REMOTE_TMP}'/*.deb
sudo -n rm -f /etc/p3s-use-omnipha
sudo -n mkdir -p /etc/systemd/user/mobi.phosh.Shell.service.d
printf '[Service]\nExecStart=\nExecStart=/usr/libexec/deck --unlocked\n' | \
    sudo -n tee /etc/systemd/user/mobi.phosh.Shell.service.d/10-p3s-unlocked.conf >/dev/null
rm -rf '${REMOTE_TMP}'"
sync_session_wrapper

echo "Restarting greetd.service on ${HOST}..."
run_ssh "sudo -n systemctl restart greetd.service"

# 4. Verify live /usr processes (--unlocked deck, keel, rudder) via /proc/<pid>/exe and DBus OSK owner.
run_ssh "WAIT='${WAIT_SECS}' EXPECTED_KEEL='${EXPECTED_KEEL_EXE}' EXPECTED_DECK='${EXPECTED_DECK_EXE}' EXPECTED_RUDDER='${EXPECTED_RUDDER_EXE}' P3S_PROC_DIR='${P3S_PROC_DIR:-/proc}' bash -s" <<EOS
set -Eeuo pipefail
${PROC_CHECK_HELPER}
uid_num=\$(id -u)
rt_dir="/run/user/\${uid_num}"
deadline=\$(( \$(date +%s) + WAIT ))

while [ "\$(date +%s)" -le "\${deadline}" ]; do
    keel_pid=\$(check_exe "\${EXPECTED_KEEL}" || true)
    deck_pid=\$(check_exe "\${EXPECTED_DECK}" "--unlocked" || true)
    rudder_pid=\$(check_exe "\${EXPECTED_RUDDER}" || true)
    wl_sock=\$(find "\${rt_dir}" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
    if [ -n "\${keel_pid}" ] && [ -n "\${deck_pid}" ] && [ -n "\${rudder_pid}" ] && [ -n "\${wl_sock}" ]; then
        osk_raw=\$(XDG_RUNTIME_DIR="\${rt_dir}" DBUS_SESSION_BUS_ADDRESS="unix:path=\${rt_dir}/bus" \
            busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s sm.puri.OSK0 2>/dev/null || true)
        osk_owner=""
        if [[ "\${osk_raw}" =~ ^s[[:space:]]+\"([^\"]+)\"\$ ]]; then
            osk_owner="\${BASH_REMATCH[1]}"
        fi
        if [ -n "\${osk_owner}" ]; then
            echo "VERIFY_OK keel=\${keel_pid} deck=\${deck_pid} rudder=\${rudder_pid} wayland=\$(basename "\${wl_sock}") osk=\${osk_owner}"
            exit 0
        fi
    fi
    sleep 1
done

echo "ERROR: \${EXPECTED_KEEL} + \${EXPECTED_DECK} (--unlocked) + \${EXPECTED_RUDDER} failed verification within \${WAIT}s" >&2
echo "=== matching processes ===" >&2
ps -eo pid,comm,args | grep -E 'greetd|keel|deck|rudder|phoc|phosh|squeekboard|p3s-phosh-session|gnome-session' | grep -v grep >&2 || true
echo "=== recent journal (greetd/p3s-phosh-session/keel/deck/rudder) ===" >&2
sudo -n journalctl --no-pager -n 80 --since "-\$((WAIT + 15))s" \
    -u greetd.service -t p3s-phosh-session -t keel -t deck -t rudder >&2 2>/dev/null \
    || journalctl --no-pager -n 80 -u greetd.service -t p3s-phosh-session -t keel >&2 2>/dev/null \
    || true
echo "=== dynamic-link check ===" >&2
for bin in "\${EXPECTED_KEEL}" "\${EXPECTED_DECK}" "\${EXPECTED_RUDDER}"; do
    [ -x "\${bin}" ] || continue
    ldd -r "\${bin}" 2>&1 | grep -E 'not found|undefined symbol' >&2 || true
done
exit 1
EOS

ROLLBACK_ARMED=0
if [ "${KEEP_OPT}" -eq 0 ]; then
    run_ssh "sudo -n rm -rf /opt/omnipha /run/p3s-omnipha-units" >/dev/null 2>&1 || true
fi

echo "OMNIPHA_DEBS_DEPLOY_PASS"
