#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Build a bootable arm64 Debian (trixie) rootfs with Phosh for Samsung Galaxy
# S21 Ultra 5G (SM-G998B, p3s).
#
# Creates an ext4 filesystem image with label 'p3s-root' (default 6 GiB) containing:
#   - systemd, udev, openssh-server, sudo, ca-certificates
#   - Phosh, phoc, squeekboard, gnome-session, fonts
#   - Mesa, libinput, grim
#   - NetworkManager, wpasupplicant, iw, wireless-regdb, bluez, systemd-timesyncd
#   - User 'rescue' (uid 1000) autologin via greetd, NO lock screen, NO PIN
#   - Passwordless sudo for 'rescue' (0440 in /etc/sudoers.d/90-rescue)
#   - Stable host SSH keys, key-only SSH login with operator public key
#   - Persistent USB gadget network (NCM 172.16.42.2, RNDIS 192.168.62.1)
#   - /usr/sbin/p3s-flash-boot, p3s-reboot-recovery, p3s-find-userdata, p3s-ufs-stress
#
# Output:
#   ${OUTDIR}/p3s-root.img (ext4, label p3s-root, default size 6 GiB)

set -euo pipefail
umask 0022
export PATH="/usr/sbin:/sbin:/usr/bin:/bin:${PATH}"

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
RESCUE_DIR=$(cd -- "${SCRIPT_DIR}/.." && pwd)

OUTDIR="${P3S_ROOTFS_OUTDIR:-/home/gregor/phone-second-life-data/mb011/build}"
IMAGE_SIZE_G="${P3S_ROOTFS_SIZE_G:-6}"
IMAGE_NAME="${P3S_ROOTFS_IMAGE_NAME:-p3s-root.img}"
SUITE="${P3S_DEBIAN_SUITE:-trixie}"
MIRROR="${P3S_DEBIAN_MIRROR:-http://deb.debian.org/debian}"

if [ -n "${P3S_AUTHORIZED_KEYS:-}" ]; then
    AUTHKEYS="${P3S_AUTHORIZED_KEYS}"
elif [ -f "${HOME}/.ssh/authorized_keys" ]; then
    AUTHKEYS="${HOME}/.ssh/authorized_keys"
else
    AUTHKEYS="${HOME}/.ssh/id_ed25519.pub"
fi
if [ ! -s "${AUTHKEYS}" ]; then
    echo "ERROR: operator public key not found or empty at ${AUTHKEYS}" >&2
    exit 1
fi

mkdir -p "${OUTDIR}"
IMAGE="${OUTDIR}/${IMAGE_NAME}"
LOG="${OUTDIR}/build-rootfs.log"
: > "${LOG}"

step() {
    echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) :: $*" | tee -a "${LOG}"
}

step "Checking host dependencies"
for cmd in mmdebstrap qemu-aarch64 truncate mkfs.ext4 e2fsck e2label; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: missing required command: $cmd" >&2
        exit 1
    fi
done
if ! sudo -n true 2>/dev/null; then
    echo "ERROR: passwordless sudo (sudo -n) is required for loop mount and mmdebstrap" >&2
    exit 1
fi

if [ "${REUSE_BOOTSTRAP:-0}" = "1" ] && [ -f "${IMAGE}" ]; then
    step "Reusing existing bootstrap image at ${IMAGE}"
else
    step "Creating empty ${IMAGE_SIZE_G}G ext4 image at ${IMAGE}"
    rm -f "${IMAGE}"
    truncate -s "${IMAGE_SIZE_G}G" "${IMAGE}"
    mkfs.ext4 -F -L "p3s-root" -b 4096 -m 1 "${IMAGE}" >> "${LOG}" 2>&1
fi

MNT=$(mktemp -d /tmp/p3s-rootfs-mnt.XXXXXX)
cleanup() {
    step "Cleaning up temporary mount"
    set +e
    if mountpoint -q "${MNT}"; then
        sudo -n umount -R "${MNT}" >> "${LOG}" 2>&1 || true
    fi
    rm -rf "${MNT}"
}
trap cleanup EXIT

step "Mounting image on ${MNT}"
sudo -n mount -o loop "${IMAGE}" "${MNT}"

if [ "${REUSE_BOOTSTRAP:-0}" = "1" ] && [ -f "${MNT}/etc/debian_version" ]; then
    step "Debian base already present (suite $(cat "${MNT}/etc/debian_version" 2>/dev/null || true)), skipping mmdebstrap"
else
    step "Bootstrapping Debian ${SUITE} (arm64) with mmdebstrap"
    PACKAGES=(
        # Base system
        systemd systemd-sysv udev dbus-broker dconf-cli
        sudo openssh-server ca-certificates curl nano less procps psmisc iproute2 e2fsprogs python3 libglib2.0-bin
        # Display & Phosh
        phosh phoc squeekboard phosh-mobile-tweaks gnome-session-bin gnome-settings-daemon greetd librsvg2-common gnome-backgrounds
        # Mesa & GPU & Input
        libgl1-mesa-dri libegl-mesa0 libgles2 mesa-utils mesa-utils-bin glmark2-es2-wayland libinput-bin libinput-tools grim wlr-randr
        # Networking & Wi-Fi & Bluetooth & Time
        network-manager wpasupplicant iw wireless-regdb firmware-brcm80211 bluez rfkill systemd-timesyncd
        # Fonts
        fonts-dejavu-core fonts-lato
    )
    PKG_LIST=$(IFS=,; echo "${PACKAGES[*]}")

    sudo -n mmdebstrap \
        --mode=sudo \
        --architectures=arm64 \
        --variant=minbase \
        --components="main,non-free-firmware" \
        --include="${PKG_LIST}" \
        "${SUITE}" "${MNT}" "${MIRROR}" >> "${LOG}" 2>&1
fi

step "Customizing rootfs (users, sudo, ssh, greetd, phosh, gadget)"

# 1. Hostname & hosts
HOSTNAME_VAL="${P3S_HOSTNAME:-mb011}"
echo "${HOSTNAME_VAL}" | sudo -n tee "${MNT}/etc/hostname" > /dev/null
sudo -n tee "${MNT}/etc/hosts" > /dev/null <<EOF
127.0.0.1   localhost
127.0.1.1   ${HOSTNAME_VAL}
::1         localhost ip6-localhost ip6-loopback
EOF

# 2. fstab (passno 0 disables systemd-fsck-root on already-mounted rootfs)
sudo -n tee "${MNT}/etc/fstab" > /dev/null <<'EOF'
LABEL=p3s-root  /  ext4  errors=remount-ro,noatime  0  0
EOF

