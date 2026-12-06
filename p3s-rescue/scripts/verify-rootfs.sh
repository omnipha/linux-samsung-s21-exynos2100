#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Verify the p3s Debian trixie arm64 + Phosh rootfs image on the build host.
#
# Usage:
#   p3s-rescue/scripts/verify-rootfs.sh [IMAGE_PATH]

set -uo pipefail
export PATH="/usr/sbin:/sbin:/usr/bin:/bin:${PATH}"

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
RESCUE_DIR=$(cd -- "${SCRIPT_DIR}/.." && pwd)
IMAGE="${1:-${P3S_ROOTFS_OUTDIR:-/home/gregor/phone-second-life-data/mb011/build}/p3s-root.img}"

if [ -n "${P3S_AUTHORIZED_KEYS:-}" ]; then
    AUTHKEYS="${P3S_AUTHORIZED_KEYS}"
elif [ -f "${HOME}/.ssh/authorized_keys" ]; then
    AUTHKEYS="${HOME}/.ssh/authorized_keys"
else
    AUTHKEYS="${HOME}/.ssh/id_ed25519.pub"
fi

PASS=0
FAIL=0
ok()   { echo "PASS: $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
section() { echo; echo "### $*"; }

section "rootfs builder scripts & userdata identification"
for f in "${RESCUE_DIR}/scripts/build-rootfs.sh" \
         "${RESCUE_DIR}/initramfs/usr/sbin/p3s-gadget-init" \
         "${RESCUE_DIR}/initramfs/usr/sbin/p3s-find-userdata"; do
    if [ -x "${f}" ]; then ok "executable: ${f##*/}"; else bad "missing/not executable: ${f}"; fi
done
if ! grep -qE 'psk=[A-Za-z0-9]{4,}|mindstorms' "${RESCUE_DIR}/scripts/build-rootfs.sh"; then
    ok "build-rootfs.sh contains zero hardcoded WLAN PSKs/credentials"
else
    bad "build-rootfs.sh contains hardcoded WLAN profile or PSK"
fi

UD_SIM=$(mktemp -d)
mkdir -p "${UD_SIM}/dev" "${UD_SIM}/sys/class/block/sda34" "${UD_SIM}/sys/class/block/sda13"
: > "${UD_SIM}/dev/sda34"
: > "${UD_SIM}/dev/sda13"
printf 'DEVNAME=sda34\nPARTN=34\nPARTNAME=userdata\nPARTUUID=0fc63daf-8483-4772-8e79-3d69d8477de4\n' > "${UD_SIM}/sys/class/block/sda34/uevent"
printf 'DEVNAME=sda13\nPARTN=13\nPARTNAME=boot\nPARTUUID=52444e41-494f-2044-626f-6f7400000000\n' > "${UD_SIM}/sys/class/block/sda13/uevent"
if P3S_DEV_DIR="${UD_SIM}/dev" P3S_SYSFS_DIR="${UD_SIM}/sys" \
   sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-find-userdata" | grep -q "PARTNAME=userdata PARTUUID=0fc63daf-8483-4772-8e79-3d69d8477de4"; then
    ok "p3s-find-userdata identifies userdata via PARTNAME + GPT PARTUUID"
else
    bad "p3s-find-userdata positive test failed"
fi
printf 'DEVNAME=sda34\nPARTN=34\nPARTNAME=userdata\n' > "${UD_SIM}/sys/class/block/sda34/uevent"
if ! P3S_DEV_DIR="${UD_SIM}/dev" P3S_SYSFS_DIR="${UD_SIM}/sys" \
     sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-find-userdata" >/dev/null 2>&1; then
    ok "p3s-find-userdata rejects entry missing GPT PARTUUID"
else
    bad "p3s-find-userdata failed to require GPT PARTUUID"
fi
rm -rf "${UD_SIM}"

section "ext4 image metadata"
if [ -s "${IMAGE}" ]; then
    ok "exists: ${IMAGE}"
else
    bad "missing rootfs image: ${IMAGE}"
    echo "Summary: ${PASS} passed, ${FAIL} failed"
    exit 1
fi

LABEL=$(e2label "${IMAGE}" 2>/dev/null || true)
if [ "${LABEL}" = "p3s-root" ]; then
    ok "ext4 label is p3s-root"
else
    bad "ext4 label is '${LABEL}', expected p3s-root"
fi

if e2fsck -n -f "${IMAGE}" >/dev/null 2>&1; then
    ok "e2fsck -n clean"
else
    bad "e2fsck -n reported errors"
fi

MNT=$(mktemp -d /tmp/p3s-verify-rootfs.XXXXXX)
cleanup() {
    if mountpoint -q "${MNT}"; then
        sudo -n umount -R "${MNT}" >/dev/null 2>&1 || true
    fi
    rm -rf "${MNT}"
}
trap cleanup EXIT

sudo -n mount -o loop,ro "${IMAGE}" "${MNT}"

section "Debian trixie arm64, user rescue, sudo, key-only SSH"
if grep -q "13" "${MNT}/etc/debian_version" 2>/dev/null || grep -q "trixie" "${MNT}/etc/os-release" 2>/dev/null; then
    ok "OS is Debian trixie (13)"
else
    bad "unexpected OS version in ${MNT}/etc/os-release"
fi
if [ "$(cat "${MNT}/etc/hostname" 2>/dev/null)" = "p3s" ] \
   && grep -q "^LABEL=p3s-root " "${MNT}/etc/fstab"; then
    ok "/etc/hostname=p3s and /etc/fstab mounts LABEL=p3s-root"
else
    bad "hostname or fstab mismatch"
fi
if grep -q "^rescue:x:1000:1000:" "${MNT}/etc/passwd"; then
    ok "user rescue has uid/gid 1000"
else
    bad "user rescue missing or wrong uid/gid"
fi
if [ "$(sudo -n stat -c %a "${MNT}/etc/sudoers.d/90-rescue" 2>/dev/null)" = "440" ] \
   && sudo -n grep -q "^rescue ALL=(ALL:ALL) NOPASSWD: ALL$" "${MNT}/etc/sudoers.d/90-rescue"; then
    ok "passwordless sudo (0440) configured for rescue"
else
    bad "sudoers.d/90-rescue missing or wrong mode"
fi
if sudo -n cmp -s "${AUTHKEYS}" "${MNT}/home/rescue/.ssh/authorized_keys" \
   && sudo -n cmp -s "${AUTHKEYS}" "${MNT}/root/.ssh/authorized_keys" \
   && [ "$(sudo -n stat -c %a "${MNT}/home/rescue/.ssh/authorized_keys")" = "600" ] \
   && [ "$(sudo -n stat -c %a "${MNT}/root/.ssh/authorized_keys")" = "600" ]; then
    ok "authorized_keys (0600) matches host key for rescue and root"
else
    bad "authorized_keys missing or mismatched"
fi
if grep -q "^PasswordAuthentication no$" "${MNT}/etc/ssh/sshd_config.d/p3s-rescue.conf" \
   && grep -q "^PubkeyAuthentication yes$" "${MNT}/etc/ssh/sshd_config.d/p3s-rescue.conf" \
   && grep -q "^PermitRootLogin prohibit-password$" "${MNT}/etc/ssh/sshd_config.d/p3s-rescue.conf" \
   && sudo -n test -s "${MNT}/etc/ssh/ssh_host_ed25519_key"; then
    ok "sshd configured key-only with pre-generated host keys"
else
    bad "sshd key-only config or host keys missing"
fi

section "Phosh, greetd autologin, no lockscreen/PIN, USB gadget"
for bin in usr/bin/phosh-session usr/bin/phoc usr/bin/squeekboard usr/sbin/greetd usr/local/bin/p3s-phosh-session; do
    if [ -x "${MNT}/${bin}" ]; then ok "exists: /${bin}"; else bad "missing: /${bin}"; fi
done
if grep -q 'command = "/usr/local/bin/p3s-phosh-session"' "${MNT}/etc/greetd/config.toml" \
   && grep -q 'user = "rescue"' "${MNT}/etc/greetd/config.toml" \
   && [ -f "${MNT}/var/lib/systemd/linger/rescue" ] \
   && grep -q "Conflicts=getty@tty1.service" "${MNT}/etc/systemd/system/greetd.service.d/after-runtime.conf"; then
    ok "greetd autologin configured for rescue with linger and runtime dir ordering"
else
    bad "greetd autologin or linger config invalid"
fi
if grep -q "mode = 1440x3200" "${MNT}/etc/phosh/phoc.ini" \
   && grep -q "disable-lock-screen=true" "${MNT}/usr/share/glib-2.0/schemas/99_p3s_no_lockscreen.gschema.override" \
   && grep -q "require-unlock=false" "${MNT}/usr/share/glib-2.0/schemas/99_p3s_no_lockscreen.gschema.override" \
   && grep -q "Exec=/usr/libexec/phosh --unlocked" "${MNT}/usr/share/applications/mobi.phosh.Shell.desktop"; then
    ok "Phosh configured for 1440x3200 with lockscreen/PIN disabled"
else
    bad "Phosh mode or lockscreen override invalid"
fi
if [ -x "${MNT}/usr/sbin/p3s-gadget-init" ] \
   && grep -q '172.16.42.2' "${MNT}/usr/sbin/p3s-gadget-init" \
   && grep -q 'NamePolicy=keep kernel' "${MNT}/etc/systemd/network/10-gadget.link" \
   && grep -q 'unmanaged-devices=interface-name:ncm\*' "${MNT}/etc/NetworkManager/conf.d/10-unmanaged-usb.conf"; then
    ok "USB gadget systemd service keeps 172.16.42.2 and kernel names unmanaged by NM"
else
    bad "USB gadget systemd integration invalid"
fi
if [ -x "${MNT}/usr/sbin/p3s-flash-boot" ] \
   && [ -x "${MNT}/usr/sbin/p3s-reboot-recovery" ] \
   && [ -x "${MNT}/usr/sbin/p3s-find-userdata" ]; then
    ok "p3s rescue utilities installed in /usr/sbin/"
else
    bad "missing p3s rescue utilities in /usr/sbin/"
fi

echo
echo "Summary: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
