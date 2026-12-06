#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Supervisor hardware test runner for Issue #48 (UFS RW on sda + 3x 6 GiB
# parallel read+write stress + 10 min stability + persistence check).
#
# Usage (run by supervisor against a booted v18+ p3s-rescue device):
#   p3s-rescue/scripts/test-ufs-rw.sh --confirm-userdata-wipe [--host 172.16.42.2] [--soak-seconds 600]
#   p3s-rescue/scripts/test-ufs-rw.sh --verify-persist <sha256> [--persist-offset-mib 18432] [--host 172.16.42.2]

set -euo pipefail

HOST="${P3S_SSH_HOST:-172.16.42.2}"
USER="${P3S_SSH_USER:-rescue}"
SOAK_SECONDS=600
CONFIRM_WIPE=0
VERIFY_PERSIST=""
PERSIST_OFFSET_MIB=18432
LOGDIR="${P3S_LOGDIR:-/tmp/p3s-ufs-rw-test}"

while [ $# -gt 0 ]; do
    case "$1" in
        --confirm-userdata-wipe) CONFIRM_WIPE=1; shift ;;
        --verify-persist) VERIFY_PERSIST="$2"; shift 2 ;;
        --persist-offset-mib) PERSIST_OFFSET_MIB="$2"; shift 2 ;;
        --host) HOST="$2"; shift 2 ;;
        --user) USER="$2"; shift 2 ;;
        --soak-seconds) SOAK_SECONDS="$2"; shift 2 ;;
        --logdir) LOGDIR="$2"; shift 2 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

if [ "${CONFIRM_WIPE}" -eq 0 ] && [ -z "${VERIFY_PERSIST}" ]; then
    echo "ERROR: pass --confirm-userdata-wipe or --verify-persist <sha256>" >&2
    exit 2
fi

mkdir -p "${LOGDIR}"
# Initramfs dropbear generates a fresh ephemeral hostkey per boot; reset KH
# at start of invocation so --verify-persist after reboot succeeds while still
# pinning the hostkey during the run.
KH="${LOGDIR}/known_hosts"
rm -f "${KH}" "${LOGDIR}/monitor.fail"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="${KH}")

if [ -n "${VERIFY_PERSIST}" ]; then
    ssh "${SSH_OPTS[@]}" "${USER}@${HOST}" \
        "sudo -n /usr/sbin/p3s-ufs-stress --verify-persist '${VERIFY_PERSIST}' --persist-offset-mib '${PERSIST_OFFSET_MIB}'" \
        | tee "${LOGDIR}/persist-verify.log"
    exit 0
fi

echo "=== Issue #48 UFS RW stress + 10-min USB/SSH stability (${USER}@${HOST}) ==="
ssh "${SSH_OPTS[@]}" "${USER}@${HOST}" "uname -a; uptime; sudo -n id; ls -l /dev/block/by-name/userdata" \
    | tee "${LOGDIR}/precheck.log"

# Monitor USB/SSH responsiveness in background during UFS load
MONITOR_STOP="${LOGDIR}/stop-monitor"
rm -f "${MONITOR_STOP}"
(
    while [ ! -f "${MONITOR_STOP}" ]; do
        if ! ping -c 1 -W 2 "${HOST}" >/dev/null 2>&1; then
            echo "FAIL: USB NCM ping lost at $(date -Iseconds)" | tee -a "${LOGDIR}/monitor.log" > "${LOGDIR}/monitor.fail"
            exit 1
        fi
        sleep 2
    done
) &
MON_PID=$!
trap 'touch "${MONITOR_STOP}"; wait "${MON_PID}" 2>/dev/null || true' EXIT

ssh "${SSH_OPTS[@]}" "${USER}@${HOST}" \
    "sudo -n /usr/sbin/p3s-ufs-stress --confirm-userdata-wipe --streams 3 --chunk-mib 6144" \
    | tee "${LOGDIR}/stress.log"

if [ "${SOAK_SECONDS}" -gt 0 ]; then
    echo "=== Soaking USB/SSH + dmesg clean check for ${SOAK_SECONDS}s ==="
    START=$(date +%s)
    while [ $(( $(date +%s) - START )) -lt "${SOAK_SECONDS}" ]; do
        ssh "${SSH_OPTS[@]}" "${USER}@${HOST}" "uptime >/dev/null"
        sleep 15
    done
fi

touch "${MONITOR_STOP}"
wait "${MON_PID}" || { echo "FAIL: USB NCM ping monitor failed" >&2; exit 1; }
if [ -e "${LOGDIR}/monitor.fail" ]; then
    cat "${LOGDIR}/monitor.fail" >&2
    exit 1
fi

ssh "${SSH_OPTS[@]}" "${USER}@${HOST}" \
    "sudo -n dmesg > /tmp/dmesg-issue48.txt && grep -E 'saved_err|OCS_|SYSTEM_BUS_FATAL_ERROR|rcu.*stall|Oops|Kernel panic|Call trace|I/O error' /tmp/dmesg-issue48.txt || echo 'DMESG_CLEAN'; cat /tmp/dmesg-issue48.txt" \
    > "${LOGDIR}/dmesg-full.log"

if ! grep -q "DMESG_CLEAN" "${LOGDIR}/dmesg-full.log"; then
    echo "FAIL: error found in dmesg (see ${LOGDIR}/dmesg-full.log)" >&2
    exit 1
fi

echo "PASS: Issue #48 stress + ${SOAK_SECONDS}s soak complete. Logs in ${LOGDIR}"
grep -E 'PERSIST_OFFSET_MIB=|PERSIST_SHA256=' "${LOGDIR}/stress.log" || true