# 3. Environment (Pixman/Cairo software rendering on simpledrm for #51; Panfrost AFBC quirk kept for #13)
sudo -n tee "${MNT}/etc/environment" > /dev/null <<'EOF'
PAN_MESA_DEBUG=noafbc
WLR_RENDERER=pixman
LIBGL_ALWAYS_SOFTWARE=1
GSK_RENDERER=cairo
EOF
sudo -n mkdir -p "${MNT}/etc/environment.d"
sudo -n tee "${MNT}/etc/environment.d/90-p3s-pixman.conf" > /dev/null <<'EOF'
WLR_RENDERER=pixman
LIBGL_ALWAYS_SOFTWARE=1
GSK_RENDERER=cairo
EOF

# 4. User rescue (uid 1000)
if ! sudo -n chroot "${MNT}" id -u rescue >/dev/null 2>&1; then
    sudo -n chroot "${MNT}" useradd -m -u 1000 -s /bin/bash \
        -G sudo,video,input,render,audio,plugdev,dialout,netdev rescue >> "${LOG}" 2>&1
fi
sudo -n chroot "${MNT}" passwd -d rescue >> "${LOG}" 2>&1 || true

# 5. Passwordless sudo for rescue
sudo -n mkdir -p "${MNT}/etc/sudoers.d"
sudo -n tee "${MNT}/etc/sudoers.d/90-rescue" > /dev/null <<'EOF'
rescue ALL=(ALL:ALL) NOPASSWD: ALL
EOF
sudo -n chmod 0440 "${MNT}/etc/sudoers.d/90-rescue"
sudo -n chown 0:0 "${MNT}/etc/sudoers.d/90-rescue"

# 6. SSH authorized_keys (both rescue and root, key-only)
sudo -n mkdir -p "${MNT}/home/rescue/.ssh" "${MNT}/root/.ssh"
sudo -n cp "${AUTHKEYS}" "${MNT}/home/rescue/.ssh/authorized_keys"
sudo -n cp "${AUTHKEYS}" "${MNT}/root/.ssh/authorized_keys"
sudo -n chmod 0700 "${MNT}/home/rescue/.ssh" "${MNT}/root/.ssh"
sudo -n chmod 0600 "${MNT}/home/rescue/.ssh/authorized_keys" "${MNT}/root/.ssh/authorized_keys"
sudo -n chown -R 1000:1000 "${MNT}/home/rescue/.ssh"
sudo -n chown -R 0:0 "${MNT}/root/.ssh"

# 7. Stable SSH host keys
if [ ! -f "${MNT}/etc/ssh/ssh_host_ed25519_key" ]; then
    sudo -n ssh-keygen -t ed25519 -N "" -f "${MNT}/etc/ssh/ssh_host_ed25519_key" >> "${LOG}" 2>&1
fi
if [ ! -f "${MNT}/etc/ssh/ssh_host_rsa_key" ]; then
    sudo -n ssh-keygen -t rsa -b 3072 -N "" -f "${MNT}/etc/ssh/ssh_host_rsa_key" >> "${LOG}" 2>&1
fi
sudo -n chmod 0600 "${MNT}"/etc/ssh/ssh_host_*_key
sudo -n chmod 0644 "${MNT}"/etc/ssh/ssh_host_*_key.pub

# 8. Key-only SSH daemon configuration
sudo -n mkdir -p "${MNT}/etc/ssh/sshd_config.d"
sudo -n tee "${MNT}/etc/ssh/sshd_config.d/p3s-rescue.conf" > /dev/null <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF

# 9. Greetd autologin directly into Phosh via p3s-phosh-session (Pixman default until HW GLES2 is proven)
sudo -n mkdir -p "${MNT}/usr/local/bin" "${MNT}/usr/local/share/p3s-mesa"
if [ -f "${RESCUE_DIR}/mesa/mesa-25.0.7-panfrost-add-Mali-G78.patch" ]; then
    sudo -n cp "${RESCUE_DIR}/mesa/mesa-25.0.7-panfrost-add-Mali-G78.patch" \
        "${MNT}/usr/local/share/p3s-mesa/mesa-25.0.7-panfrost-add-Mali-G78.patch"
fi
if [ -f "${RESCUE_DIR}/mesa/build-mesa-g78-deb.sh" ]; then
    sudo -n cp "${RESCUE_DIR}/mesa/build-mesa-g78-deb.sh" \
        "${MNT}/usr/local/share/p3s-mesa/build-mesa-g78-deb.sh"
    sudo -n chmod 0755 "${MNT}/usr/local/share/p3s-mesa/build-mesa-g78-deb.sh"
fi

# Install side-by-side Mali-G78 Mesa .deb (/opt/mesa-g78) when built; keep Phosh on Pixman until HW GLES2 passes
MESA_DEB="${P3S_MESA_DEB:-}"
if [ -z "${MESA_DEB}" ]; then
    MESA_DEB=$(find "${RESCUE_DIR}/mesa/debs" -maxdepth 1 -type f -name 'p3s-mesa-g78_*_arm64.deb' 2>/dev/null | sort -V | tail -n1 || true)
fi
if [ -n "${MESA_DEB}" ] && [ -f "${MESA_DEB}" ]; then
    step "Installing side-by-side Mali-G78 Mesa package $(basename "${MESA_DEB}")"
    sudo -n cp "${MESA_DEB}" "${MNT}/tmp/p3s-mesa-g78.deb"
    sudo -n chroot "${MNT}" dpkg -i /tmp/p3s-mesa-g78.deb >> "${LOG}" 2>&1
    sudo -n rm -f "${MNT}/tmp/p3s-mesa-g78.deb"
elif [ "${P3S_REQUIRE_MESA_G78:-0}" = "1" ]; then
    echo "ERROR: p3s-mesa-g78_*_arm64.deb missing (run p3s-rescue/mesa/build-mesa-g78-deb.sh first)" >&2
    exit 1
fi

# Keep Pixman forced for Phosh until hardware GLES2 acceptance passes on device (#13)
sudo -n tee "${MNT}/etc/p3s-gpu-force-pixman" > /dev/null <<'EOF'
# Keep Phosh on Pixman until hardware GLES2 is proven via p3s-gpu-accept (#13).
EOF
sudo -n chmod 0644 "${MNT}/etc/p3s-gpu-force-pixman"

sudo -n tee "${MNT}/usr/local/bin/p3s-phosh-session" > /dev/null <<'EOF'
#!/bin/sh
# p3s Phosh session launcher: uses Panfrost GLES2 when /dev/dri/renderD128 is
# healthy, falling back automatically to Pixman/software rendering on simpledrm
# or any GPU fault.
set -u

