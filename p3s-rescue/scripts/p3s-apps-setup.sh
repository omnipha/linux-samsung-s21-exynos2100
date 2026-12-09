#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Install and verify the minimal GTK4/libadwaita app set on a live p3s device
# over SSH:
#   - gnome-console (kgx / org.gnome.Console.desktop)
#   - nautilus (nautilus / org.gnome.Nautilus.desktop)
#   - epiphany-browser (epiphany / org.gnome.Epiphany.desktop)
#   - phosh-mobile-settings (phosh-mobile-settings / mobi.phosh.MobileSettings.desktop)
#   - gnome-control-center (gnome-control-center / org.gnome.Settings.desktop)
#   - gnome-text-editor (gnome-text-editor / org.gnome.TextEditor.desktop)
#   - gnome-calculator (gnome-calculator / org.gnome.Calculator.desktop)
#   - gnome-clocks (gnome-clocks / org.gnome.clocks.desktop)
#
# Usage:
#   p3s-rescue/scripts/p3s-apps-setup.sh [--host IP] [--user NAME]
#     [--screenshot LOCAL_PNG] [--skip-install] [--known-hosts PATH] [--dry-run]

set -euo pipefail

HOST="${P3S_SSH_HOST:-192.168.178.155}"
USER="${P3S_SSH_USER:-rescue}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
SCREENSHOT_LOCAL=""
SKIP_INSTALL=0
DRY_RUN=0
MIN_FREE_MIB="${P3S_APPS_MIN_FREE_MIB:-1500}"
LAUNCH_HOLD_SECS="${P3S_APPS_HOLD_SECS:-2}"
SSH_CMD="${P3S_SSH_CMD:-ssh}"

APPS_PACKAGES=(
    gnome-console
    nautilus
    epiphany-browser
    phosh-mobile-settings
    gnome-control-center
    gnome-text-editor
    gnome-calculator
    gnome-clocks
)

# Spec format: "<desktop_id>|<binary_path>"
APP_SPECS=(
    "org.gnome.Console.desktop|/usr/bin/kgx"
    "org.gnome.Nautilus.desktop|/usr/bin/nautilus"
    "org.gnome.Epiphany.desktop|/usr/bin/epiphany"
    "mobi.phosh.MobileSettings.desktop|/usr/bin/phosh-mobile-settings"
    "org.gnome.Settings.desktop|/usr/bin/gnome-control-center"
    "org.gnome.TextEditor.desktop|/usr/bin/gnome-text-editor"
    "org.gnome.Calculator.desktop|/usr/bin/gnome-calculator"
    "org.gnome.clocks.desktop|/usr/bin/gnome-clocks"
)

usage() {
    sed -n '2,20p' "$0"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --host) HOST="$2"; shift 2 ;;
        --user) USER="$2"; shift 2 ;;
        --known-hosts) KNOWN_HOSTS="$2"; shift 2 ;;
        --screenshot) SCREENSHOT_LOCAL="$2"; shift 2 ;;
        --skip-install) SKIP_INSTALL=1; shift ;;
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

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "DRY-RUN host=${USER}@${HOST} skip_install=${SKIP_INSTALL} min_free_mib=${MIN_FREE_MIB}"
    echo "DRY-RUN packages: ${APPS_PACKAGES[*]}"
    echo "DRY-RUN specs: ${APP_SPECS[*]}"
    if [ -n "${SCREENSHOT_LOCAL}" ]; then
        echo "DRY-RUN screenshot=${SCREENSHOT_LOCAL}"
    fi
    exit 0
fi

# 1. Pre-flight: check / free space >= MIN_FREE_MIB before installing ~450 MiB of packages
FREE_MIB=$(run_ssh "df -Pm / | awk 'NR==2 {print \$4}'")
case "${FREE_MIB}" in
    ''|*[!0-9]*)
        echo "ERROR: unable to determine free disk space on ${HOST} (got '${FREE_MIB}')" >&2
        exit 1
        ;;
esac
echo "Target / free space: ${FREE_MIB} MiB (minimum required: ${MIN_FREE_MIB} MiB)"
if [ "${SKIP_INSTALL}" -eq 0 ] && [ "${FREE_MIB}" -lt "${MIN_FREE_MIB}" ]; then
    echo "ERROR: insufficient free space on /: ${FREE_MIB} MiB < ${MIN_FREE_MIB} MiB" >&2
    exit 1
fi

# 2. Install packages (--no-install-recommends)
if [ "${SKIP_INSTALL}" -eq 0 ]; then
    echo "Installing minimal GTK4/libadwaita app set on ${HOST}..."
    run_ssh "sudo -n apt-get update -qq && sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ${APPS_PACKAGES[*]}"
fi

# 3. Verify .desktop files, capture deck app-grid screenshot via grim, and test launching each app
SPEC_ARG=$(printf '%s,' "${APP_SPECS[@]}")
SPEC_ARG="${SPEC_ARG%,}"
REMOTE_SHOT="/tmp/p3s-apps-grid-$$.png"

