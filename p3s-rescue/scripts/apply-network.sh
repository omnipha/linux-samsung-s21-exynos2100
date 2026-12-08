#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Provision hostname (mb011) and NetworkManager Wi-Fi profile on running mb011
# over USB gadget SSH without storing any WLAN SSID/PSK in the repository.
#
# Usage:
#   p3s-rescue/scripts/apply-network.sh [HOST_NM_CONNECTION]

set -euo pipefail

TARGET_HOST="${P3S_HOST:-172.16.42.2}"
CONN_NAME="${1:-}"

if [ -z "${CONN_NAME}" ]; then
    CONN_NAME=$(nmcli -t -f TYPE,NAME connection show --active | sed -n 's/^802-11-wireless://p' | head -n 1)
fi

if [ -z "${CONN_NAME}" ]; then
    echo "error: no active 802-11-wireless NetworkManager connection found on host" >&2
    exit 1
fi

KNOWN_HOSTS=$(mktemp)
trap 'rm -f "${KNOWN_HOSTS}"' EXIT

SSH_OPTS=(
    -o BatchMode=yes
    -o ConnectTimeout=8
    -o StrictHostKeyChecking=accept-new
    -o UserKnownHostsFile="${KNOWN_HOSTS}"
)
if [ -r "${HOME}/.ssh/id_ed25519" ]; then
    SSH_OPTS+=(-i "${HOME}/.ssh/id_ed25519")
fi

python3 - "${CONN_NAME}" <<'PY' | ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" '
set -euo pipefail
umask 077

mkdir -p /etc/NetworkManager/system-connections
chmod 0755 /etc/NetworkManager/system-connections

NM_PATH="/etc/NetworkManager/system-connections/mindstorms.nmconnection"
EXISTING_UUID=$(sed -n "s/^uuid=//p" "${NM_PATH}" 2>/dev/null | head -n 1 || true)

cat > "${NM_PATH}"
if [ -n "${EXISTING_UUID}" ]; then
    sed -i "s/^uuid=.*/uuid=${EXISTING_UUID}/" "${NM_PATH}"
fi
chmod 0600 "${NM_PATH}"
chown root:root "${NM_PATH}"

hostnamectl set-hostname mb011 2>/dev/null || {
    printf "mb011\n" > /etc/hostname
    hostname mb011
}
sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\tmb011/" /etc/hosts
grep -q "^127\.0\.1\.1[[:space:]]" /etc/hosts || printf "127.0.1.1\tmb011\n" >> /etc/hosts

nmcli connection reload

printf "hostname=%s\n" "$(hostname)"
printf "profile=%s\n" "$(nmcli -g connection.id connection show mindstorms)"
printf "autoconnect=%s\n" "$(nmcli -g connection.autoconnect connection show mindstorms)"
printf "cloned-mac-address=%s\n" "$(nmcli -g 802-11-wireless.cloned-mac-address connection show mindstorms)"
'
import subprocess
import sys
import uuid

conn_name = sys.argv[1]


def nm_get(secret, field):
    base = ["nmcli"]
    if secret:
        base.append("-s")
    for prefix in ([], ["sudo", "-n"]):
        res = subprocess.run(
            prefix + base + ["-g", field, "connection", "show", conn_name],
            capture_output=True,
            text=True,
        )
        val = res.stdout.strip()
        if res.returncode == 0 and val:
            return val
    return ""


ssid = nm_get(False, "802-11-wireless.ssid")
if not ssid:
    sys.exit(f"error: failed to read 802-11-wireless.ssid from host profile '{conn_name}'")

psk = nm_get(True, "802-11-wireless-security.psk")
if not psk:
    sys.exit(f"error: failed to read 802-11-wireless-security.psk from host profile '{conn_name}'")

sys.stdout.write(
    f"[connection]\n"
    f"id=mindstorms\n"
    f"uuid={uuid.uuid4()}\n"
    f"type=wifi\n"
    f"autoconnect=true\n\n"
    f"[wifi]\n"
    f"mode=infrastructure\n"
    f"ssid={ssid}\n"
    f"cloned-mac-address=permanent\n\n"
    f"[wifi-security]\n"
    f"key-mgmt=wpa-psk\n"
    f"psk={psk}\n\n"
    f"[ipv4]\n"
    f"method=auto\n"
    f"dhcp-hostname=mb011\n"
    f"dhcp-send-hostname=yes\n\n"
    f"[ipv6]\n"
    f"method=auto\n"
)
PY