DRM_DIR="${P3S_DRM_DIR:-/dev/dri}"
PHOSH_CMD="${P3S_PHOSH_SESSION_CMD:-phosh-session}"
LOGGER_CMD="${P3S_LOGGER_CMD:-logger}"
SYSTEMCTL_CMD="${P3S_SYSTEMCTL_CMD:-systemctl}"
DBUS_UPDATE_CMD="${P3S_DBUS_UPDATE_CMD:-dbus-update-activation-environment}"
DMESG_CMD="${P3S_DMESG_CMD:-dmesg}"
FORCE_FLAG="${P3S_FORCE_FLAG:-/run/p3s-gpu-force-pixman}"
PERSIST_FLAG="${P3S_PERSIST_FORCE_FLAG:-/etc/p3s-gpu-force-pixman}"
CARD_WAIT="${P3S_CARD_WAIT_SECS:-5}"
FAULT_RE="GPU_SHAREABILITY_FAULT|AS_ACTIVE bit stuck|power transition timeout|gpu soft reset timed out|gpu sched timeout|JOB_CONFIG_FAULT|DATA_INVALID_FAULT|Unhandled Page fault"

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export XDG_SESSION_TYPE="wayland"
export XDG_CURRENT_DESKTOP="Phosh:GNOME"

i=0
while [ ! -e "${DRM_DIR}/card0" ] && [ "${i}" -lt "${CARD_WAIT}" ]; do
    sleep 1
    i=$((i + 1))
done
if [ ! -e "${DRM_DIR}/card0" ]; then
    echo "p3s-phosh-session: warning: ${DRM_DIR}/card0 not present after ${CARD_WAIT}s" >&2
    "${LOGGER_CMD}" -t p3s-phosh-session "warning: ${DRM_DIR}/card0 not present after ${CARD_WAIT}s" 2>/dev/null || true
fi

fallback_pixman() {
    echo "p3s-phosh-session: using Pixman fallback ($1)" >&2
    "${LOGGER_CMD}" -t p3s-phosh-session "using Pixman fallback: $1" 2>/dev/null || true
    unset WLR_RENDER_DRM_DEVICE LD_LIBRARY_PATH LIBGL_DRIVERS_PATH GBM_BACKENDS_PATH __EGL_VENDOR_LIBRARY_FILENAMES
    export WLR_RENDERER=pixman
    export LIBGL_ALWAYS_SOFTWARE=1
    export GSK_RENDERER=cairo
    export WLR_BACKENDS="${WLR_BACKENDS:-drm,libinput}"
    "${SYSTEMCTL_CMD}" --user unset-environment WLR_RENDER_DRM_DEVICE LD_LIBRARY_PATH LIBGL_DRIVERS_PATH GBM_BACKENDS_PATH __EGL_VENDOR_LIBRARY_FILENAMES 2>/dev/null || true
    "${SYSTEMCTL_CMD}" --user import-environment WLR_RENDERER LIBGL_ALWAYS_SOFTWARE GSK_RENDERER WLR_BACKENDS XDG_SESSION_TYPE XDG_CURRENT_DESKTOP 2>/dev/null || true
    "${DBUS_UPDATE_CMD}" --systemd WLR_RENDERER LIBGL_ALWAYS_SOFTWARE GSK_RENDERER WLR_BACKENDS XDG_SESSION_TYPE XDG_CURRENT_DESKTOP 2>/dev/null || true
    exec "${PHOSH_CMD}"
}

[ -e "${PERSIST_FLAG}" ] && fallback_pixman "persistent ${PERSIST_FLAG}"
[ -e "${FORCE_FLAG}" ] && fallback_pixman "session fault marker ${FORCE_FLAG}"

if "${DMESG_CMD}" 2>/dev/null | grep -qE "${FAULT_RE}"; then
    fallback_pixman "kernel dmesg contains GPU fault"
fi

if [ ! -e "${DRM_DIR}/renderD128" ]; then
    fallback_pixman "missing ${DRM_DIR}/renderD128"
fi

MESA_G78_LIBDIR="${P3S_MESA_G78_LIBDIR:-/opt/mesa-g78/lib/aarch64-linux-gnu}"
MESA_G78_EGL="${P3S_MESA_G78_EGL:-/opt/mesa-g78/share/glvnd/egl_vendor.d/50_mesa.json}"
if [ -d "${MESA_G78_LIBDIR}" ]; then
    export LD_LIBRARY_PATH="${MESA_G78_LIBDIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    export LIBGL_DRIVERS_PATH="${MESA_G78_LIBDIR}/dri"
    export GBM_BACKENDS_PATH="${MESA_G78_LIBDIR}/gbm"
    if [ -f "${MESA_G78_EGL}" ]; then
        export __EGL_VENDOR_LIBRARY_FILENAMES="${MESA_G78_EGL}"
    fi
fi

PROBE_REND=$(timeout 6 env -u LIBGL_ALWAYS_SOFTWARE -u WLR_RENDERER -u GSK_RENDERER \
    PAN_MESA_DEBUG=noafbc python3 - <<'PYEOF' 2>/dev/null || true
import ctypes, os
gbm = ctypes.CDLL("libgbm.so.1")
egl = ctypes.CDLL("libEGL.so.1")
gles = ctypes.CDLL("libGLESv2.so.2")
gbm.gbm_create_device.argtypes = [ctypes.c_int]
gbm.gbm_create_device.restype = ctypes.c_void_p
gbm.gbm_device_destroy.argtypes = [ctypes.c_void_p]
egl.eglGetDisplay.argtypes = [ctypes.c_void_p]
egl.eglGetDisplay.restype = ctypes.c_void_p
egl.eglInitialize.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
egl.eglBindAPI.argtypes = [ctypes.c_uint]
egl.eglChooseConfig.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_void_p), ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
egl.eglCreateContext.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
egl.eglCreateContext.restype = ctypes.c_void_p
egl.eglMakeCurrent.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
egl.eglTerminate.argtypes = [ctypes.c_void_p]
gles.glGetString.argtypes = [ctypes.c_uint]
gles.glGetString.restype = ctypes.c_char_p
fd = os.open(os.environ.get("P3S_DRM_DIR", "/dev/dri") + "/renderD128", os.O_RDWR)
gdev = gbm.gbm_create_device(fd)
dpy = egl.eglGetDisplay(gdev)
maj, minv = ctypes.c_int(), ctypes.c_int()
egl.eglInitialize(dpy, ctypes.byref(maj), ctypes.byref(minv))
egl.eglBindAPI(0x30A0)
cfg = ctypes.c_void_p()
nc = ctypes.c_int()
attrs = (ctypes.c_int * 3)(0x3040, 4, 0x3038)
egl.eglChooseConfig(dpy, attrs, ctypes.byref(cfg), 1, ctypes.byref(nc))
cattrs = (ctypes.c_int * 3)(0x3098, 2, 0x3038)
ctx = egl.eglCreateContext(dpy, cfg, None, cattrs)
egl.eglMakeCurrent(dpy, None, None, ctx)
r = gles.glGetString(0x1F01)
print((r or b"").decode("utf-8", "replace"))
egl.eglMakeCurrent(dpy, None, None, None)
egl.eglTerminate(dpy)
gbm.gbm_device_destroy(gdev)
os.close(fd)
PYEOF
)