run_ssh "SPEC_ARG='${SPEC_ARG}' REMOTE_SHOT='${REMOTE_SHOT}' HOLD='${LAUNCH_HOLD_SECS}' bash -s" <<'EOS'
set -euo pipefail

UID_NUM=$(id -u)
RT_DIR="/run/user/${UID_NUM}"
WL_SOCK=$(find "${RT_DIR}" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
if [ -z "${WL_SOCK}" ]; then
    echo "ERROR: no Wayland socket under ${RT_DIR}" >&2
    exit 1
fi
export XDG_RUNTIME_DIR="${RT_DIR}"
export WAYLAND_DISPLAY="$(basename "${WL_SOCK}")"
if [ -S "${RT_DIR}/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=${RT_DIR}/bus"
fi

# Mirror compositor/shell GSK/GL env if present in running shell
SHELL_PID=$(pgrep -x 'deck|phosh' 2>/dev/null | head -n1 || true)
if [ -n "${SHELL_PID}" ] && [ -r "/proc/${SHELL_PID}/environ" ]; then
    while IFS='=' read -r k v; do
        case "$k" in
            GSK_RENDERER|LIBGL_ALWAYS_SOFTWARE|GDK_BACKEND|XDG_DATA_DIRS|XDG_CURRENT_DESKTOP)
                export "$k=$v"
                ;;
        esac
    done < <(tr '\0' '\n' < "/proc/${SHELL_PID}/environ" 2>/dev/null || true)
fi

IFS=',' read -r -a SPECS <<< "${SPEC_ARG}"

# Check every .desktop exists and is visible in /usr/share/applications (not Hidden/NoDisplay)
for entry in "${SPECS[@]}"; do
    desk="${entry%%|*}"
    desk_path="/usr/share/applications/${desk}"
    if [ ! -f "${desk_path}" ]; then
        echo "ERROR: missing desktop entry ${desk_path}" >&2
        exit 1
    fi
    if grep -Eiq '^(Hidden|NoDisplay)=true$' "${desk_path}"; then
        echo "ERROR: ${desk_path} has Hidden/NoDisplay=true" >&2
        exit 1
    fi
    echo "DESKTOP_OK ${desk_path}"
done

# Capture deck overview / app-grid screenshot
if command -v grim >/dev/null 2>&1; then
    grim "${REMOTE_SHOT}"
    ls -lh "${REMOTE_SHOT}"
else
    echo "WARN: grim not found on device; skipping screenshot capture" >&2
fi

# Launch each app headless under active Wayland session, verify /proc/<pid>/exe, then clean up
for entry in "${SPECS[@]}"; do
    desk="${entry%%|*}"
    bin="${entry#*|}"
    if [ ! -x "${bin}" ]; then
        echo "ERROR: missing executable ${bin} for ${desk}" >&2
        exit 1
    fi
    "${bin}" >/dev/null 2>&1 &
    app_pid=$!
    sleep "${HOLD}"
    found_pid=""
    if kill -0 "${app_pid}" 2>/dev/null; then
        found_pid="${app_pid}"
    else
        # Some GTK/GApplication apps delegate to an existing or forked primary instance
        for p in /proc/[0-9]*; do
            pid="${p##*/}"
            exe=$(readlink -f "${p}/exe" 2>/dev/null || true)
            if [ "${exe}" = "${bin}" ]; then
                found_pid="${pid}"
                break
            fi
        done
    fi
    if [ -z "${found_pid}" ]; then
        echo "ERROR: app ${bin} (${desk}) failed to stay alive after launch" >&2
        exit 1
    fi
    exe_actual=$(readlink -f "/proc/${found_pid}/exe" 2>/dev/null || true)
    echo "LAUNCH_OK ${desk} bin=${bin} pid=${found_pid} exe=${exe_actual}"
    kill -TERM "${found_pid}" 2>/dev/null || true
    sleep 0.5
    kill -KILL "${found_pid}" 2>/dev/null || true
    wait "${app_pid}" 2>/dev/null || true
done

echo "DF_AFTER=$(df -Pm / | awk 'NR==2 {print $4}') MiB free"
EOS

if [ -n "${SCREENSHOT_LOCAL}" ]; then
    mkdir -p "$(dirname "${SCREENSHOT_LOCAL}")"
    if run_ssh "[ -s '${REMOTE_SHOT}' ] && cat '${REMOTE_SHOT}'" > "${SCREENSHOT_LOCAL}" 2>/dev/null; then
        echo "Saved app-grid screenshot to ${SCREENSHOT_LOCAL}"
    else
        rm -f "${SCREENSHOT_LOCAL}"
        echo "WARN: remote screenshot ${REMOTE_SHOT} was not produced" >&2
    fi
fi
run_ssh "rm -f '${REMOTE_SHOT}'" >/dev/null 2>&1 || true
echo "APPS_SETUP_PASS"