case "${PROBE_REND}" in
    *Panfrost*|*panfrost*|*Mali*|*mali*)
        ;;
    *)
        fallback_pixman "Panfrost probe failed or returned non-GPU renderer: ${PROBE_REND:-empty}"
        ;;
esac

export PAN_MESA_DEBUG=noafbc
export WLR_RENDER_DRM_DEVICE="${DRM_DIR}/renderD128"
export WLR_RENDERER=gles2
unset LIBGL_ALWAYS_SOFTWARE GSK_RENDERER
"${SYSTEMCTL_CMD}" --user unset-environment LIBGL_ALWAYS_SOFTWARE GSK_RENDERER 2>/dev/null || true
"${SYSTEMCTL_CMD}" --user import-environment PAN_MESA_DEBUG WLR_RENDER_DRM_DEVICE WLR_RENDERER LD_LIBRARY_PATH LIBGL_DRIVERS_PATH GBM_BACKENDS_PATH __EGL_VENDOR_LIBRARY_FILENAMES XDG_SESSION_TYPE XDG_CURRENT_DESKTOP 2>/dev/null || true
"${DBUS_UPDATE_CMD}" --systemd PAN_MESA_DEBUG WLR_RENDER_DRM_DEVICE WLR_RENDERER LD_LIBRARY_PATH LIBGL_DRIVERS_PATH GBM_BACKENDS_PATH __EGL_VENDOR_LIBRARY_FILENAMES XDG_SESSION_TYPE XDG_CURRENT_DESKTOP 2>/dev/null || true
"${LOGGER_CMD}" -t p3s-phosh-session "starting phosh-session on Panfrost (${PROBE_REND})" 2>/dev/null || true

"${PHOSH_CMD}"
RC=$?
if [ "${RC}" -ne 0 ] || "${DMESG_CMD}" 2>/dev/null | grep -qE "${FAULT_RE}"; then
    : > "${FORCE_FLAG}" 2>/dev/null || true
    "${LOGGER_CMD}" -t p3s-phosh-session "phosh-session exited rc=${RC}; armed ${FORCE_FLAG} for Pixman fallback" 2>/dev/null || true
fi
exit "${RC}"
EOF
sudo -n chmod 0755 "${MNT}/usr/local/bin/p3s-phosh-session"

sudo -n tee "${MNT}/usr/local/bin/p3s-phosh-check" > /dev/null <<'EOF'
#!/bin/sh
# Non-destructive Phosh / simpledrm / Pixman diagnostic check (#51).
set -u

SHOT_PATH=""
while [ $# -gt 0 ]; do
    case "$1" in
        --screenshot) SHOT_PATH="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: p3s-phosh-check [--screenshot PATH]"
            exit 0
            ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

echo "=== systemd greetd & mobi.phosh.Shell ==="
systemctl is-active greetd.service 2>&1 || true
systemctl --user -M rescue@ is-active mobi.phosh.Shell.service 2>&1 || true
echo "=== DRM / fb0 ==="
ls -la /dev/dri/ 2>&1 || true
[ -r /sys/class/graphics/fb0/blank ] && echo "fb0/blank=$(cat /sys/class/graphics/fb0/blank)"
echo "=== processes ==="
pgrep -a 'phoc|phosh|squeekboard|greetd' 2>&1 || true
PHOC_PID=$(pgrep -x phoc 2>/dev/null | head -n1 || true)
if [ -n "${PHOC_PID}" ] && [ -r "/proc/${PHOC_PID}/environ" ]; then
    echo "=== phoc environ ==="
    tr '\0' '\n' < "/proc/${PHOC_PID}/environ" | grep -E '^(WLR_|LIBGL_|GSK_|XDG_|WAYLAND_)' || true
fi
PHOSH_PID=$(pgrep -x phosh 2>/dev/null | head -n1 || true)
if [ -n "${PHOSH_PID}" ] && [ -r "/proc/${PHOSH_PID}/cmdline" ]; then
    echo "=== phosh cmdline ==="
    tr '\0' ' ' < "/proc/${PHOSH_PID}/cmdline"
    echo ""
fi
echo "=== phoc journal ==="
journalctl -b -t phoc -n 25 --no-pager 2>&1 || true

UID_NUM=$(id -u rescue 2>/dev/null || echo 1000)
RT_DIR="/run/user/${UID_NUM}"
WL_SOCK=$(find "${RT_DIR}" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
if [ -n "${WL_SOCK}" ]; then
    WL_DISP=$(basename "${WL_SOCK}")
    echo "=== wlr-randr (${WL_DISP}) ==="
    XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" wlr-randr 2>&1 || true
    if [ -n "${SHOT_PATH}" ] && command -v grim >/dev/null 2>&1; then
        XDG_RUNTIME_DIR="${RT_DIR}" WAYLAND_DISPLAY="${WL_DISP}" grim "${SHOT_PATH}" \
            && ls -lh "${SHOT_PATH}"
    fi
else
    echo "=== wayland socket ==="
    echo "none under ${RT_DIR}"
fi
EOF
sudo -n chmod 0755 "${MNT}/usr/local/bin/p3s-phosh-check"

sudo -n mkdir -p "${MNT}/etc/greetd"
sudo -n tee "${MNT}/etc/greetd/config.toml" > /dev/null <<'EOF'
[terminal]
vt = 1

[default_session]
command = "/usr/local/bin/p3s-phosh-session"
user = "rescue"

[initial_session]
command = "/usr/local/bin/p3s-phosh-session"
user = "rescue"
EOF

# Ensure /run/user/1000 exists before greetd starts phoc
sudo -n mkdir -p "${MNT}/var/lib/systemd/linger"
sudo -n touch "${MNT}/var/lib/systemd/linger/rescue"
sudo -n chmod 0644 "${MNT}/var/lib/systemd/linger/rescue"
sudo -n chown 0:0 "${MNT}/var/lib/systemd/linger/rescue"

sudo -n mkdir -p "${MNT}/etc/systemd/system/greetd.service.d"
sudo -n tee "${MNT}/etc/systemd/system/greetd.service.d/after-runtime.conf" > /dev/null <<'EOF'
[Unit]
After=user-runtime-dir@1000.service systemd-udev-trigger.service systemd-logind.service p3s-decon-unmask.service
Wants=user-runtime-dir@1000.service systemd-udev-trigger.service
Conflicts=getty@tty1.service
EOF
sudo -n chroot "${MNT}" systemctl disable getty@tty1.service >> "${LOG}" 2>&1 || true
sudo -n rm -f "${MNT}/etc/systemd/system/getty.target.wants/getty@tty1.service"

# 10. Configure 300s idle screen-off without lock screen, sleep, or PIN in GNOME/Phosh (#63)
sudo -n mkdir -p "${MNT}/etc/dconf/profile" "${MNT}/etc/dconf/db/local.d"
sudo -n chmod 0755 "${MNT}/etc/dconf" "${MNT}/etc/dconf/profile" "${MNT}/etc/dconf/db" "${MNT}/etc/dconf/db/local.d"
sudo -n tee "${MNT}/etc/dconf/profile/user" > /dev/null <<'EOF'
user-db:user
system-db:local
EOF

sudo -n tee "${MNT}/etc/dconf/db/local.d/00-no-lock" > /dev/null <<'EOF'
[org/gnome/desktop/screensaver]
lock-enabled=false
lock-delay=uint32 0
idle-activation-enabled=true

[org/gnome/desktop/session]
idle-delay=uint32 300

[org/gnome/desktop/lockdown]
disable-lock-screen=true

[sm/puri/phosh/lockscreen]
require-unlock=false

[org/gnome/settings-daemon/plugins/power]
idle-dim=false
power-button-action='nothing'
sleep-inactive-ac-type='nothing'
sleep-inactive-ac-timeout=0
sleep-inactive-battery-type='nothing'
sleep-inactive-battery-timeout=0
EOF
sudo -n chmod 0644 "${MNT}/etc/dconf/profile/user" "${MNT}/etc/dconf/db/local.d/00-no-lock"

sudo -n chroot "${MNT}" dconf update >> "${LOG}" 2>&1

# 11. Disable systemd suspend/sleep (prevent USB loss)
sudo -n mkdir -p "${MNT}/etc/systemd/sleep.conf.d"
sudo -n tee "${MNT}/etc/systemd/sleep.conf.d/10-p3s-no-suspend.conf" > /dev/null <<'EOF'
[Sleep]
AllowSuspend=no
AllowHibernation=no
AllowSuspendThenHibernate=no
AllowHybridSleep=no
EOF

sudo -n chroot "${MNT}" systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >> "${LOG}" 2>&1 || true

# 11b. Display, power key, and unlocked Phosh (p3s 1440x3200, DECON0 at 0x19f00000+0x30)
sudo -n mkdir -p "${MNT}/usr/local/sbin"
sudo -n tee "${MNT}/usr/local/sbin/p3s-decon-unmask" > /dev/null <<'EOF'
#!/usr/bin/python3
import mmap, os, struct
fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
c = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=0x19f00000)
v = struct.unpack_from("<I", c, 0x30)[0]
struct.pack_into("<I", c, 0x30, (v & ~0x10) | 1)
print("decon trigger %08x -> %08x" % (v, struct.unpack_from("<I", c, 0x30)[0]))
c.close()
os.close(fd)
EOF
sudo -n chmod 0755 "${MNT}/usr/local/sbin/p3s-decon-unmask"
sudo -n tee "${MNT}/etc/systemd/system/p3s-decon-unmask.service" > /dev/null <<'EOF'
[Unit]
Description=Unmask Exynos 2100 DECON0 TE trigger
DefaultDependencies=no
Before=greetd.service
After=sysinit.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/p3s-decon-unmask
RemainAfterExit=yes
[Install]
WantedBy=sysinit.target
EOF
sudo -n mkdir -p "${MNT}/etc/systemd/system/sysinit.target.wants"
sudo -n ln -sf /etc/systemd/system/p3s-decon-unmask.service "${MNT}/etc/systemd/system/sysinit.target.wants/p3s-decon-unmask.service"

# Keep fb0 unblanked (blank=0) after greetd/phoc acquires DRM/KMS on tty1
sudo -n tee "${MNT}/usr/local/sbin/p3s-fb-unblank" > /dev/null <<'EOF'
#!/bin/sh
FB_BLANK="/sys/class/graphics/fb0/blank"
printf '\033[9;0]' > /dev/tty1 2>/dev/null || true
[ -w "${FB_BLANK}" ] || exit 0
echo 0 > "${FB_BLANK}" 2>/dev/null || true
i=0
while [ "${i}" -lt 30 ]; do
    if pgrep -x phoc >/dev/null 2>&1; then
        sleep 1
        echo 0 > "${FB_BLANK}" 2>/dev/null || true
        exit 0
    fi
    sleep 1
    i=$((i + 1))
done
echo 0 > "${FB_BLANK}" 2>/dev/null || true
EOF
sudo -n chmod 0755 "${MNT}/usr/local/sbin/p3s-fb-unblank"
sudo -n tee "${MNT}/etc/systemd/system/p3s-fb-unblank.service" > /dev/null <<'EOF'
[Unit]
Description=Keep fb0 unblanked after greetd/phoc startup
After=greetd.service
Wants=greetd.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/p3s-fb-unblank
RemainAfterExit=yes
[Install]
WantedBy=graphical.target
EOF
sudo -n mkdir -p "${MNT}/etc/systemd/system/graphical.target.wants"
sudo -n ln -sf /etc/systemd/system/p3s-fb-unblank.service "${MNT}/etc/systemd/system/graphical.target.wants/p3s-fb-unblank.service"

# Couple DRM connector DPMS state to s6e3had-backlight bl_power 4/0 (#64)
sudo -n tee "${MNT}/usr/local/sbin/p3s-dpms-bl-sync" > /dev/null <<'EOF'
#!/usr/bin/python3
"""Synchronize DRM connector DPMS state to s6e3had-backlight bl_power."""

import glob
import os
import signal
import sys
import time

PREFERRED_BL_POWER = "/sys/class/backlight/s6e3had-backlight/bl_power"
POLL_INTERVAL_S = 0.15

_running = True


def _stop(_signum, _frame):
    global _running
    _running = False


def find_dpms_path():
    paths = sorted(glob.glob("/sys/class/drm/card*-*/dpms"))
    for p in paths:
        status_path = os.path.join(os.path.dirname(p), "status")
        try:
            with open(status_path, "r", encoding="ascii") as f:
                if f.read().strip() == "connected":
                    return p
        except OSError:
            continue
    return paths[0] if paths else None


def find_bl_power():
    if os.path.exists(PREFERRED_BL_POWER):
        return PREFERRED_BL_POWER
    paths = sorted(glob.glob("/sys/class/backlight/*/bl_power"))
    return paths[0] if paths else None


def read_stripped(path):
    with open(path, "r", encoding="ascii") as f:
        return f.read().strip()


def write_bl_power(bl_power_path, target):
    if read_stripped(bl_power_path) == target:
        return
    with open(bl_power_path, "w", encoding="ascii") as f:
        f.write(f"{target}\n")


def main():
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    last_dpms = None
    while _running:
        dpms_path = find_dpms_path()
        bl_power_path = find_bl_power()
        if dpms_path and bl_power_path:
            try:
                dpms = read_stripped(dpms_path)
            except OSError:
                dpms = None
            if dpms and dpms != last_dpms:
                target = "0" if dpms == "On" else "4"
                try:
                    write_bl_power(bl_power_path, target)
                    last_dpms = dpms
                    print(f"dpms={dpms} -> bl_power={target}", flush=True)
                except OSError as exc:
                    print(f"warn: dpms={dpms} write failed: {exc}", file=sys.stderr, flush=True)
        time.sleep(POLL_INTERVAL_S)


if __name__ == "__main__":
    main()
EOF
sudo -n chmod 0755 "${MNT}/usr/local/sbin/p3s-dpms-bl-sync"
sudo -n tee "${MNT}/etc/systemd/system/p3s-dpms-bl-sync.service" > /dev/null <<'EOF'
[Unit]
Description=p3s: sync DRM connector DPMS state to s6e3had-backlight bl_power
After=greetd.service
Wants=greetd.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/p3s-dpms-bl-sync
Restart=always
RestartSec=2

[Install]
WantedBy=graphical.target
EOF
sudo -n ln -sf /etc/systemd/system/p3s-dpms-bl-sync.service "${MNT}/etc/systemd/system/graphical.target.wants/p3s-dpms-bl-sync.service"

# p3s panel: 1440x3200
sudo -n mkdir -p "${MNT}/etc/phosh"
sudo -n tee "${MNT}/etc/phosh/phoc.ini" > /dev/null <<'EOF'
[core]
xwayland = false

[output:Unknown-1]
scale = 3
mode = 1440x3200
EOF

# Power key must not shut the phone down
sudo -n mkdir -p "${MNT}/etc/systemd/logind.conf.d"
sudo -n tee "${MNT}/etc/systemd/logind.conf.d/10-p3s-ignore-power.conf" > /dev/null <<'EOF'
[Login]
HandlePowerKey=ignore
HandlePowerKeyLongPress=ignore
HandleSuspendKey=ignore
IdleAction=ignore
EOF

# 300s idle screen-off without lock screen or PIN (#63)
sudo -n mkdir -p "${MNT}/usr/share/glib-2.0/schemas"
sudo -n tee "${MNT}/usr/share/glib-2.0/schemas/99_p3s_no_lockscreen.gschema.override" > /dev/null <<'EOF'
[org.gnome.desktop.lockdown]
disable-lock-screen=true

[org.gnome.desktop.screensaver]
lock-enabled=false
lock-delay=0
idle-activation-enabled=true

[org.gnome.desktop.session]
idle-delay=300

[sm.puri.phosh.lockscreen]
require-unlock=false

[org.gnome.settings-daemon.plugins.power]
power-button-action='nothing'
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
EOF
if [ -f "${MNT}/usr/share/glib-2.0/schemas/00_mobi.Phosh.gschema.override" ]; then
    sudo -n sed -i 's/^idle-delay=.*/idle-delay=300/' "${MNT}/usr/share/glib-2.0/schemas/00_mobi.Phosh.gschema.override"
fi
sudo -n chroot "${MNT}" glib-compile-schemas --strict /usr/share/glib-2.0/schemas >> "${LOG}" 2>&1
if [ -f "${MNT}/usr/share/applications/mobi.phosh.Shell.desktop" ]; then
    if [ ! -e "${MNT}/usr/share/applications/mobi.phosh.Shell.desktop.orig" ]; then
        sudo -n cp "${MNT}/usr/share/applications/mobi.phosh.Shell.desktop" "${MNT}/usr/share/applications/mobi.phosh.Shell.desktop.orig"
    fi
    sudo -n sed -i 's|^Exec=/usr/libexec/phosh$|Exec=/usr/libexec/phosh --unlocked|' "${MNT}/usr/share/applications/mobi.phosh.Shell.desktop"
fi
sudo -n mkdir -p "${MNT}/etc/systemd/user/mobi.phosh.Shell.service.d"
sudo -n tee "${MNT}/etc/systemd/user/mobi.phosh.Shell.service.d/10-p3s-unlocked.conf" > /dev/null <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/libexec/phosh --unlocked
EOF

# 12. USB Gadget network initializer & p3s utilities
sudo -n mkdir -p "${MNT}/usr/lib" "${MNT}/usr/sbin"
for lib in p3s-gadget.sh p3s-pcie.sh p3s-gpu.sh; do
    if [ -f "${RESCUE_DIR}/initramfs/usr/lib/${lib}" ]; then
        sudo -n cp "${RESCUE_DIR}/initramfs/usr/lib/${lib}" "${MNT}/usr/lib/${lib}"
        sudo -n chmod 0644 "${MNT}/usr/lib/${lib}"
    fi
done

for tool in p3s-blockmap p3s-flash-boot p3s-flash-rootfs p3s-reboot-recovery p3s-find-userdata p3s-ufs-stress p3s-gadget-init p3s-pcie-init p3s-gpu-init p3s-touch-probe p3s-touch-selftest; do
    if [ -f "${RESCUE_DIR}/initramfs/usr/sbin/${tool}" ]; then
        sudo -n cp "${RESCUE_DIR}/initramfs/usr/sbin/${tool}" "${MNT}/usr/sbin/${tool}"
        sudo -n chmod 0755 "${MNT}/usr/sbin/${tool}"
    fi
done
for helper in p3s-touch-accept.sh p3s-gpu-accept.sh p3s-wlan-accept.sh p3s-wlan-try.sh; do
    if [ -f "${RESCUE_DIR}/scripts/${helper}" ]; then
        dst_name="${helper%.sh}"
        sudo -n cp "${RESCUE_DIR}/scripts/${helper}" "${MNT}/usr/sbin/${dst_name}"
        sudo -n chmod 0755 "${MNT}/usr/sbin/${dst_name}"
    fi
done

sudo -n mkdir -p "${MNT}/etc/udev/rules.d"
sudo -n tee "${MNT}/etc/udev/rules.d/60-p3s-by-name.rules" > /dev/null <<'EOF'
SUBSYSTEM=="block", ENV{PARTNAME}=="?*", SYMLINK+="block/by-name/$env{PARTNAME}"
EOF
sudo -n chmod 0644 "${MNT}/etc/udev/rules.d/60-p3s-by-name.rules"
sudo -n tee "${MNT}/etc/udev/rules.d/70-p3s-touch-power.rules" > /dev/null <<'EOF'
ACTION=="add|change", SUBSYSTEM=="i2c", ATTR{name}=="s6sy761", TEST=="power/control", ATTR{power/control}="on"
EOF
sudo -n chmod 0644 "${MNT}/etc/udev/rules.d/70-p3s-touch-power.rules"

sudo -n mkdir -p "${MNT}/etc/systemd/network"
sudo -n cp "${RESCUE_DIR}/initramfs/etc/systemd/network/10-gadget.link" "${MNT}/etc/systemd/network/10-gadget.link"
sudo -n chmod 0644 "${MNT}/etc/systemd/network/10-gadget.link"

sudo -n tee "${MNT}/etc/systemd/system/p3s-gadget.service" > /dev/null <<'EOF'
[Unit]
Description=p3s USB Gadget Network Initializer
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target ssh.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/p3s-gadget-init

[Install]
WantedBy=sysinit.target
EOF

# NetworkManager: keep gadget USB interfaces unmanaged
sudo -n mkdir -p "${MNT}/etc/NetworkManager/conf.d"
sudo -n tee "${MNT}/etc/NetworkManager/conf.d/10-unmanaged-usb.conf" > /dev/null <<'EOF'
[keyfile]
unmanaged-devices=interface-name:ncm*;interface-name:rndis*;interface-name:usb*;interface-name:enx*
EOF

# Raise MAX77705 input/charge current limits to 2 A on boot
sudo -n tee "${MNT}/usr/local/bin/p3s-charge-setup" > /dev/null <<'EOF'
#!/bin/sh
CH=/sys/class/power_supply/max77705-charger
[ -d "$CH" ] || exit 0
echo 2000000 > "$CH/input_current_limit" 2>/dev/null || true
echo 2000000 > "$CH/constant_charge_current" 2>/dev/null || true
EOF
sudo -n chmod 0755 "${MNT}/usr/local/bin/p3s-charge-setup"
sudo -n tee "${MNT}/etc/systemd/system/p3s-charge.service" > /dev/null <<'EOF'
[Unit]
Description=p3s: raise MAX77705 charge + input current limits
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/p3s-charge-setup
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
sudo -n mkdir -p "${MNT}/etc/systemd/system/multi-user.target.wants"
sudo -n ln -sf /etc/systemd/system/p3s-charge.service "${MNT}/etc/systemd/system/multi-user.target.wants/p3s-charge.service"

# Optional runtime-only BCM4389 firmware & NM connection provisioning (never committed to git)
WLAN_FW_DIR="${P3S_WLAN_FW_DIR:-${RESCUE_DIR}/firmware/p3s}"
WLAN_FW_MISSING=0
sudo -n mkdir -p "${MNT}/lib/firmware/brcm" "${MNT}/lib/firmware/brcm-p3s"
for fw_name in brcmfmac4389-pcie.bin brcmfmac4389-pcie.clm_blob brcmfmac4389-pcie.txt; do
    fw_src="${WLAN_FW_DIR}/${fw_name}"
    if [ -s "${fw_src}" ]; then
        sudo -n cp "${fw_src}" "${MNT}/lib/firmware/brcm/${fw_name}"
        sudo -n chmod 0644 "${MNT}/lib/firmware/brcm/${fw_name}"
        sudo -n chown 0:0 "${MNT}/lib/firmware/brcm/${fw_name}"
    else
        WLAN_FW_MISSING=1
    fi
done
if [ -s "${WLAN_FW_DIR}/BCM.samsung,p3s.hcd" ]; then
    sudo -n cp "${WLAN_FW_DIR}/BCM.samsung,p3s.hcd" "${MNT}/lib/firmware/brcm/BCM.samsung,p3s.hcd"
    sudo -n chmod 0644 "${MNT}/lib/firmware/brcm/BCM.samsung,p3s.hcd"
    sudo -n chown 0:0 "${MNT}/lib/firmware/brcm/BCM.samsung,p3s.hcd"
fi
if [ -d "${WLAN_FW_DIR}/alt" ]; then
    for fw_src in "${WLAN_FW_DIR}/alt/"*; do
        [ -s "${fw_src}" ] || continue
        fw_name="${fw_src##*/}"
        sudo -n cp "${fw_src}" "${MNT}/lib/firmware/brcm-p3s/${fw_name}"
        sudo -n chmod 0644 "${MNT}/lib/firmware/brcm-p3s/${fw_name}"
        sudo -n chown 0:0 "${MNT}/lib/firmware/brcm-p3s/${fw_name}"
    done
fi
if [ "${P3S_REQUIRE_WLAN_FW:-0}" = "1" ] && [ "${WLAN_FW_MISSING}" -ne 0 ]; then
    echo "ERROR: P3S_REQUIRE_WLAN_FW=1 and required BCM4389 firmware input(s) missing in ${WLAN_FW_DIR}" >&2
    exit 1
fi

if [ -e "${MNT}/lib/firmware/regulatory.db-upstream" ]; then
    sudo -n chroot "${MNT}" update-alternatives --set regulatory.db /lib/firmware/regulatory.db-upstream >> "${LOG}" 2>&1 || true
fi
sudo -n tee "${MNT}/etc/systemd/system/p3s-regdb.service" > /dev/null <<'EOF'
[Unit]
Description=p3s: reload cfg80211 regulatory.db from rootfs
After=local-fs.target
Before=NetworkManager.service wpa_supplicant.service

[Service]
Type=oneshot
ExecStart=/usr/sbin/iw reg reload
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
sudo -n ln -sf /etc/systemd/system/p3s-regdb.service "${MNT}/etc/systemd/system/multi-user.target.wants/p3s-regdb.service"

# Bring up Exynos2100 PCIe0/BCM4389 WLAN before NetworkManager on boot (#52)
sudo -n tee "${MNT}/etc/systemd/system/p3s-pcie-wlan.service" > /dev/null <<'EOF'
[Unit]
Description=p3s: staged Exynos2100 PCIe0/BCM4389 WLAN bring-up (#52)
After=local-fs.target p3s-gadget.service
Before=NetworkManager.service wpa_supplicant.service
Wants=network-pre.target
ConditionPathExists=/sys/bus/platform/devices/113b0000.pcie/stage

[Service]
Type=oneshot
TimeoutStartSec=30
ExecStart=/usr/sbin/p3s-pcie-init --target 7
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
sudo -n ln -sf /etc/systemd/system/p3s-pcie-wlan.service "${MNT}/etc/systemd/system/multi-user.target.wants/p3s-pcie-wlan.service"

sudo -n mkdir -p "${MNT}/etc/NetworkManager/system-connections"
sudo -n chmod 0755 "${MNT}/etc/NetworkManager/system-connections"
sudo -n tee "${MNT}/etc/NetworkManager/system-connections/.p3s-wlan-placeholder" > /dev/null <<'EOF'
# Placeholder: operator WLAN .nmconnection profile is provisioned out-of-band
# via ~/.config/sprintcx/shift/s21/apply-network.sh or P3S_NM_CONNECTION_FILE (never committed to git).
EOF
sudo -n chmod 0644 "${MNT}/etc/NetworkManager/system-connections/.p3s-wlan-placeholder"
sudo -n chown 0:0 "${MNT}/etc/NetworkManager/system-connections/.p3s-wlan-placeholder"
if [ -n "${P3S_NM_CONNECTION_FILE:-}" ] && [ -r "${P3S_NM_CONNECTION_FILE}" ]; then
    NM_CONN_DST="${MNT}/etc/NetworkManager/system-connections/$(basename "${P3S_NM_CONNECTION_FILE}")"
    sudo -n cp "${P3S_NM_CONNECTION_FILE}" "${NM_CONN_DST}"
    sudo -n chmod 0600 "${NM_CONN_DST}"
    sudo -n chown 0:0 "${NM_CONN_DST}"
fi

# Ensure /run/sshd is created before sshd starts
sudo -n mkdir -p "${MNT}/etc/systemd/system/ssh.service.d"
sudo -n tee "${MNT}/etc/systemd/system/ssh.service.d/10-runtime-dir.conf" > /dev/null <<'EOF'
[Service]
ExecStartPre=/bin/mkdir -p -m 0755 /run/sshd
EOF

# Forward journal logs to kmsg so they stream over USB ACM console (/dev/ttyGS0)
sudo -n mkdir -p "${MNT}/etc/systemd/journald.conf.d"
sudo -n tee "${MNT}/etc/systemd/journald.conf.d/10-kmsg-forward.conf" > /dev/null <<'EOF'
[Journal]
ForwardToKmsg=yes
ForwardToConsole=yes
TTYPath=/dev/console
EOF

# Install static dropbear fallback binary and emergency service on port 2222
DROPBEAR_SRC="${P3S_DROPBEAR_STATIC:-}"
if [ -z "${DROPBEAR_SRC}" ] || [ ! -f "${DROPBEAR_SRC}" ]; then
    DROPBEAR_SRC=$(find /tmp/p3s-* -name dropbear -type f -perm /111 2>/dev/null | head -n 1 || true)
fi
if [ -n "${DROPBEAR_SRC}" ] && [ -f "${DROPBEAR_SRC}" ]; then
    sudo -n cp "${DROPBEAR_SRC}" "${MNT}/usr/sbin/dropbear-static"
    sudo -n chmod 0755 "${MNT}/usr/sbin/dropbear-static"
    sudo -n tee "${MNT}/etc/systemd/system/dropbear-emergency.service" > /dev/null <<'EOF'
[Unit]
Description=Emergency Dropbear SSH Server
After=p3s-gadget.service network.target
Before=ssh.service

[Service]
Type=forking
ExecStart=/usr/sbin/dropbear-static -R -E -b /etc/issue -p 2222
Restart=always

[Install]
WantedBy=multi-user.target sysinit.target
EOF
fi

# Enable services in chroot
sudo -n chroot "${MNT}" systemctl enable ssh.service ssh.socket greetd.service p3s-gadget.service systemd-timesyncd.service >> "${LOG}" 2>&1 || true
sudo -n mkdir -p "${MNT}/etc/systemd/system/graphical.target.wants" "${MNT}/etc/systemd/system/getty.target.wants" "${MNT}/etc/systemd/system/multi-user.target.wants" "${MNT}/etc/systemd/system/sysinit.target.wants"
sudo -n ln -sf /usr/lib/systemd/system/systemd-timesyncd.service "${MNT}/etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service"
sudo -n ln -sf /usr/lib/systemd/system/greetd.service "${MNT}/etc/systemd/system/display-manager.service"
sudo -n ln -sf /usr/lib/systemd/system/greetd.service "${MNT}/etc/systemd/system/graphical.target.wants/display-manager.service"
sudo -n ln -sf /usr/lib/systemd/system/greetd.service "${MNT}/etc/systemd/system/graphical.target.wants/greetd.service"
sudo -n ln -sf /usr/lib/systemd/system/serial-getty@.service "${MNT}/etc/systemd/system/getty.target.wants/serial-getty@ttyGS0.service"
if [ -f "${MNT}/etc/systemd/system/dropbear-emergency.service" ]; then
    sudo -n ln -sf /etc/systemd/system/dropbear-emergency.service "${MNT}/etc/systemd/system/multi-user.target.wants/dropbear-emergency.service"
    sudo -n ln -sf /etc/systemd/system/dropbear-emergency.service "${MNT}/etc/systemd/system/sysinit.target.wants/dropbear-emergency.service"
fi

step "Syncing and unmounting image"
sync
sudo -n umount -R "${MNT}"

step "Checking filesystem"
e2fsck -f -y "${IMAGE}" >> "${LOG}" 2>&1 || true

step "Verifying image metadata"
ACTUAL_LABEL=$(e2label "${IMAGE}")
ACTUAL_SIZE=$(stat -c %s "${IMAGE}")
ACTUAL_SHA256=$(sha256sum "${IMAGE}" | awk '{print $1}')

echo "Image built successfully:"
echo "  Path:   ${IMAGE}"
echo "  Label:  ${ACTUAL_LABEL}"
echo "  Size:   ${ACTUAL_SIZE} bytes"
echo "  SHA256: ${ACTUAL_SHA256}"

(cd "${OUTDIR}" && sha256sum "${IMAGE_NAME}" > "${IMAGE_NAME}.sha256")
step "Done"
