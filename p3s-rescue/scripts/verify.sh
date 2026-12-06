#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Verify the p3s rescue build artifacts on the build host.
#
# Usage:
#   p3s-rescue/scripts/verify.sh [OUTDIR]

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
RESCUE_DIR=$(cd -- "${SCRIPT_DIR}/.." && pwd)
REPO_DIR=$(cd -- "${RESCUE_DIR}/.." && pwd)
OUTDIR="${1:-${P3S_OUTDIR:-/tmp/p3s-out}}"
KBUILD="${OUTDIR}/kbuild"
WORK="${OUTDIR}/work"
IMAGE="${KBUILD}/arch/arm64/boot/Image"
DTB="${KBUILD}/arch/arm64/boot/dts/exynos/exynos2100-p3s.dtb"
INITRAMFS="${WORK}/initramfs.cpio.gz"

FAIL=0
PASS=0

ok()   { echo "PASS: $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL: $*"; FAIL=$((FAIL+1)); }

section() { echo; echo "### $*"; }

section "artifacts exist"
for f in "${IMAGE}" "${DTB}" "${INITRAMFS}" "${OUTDIR}/build-record.txt"; do
	if [ -s "$f" ]; then ok "exists: ${f##*/}"; else bad "missing: $f"; fi
done

IMG_SIZE=$(stat -c %s "${IMAGE}" 2>/dev/null || echo 0)
# sboot loads Image at 0x80008000 and dtb at 0x81f00000 (30.97 MiB window)
if [ "${IMG_SIZE}" -gt 0 ] && [ "${IMG_SIZE}" -lt 29360128 ]; then
	ok "Image size ${IMG_SIZE} bytes fits below 0x81f00000 DTB load address"
else
	bad "Image size ${IMG_SIZE} bytes exceeds safe 28 MiB window"
fi

section "kernel config"
CONFIG="${KBUILD}/.config"
require_cfg() {
	local sym="$1" want="${2:-y}"
	local got
	got=$(grep -E "^CONFIG_${sym}=" "${CONFIG}" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"')
	if [ "${got}" = "${want}" ]; then
		ok "CONFIG_${sym}=${want}"
	else
		bad "CONFIG_${sym}: want ${want}, got '${got:-<unset>}'"
	fi
}

for s in ARCH_EXYNOS ARM64_VA_BITS_48 BUILTIN_DTB BUILTIN_DTB_FORCE INITRAMFS_FORCE CMDLINE_FORCE \
         EXYNOS_ACPM_PROTOCOL REGULATOR_S2MPS2X_ACPM EXYNOS_PM_DOMAINS \
         PINCTRL_SAMSUNG PINCTRL_EXYNOS_ARM64 \
         USB_GADGET USB_CONFIGFS USB_CONFIGFS_NCM USB_CONFIGFS_RNDIS \
         USB_CONFIGFS_ACM U_SERIAL_CONSOLE USB_DWC3 USB_DWC3_DUAL_ROLE \
         USB_DWC3_EXYNOS PHY_EXYNOS5_USBDRD USB_ROLE_SWITCH USB_XHCI_HCD \
         TYPEC TYPEC_MAX77705 I2C_EXYNOS5 EXYNOS_USI CHARGER_MAX77705 \
         NET PACKET UNIX INET DEVTMPFS TMPFS BLK_DEV_INITRD RD_GZIP \
         DRM DRM_SIMPLEDRM DRM_FBDEV_EMULATION FB FRAMEBUFFER_CONSOLE \
         FONTS FONT_TER16x32 INPUT_EVDEV KEYBOARD_GPIO \
         PSTORE PSTORE_CONSOLE PSTORE_PMSG PSTORE_CONSOLE_TO_PMSG PSTORE_RAM \
         P3S_DIAG IKCONFIG IKCONFIG_PROC; do
	require_cfg "$s" y
done
require_cfg ARM64_TEXT_OFFSET "0x80000"
require_cfg BUILTIN_DTB_NAME "exynos/exynos2100-p3s"
require_cfg BUILTIN_DTB_COMPAT "samsung,p3s"
require_cfg LOCALVERSION "-p3s-rescue"
if grep -qE "^CONFIG_USB_CDC_COMPOSITE=y" "${CONFIG}" 2>/dev/null; then
	bad "CONFIG_USB_CDC_COMPOSITE=y (conflicts with 18d1:4ee2 ConfigFS NCM+ACM gadget)"
else
	ok "CONFIG_USB_CDC_COMPOSITE is not set (18d1:4ee2 ConfigFS uncontested)"
fi

section "embedded initramfs and DTB"
if cmp -s "${KBUILD}/initramfs.cpio.gz" "${INITRAMFS}" \
   && cmp -s "${KBUILD}/usr/initramfs_inc_data" "${INITRAMFS}"; then
	ok "initramfs archive embedded into Image verbatim"
else
	bad "embedded initramfs differs from ${INITRAMFS}"
fi

aarch64-linux-gnu-nm "${KBUILD}/vmlinux" > "${OUTDIR}/verify-vmlinux.syms" 2>/dev/null || true
if grep -q "__dtb_exynos2100_p3s_begin" "${OUTDIR}/verify-vmlinux.syms"; then
	ok "vmlinux embeds __dtb_exynos2100_p3s_begin"
else
	bad "vmlinux missing __dtb_exynos2100_p3s_begin"
fi

dtc -I dtb -O dts "${DTB}" > "${OUTDIR}/verify-dtb.dts" 2>/dev/null || true
if python3 -c "import struct,sys; d=open(sys.argv[1],'rb').read(64); sys.exit(0 if struct.unpack('<Q', d[8:16])[0]==0x80000 else 1)" "${IMAGE}"; then
	ok "Image header text_offset == 0x80000"
else
	bad "Image header text_offset != 0x80000"
fi
if grep -q 'compatible = "simple-framebuffer"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'samsung,decon-trig' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'no-map;' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "maxim,max77705-typec"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "maxim,max77705-charger"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "samsung,exynos850-usi"' "${OUTDIR}/verify-dtb.dts"; then
	ok "DTB has simple-framebuffer, DECON0 trig, no-map ramoops, USI, MAX77705 Type-C, and charger"
else
	bad "DTB missing required nodes (simple-framebuffer/DECON0/USI/MAX77705)"
fi

section "initramfs contents"
CPIO_DIR=$(mktemp -d)
(cd "${CPIO_DIR}" && gzip -dc "${INITRAMFS}" | cpio -idm --no-absolute-filenames >/dev/null 2>&1)
for f in init bin/busybox bin/insmod bin/lsmod bin/mktemp bin/mkfifo usr/sbin/dropbear usr/bin/dropbearkey usr/bin/sudo \
         usr/lib/p3s-gadget.sh usr/bin/rescue-menu usr/bin/rescue-menu-keys \
         usr/bin/rescue-telnet usr/sbin/p3s-blockmap usr/sbin/p3s-flash-boot \
         usr/sbin/p3s-ufs-stress usr/sbin/p3s-reboot-recovery etc/rescue.conf etc/sudoers \
         lib/modules/p3s/phy-exynos-ufs.ko lib/modules/p3s/ufshcd-core.ko \
         lib/modules/p3s/ufshcd-pltfrm.ko lib/modules/p3s/ufs-exynos.ko; do
	if [ -e "${CPIO_DIR}/${f}" ]; then
		ok "cpio has /${f}"
	else
		bad "cpio missing /${f}"
	fi
done
if grep -q 'RESCUE_NCM_ADDR="172.16.42.2"' "${CPIO_DIR}/etc/rescue.conf" \
   && grep -q "0x18d1" "${CPIO_DIR}/usr/lib/p3s-gadget.sh" \
   && grep -q "0x4ee2" "${CPIO_DIR}/usr/lib/p3s-gadget.sh" \
   && grep -q "02:50:33:50:00:01" "${CPIO_DIR}/usr/lib/p3s-gadget.sh"; then
	ok "gadget configured for 18d1:4ee2, fixed MACs, and NCM 172.16.42.2"
else
	bad "gadget VID:PID, MACs, or NCM IP mismatch"
fi
if grep -q "spawn_acm_shell" "${CPIO_DIR}/init" && grep -q "/dev/ttyGS0" "${CPIO_DIR}/init"; then
	ok "/init supervises an interactive /dev/ttyGS0 ACM shell"
else
	bad "/init missing /dev/ttyGS0 shell supervisor"
fi
if python3 - "${CPIO_DIR}/init" <<'PYEOF'
import sys
s = open(sys.argv[1]).read()
main = s.split('if [ "${P3S_INIT_SOURCE_ONLY:-0}" = "1" ]; then', 1)[1]
i_drop = main.index("start_dropbear")
i_acm = main.index("spawn_acm_shell")
i_ufs = main.index("load_ufs_modules")
sys.exit(0 if i_drop < i_acm < i_ufs else 1)
PYEOF
then
	ok "/init loads UFS modules strictly after start_dropbear and spawn_acm_shell"
else
	bad "/init does not order load_ufs_modules after dropbear and spawn_acm_shell"
fi
rm -rf "${CPIO_DIR}"

section "hardened kernel symbols"
if grep -q "eth_note_gadget" "${OUTDIR}/verify-vmlinux.syms"; then
	ok "vmlinux includes u_ether eth_note_gadget guard"
else
	bad "vmlinux missing u_ether eth_note_gadget guard"
fi
if grep -qE "^CONFIG_MODULES=y" "${CONFIG}" 2>/dev/null; then
	ok "CONFIG_MODULES=y (UFS/PHY loaded as initramfs modules post-dropbear)"
else
	bad "CONFIG_MODULES is not set (expected =y for modular UFS)"
fi
if grep -q "p3s_band_early" "${OUTDIR}/verify-vmlinux.syms" \
   && grep -q "p3s_late_init" "${OUTDIR}/verify-vmlinux.syms" \
   && grep -q "p3s_band" "${OUTDIR}/verify-vmlinux.syms" \
   && ! grep -q "cdc_bind" "${OUTDIR}/verify-vmlinux.syms"; then
	ok "vmlinux includes p3s_diag milestone ladder and leaves UDC uncontested for 18d1:4ee2 ConfigFS"
else
	bad "vmlinux missing p3s_diag milestone symbols or unexpectedly includes legacy cdc_bind"
fi
if grep -q "dma_set_mask_and_coherent" "${REPO_DIR}/drivers/gpu/drm/sysfb/simpledrm.c" \
   && grep -q "simpledrm_unmask_exynos_decon" "${REPO_DIR}/drivers/gpu/drm/sysfb/simpledrm.c"; then
	ok "simpledrm_probe sets 64-bit DMA mask and DECON0 TE trigger unmask"
else
	bad "simpledrm_probe missing 64-bit DMA mask or DECON0 TE trigger unmask"
fi

section "p3s-gadget.sh host simulation"
SIM_DIR=$(mktemp -d)
mkdir -p "${SIM_DIR}/cfg/usb_gadget" "${SIM_DIR}/udc/10e00000.usb"
cat <<'EOF' > "${SIM_DIR}/run-sim.sh"
#!/bin/sh
set -e
export P3S_CONFIGFS="$1/cfg"
export P3S_UDC_DIR="$1/udc"
export P3S_NET_DIR="$1/net"
export P3S_LOG="$1/gadget.log"
export P3S_BIND_TRIES=1
export P3S_UDC_TRIES=1
. "$2"
p3s_gadget_setup
echo "status=$P3S_GADGET_STATUS stage=$P3S_GADGET_STAGE udc=$P3S_GADGET_UDC linked=$P3S_GADGET_LINKED net=$P3S_NCM_IF"
EOF
echo "configured" > "${SIM_DIR}/udc/10e00000.usb/state"
if sh "${SIM_DIR}/run-sim.sh" "${SIM_DIR}" "${RESCUE_DIR}/initramfs/usr/lib/p3s-gadget.sh" | grep -q "status=0 stage=bound udc=10e00000.usb" \
   && grep -q "branch=configfs" "${SIM_DIR}/gadget.log" \
   && grep -q "state=configured" "${SIM_DIR}/gadget.log" \
   && [ "$(cat "${SIM_DIR}/cfg/usb_gadget/p3s/functions/ncm.usb0/dev_addr" 2>/dev/null)" = "02:50:33:50:00:01" ] \
   && [ "$(cat "${SIM_DIR}/cfg/usb_gadget/p3s/functions/ncm.usb0/host_addr" 2>/dev/null)" = "02:50:33:50:00:02" ]; then
	ok "p3s-gadget.sh binds ACM+NCM+RNDIS with deterministic MACs and logs branch/state"
else
	bad "p3s-gadget.sh simulation failed"
fi
echo "g_cdc" > "${SIM_DIR}/udc/10e00000.usb/function"
mkdir -p "${SIM_DIR}/net/usb0"
if sh "${SIM_DIR}/run-sim.sh" "${SIM_DIR}" "${RESCUE_DIR}/initramfs/usr/lib/p3s-gadget.sh" | grep -q "status=0 stage=kernel-bound udc=10e00000.usb linked=g_cdc net=usb0" \
   && grep -q "branch=kernel-bound .*state=configured" "${SIM_DIR}/gadget.log"; then
	ok "p3s-gadget.sh reuses pre-bound kernel gadget (g_cdc / usb0) cleanly"
else
	bad "p3s-gadget.sh kernel-bound reuse simulation failed"
fi
mkdir -p "${SIM_DIR}/empty/cfg/usb_gadget" "${SIM_DIR}/empty/udc/10e00000.usb/gadget/driver"
: > "${SIM_DIR}/empty/udc/10e00000.usb/function"
echo "not attached" > "${SIM_DIR}/empty/udc/10e00000.usb/state"
if sh "${SIM_DIR}/run-sim.sh" "${SIM_DIR}/empty" "${RESCUE_DIR}/initramfs/usr/lib/p3s-gadget.sh" | grep -q "status=0 stage=bound udc=10e00000.usb" \
   && grep -q "branch=configfs udc=10e00000.usb function=empty state=not attached" "${SIM_DIR}/empty/gadget.log" \
   && [ "$(cat "${SIM_DIR}/empty/cfg/usb_gadget/p3s/UDC" 2>/dev/null)" = "10e00000.usb" ]; then
	ok "p3s-gadget.sh ignores empty function / gadget/driver, logs UDC state, and binds ConfigFS"
else
	bad "p3s-gadget.sh empty-function UDC simulation failed"
fi
rm -rf "${SIM_DIR}"

section "UFS RW storage, clocks, Note 20 / S10 guards (#14, #47, #48)"
for sym in CONFIG_SCSI_UFSHCD CONFIG_SCSI_UFSHCD_PLATFORM CONFIG_SCSI_UFS_EXYNOS \
	   CONFIG_PHY_SAMSUNG_UFS; do
	require_cfg "${sym#CONFIG_}" m
done
for sym in CONFIG_SCSI_UFS_CRYPTO CONFIG_SWIOTLB; do
	require_cfg "${sym#CONFIG_}" y
done
if grep '^CONFIG_CMDLINE=' "${CONFIG}" | grep -q 'clk_ignore_unused' \
   && grep '^CONFIG_CMDLINE=' "${CONFIG}" | grep -q 'pd_ignore_unused'; then
	ok "CONFIG_CMDLINE preserves clk_ignore_unused and pd_ignore_unused (USB/DECON safe)"
else
	bad "CONFIG_CMDLINE missing clk_ignore_unused or pd_ignore_unused"
fi
for node in 'clock-controller@1a330000' 'clock-controller@11000000' \
	    'syscon@11020000' 'pinctrl@10730000' 'pinctrl@11040000' \
	    'phy@13104000' 'ufs@13100000' 'regulator-ufs-vcc' \
	    'samsung,exynos2100-ufs' 'samsung,exynos2100-ufs-phy' \
	    'limit-hs-gear = <0x03>' 'dma-coherent'; do
	if grep -q "${node}" "${OUTDIR}/verify-dtb.dts"; then
		ok "DTB has ${node}"
	else
		bad "DTB missing ${node}"
	fi
done
if grep -q 'samsung,ufs-read-only' "${OUTDIR}/verify-dtb.dts"; then
	bad "DTB unexpectedly retains samsung,ufs-read-only (#48 requires RW on sda)"
else
	ok "DTB enables UFS writes (samsung,ufs-read-only absent for #48)"
fi
for sym in __of_table_exynos2100_cmu_top exynos2100_cmu_probe; do
	if grep -q "${sym}" "${OUTDIR}/verify-vmlinux.syms"; then
		ok "vmlinux has ${sym}"
	else
		bad "vmlinux missing ${sym}"
	fi
done
aarch64-linux-gnu-nm "${KBUILD}/drivers/ufs/host/ufs-exynos.ko" > "${OUTDIR}/verify-ufs-exynos.syms" 2>/dev/null || true
aarch64-linux-gnu-nm "${KBUILD}/drivers/ufs/core/ufshcd-core.ko" > "${OUTDIR}/verify-ufshcd-core.syms" 2>/dev/null || true
for sym in exynos_ufs_set_dma_mask exynos_ufs_async_probe_work exynos2100_ufs_drv_init; do
	if grep -q "${sym}" "${OUTDIR}/verify-ufs-exynos.syms"; then
		ok "ufs-exynos.ko has ${sym}"
	else
		bad "ufs-exynos.ko missing ${sym}"
	fi
done
if grep -q "ufshcd_queuecommand" "${OUTDIR}/verify-ufshcd-core.syms"; then
	ok "ufshcd-core.ko has ufshcd_queuecommand"
else
	bad "ufshcd-core.ko missing ufshcd_queuecommand"
fi
if python3 - "${REPO_DIR}/drivers/ufs/host/ufs-exynos.c" <<'PYEOF'
import re, sys
src = open(sys.argv[1]).read()
m = re.search(r"exynos2100_ufs_drvs\s*=\s*\{.*?\};", src, re.S)
if not m or ".drv_init\t\t= exynos2100_ufs_drv_init" not in m.group(0):
    sys.exit(1)
m2 = re.search(r"exynos2100_ufs_drv_init\(.*?\n\}", src, re.S)
if not m2 or "gs101_ufs_drv_init_common(ufs, false)" not in m2.group(0):
    sys.exit(1)
PYEOF
then
	ok "exynos2100_ufs_drvs disables UFSHCD_CAP_CLK_GATING / HIBERN8_WITH_CLK_GATING (#47)"
else
	bad "exynos2100_ufs_drvs still enables UFS clock gating"
fi
if grep -q "UFS DMA mask 32" "${REPO_DIR}/drivers/ufs/host/ufs-exynos.c" \
   && grep -q "exynos_ufs_set_dma_mask" "${OUTDIR}/verify-ufs-exynos.syms" \
   && grep -q "exynos_ufs_shareability" "${REPO_DIR}/drivers/ufs/host/ufs-exynos.c"; then
	ok "ufs-exynos enforces 32-bit DMA mask and IOCC shareability (#48)"
else
	bad "missing 32-bit DMA mask or IOCC shareability in ufs-exynos"
fi
if python3 - "${REPO_DIR}/drivers/clk/samsung/clk-exynos2100.c" <<'PYEOF'
import re, sys
src = open(sys.argv[1]).read()
for sym in ("CLK_GOUT_CMU_HSI0_USB31DRD", "CLK_GOUT_CMU_HSI0_DPGTC",
            "CLK_GOUT_CMU_PERIC0_IP0", "CLK_GOUT_CMU_PERIC0_IP1",
            "CLK_GOUT_CMU_HSI1_UFS_EMBD",
            "CLK_GOUT_HSI1_UFS_EMBD_ACLK",
            "CLK_GOUT_HSI1_UFS_EMBD_CLK_UNIPRO",
            "CLK_GOUT_HSI1_UFS_EMBD_FMP_CLK"):
    m = re.search(rf"GATE\({sym}\b.*?\)\s*,", src, re.S)
    if not m or "CLK_IS_CRITICAL" not in m.group(0):
        sys.exit(1)
PYEOF
then
	ok "CMU_TOP USB/PERIC0 and CMU_HSI1 UFS gates marked CLK_IS_CRITICAL"
else
	bad "CMU_TOP USB/PERIC0 or CMU_HSI1 UFS gates missing CLK_IS_CRITICAL"
fi
SH_BIN=$(command -v busybox >/dev/null 2>&1 && echo "busybox sh" || echo "sh")
UFS_SIM=$(mktemp -d)
mkdir -p "${UFS_SIM}/mods" "${UFS_SIM}/root/etc"
for m in phy-exynos-ufs.ko ufshcd-core.ko ufshcd-pltfrm.ko ufs-exynos.ko; do
	: > "${UFS_SIM}/mods/${m}"
done
if ${SH_BIN} -c '
set -e
export P3S_INIT_SOURCE_ONLY=1
export P3S_UFS_MODULES_DIR="'"${UFS_SIM}"'/mods"
export P3S_ROOT="'"${UFS_SIM}"'/root"
export P3S_CMDLINE="'"${UFS_SIM}"'/cmdline"
export P3S_LOG="'"${UFS_SIM}"'/ufs.log"
: > "${P3S_CMDLINE}"
. "'"${RESCUE_DIR}"'/initramfs/init"
insmod() {
    echo "${1##*/}" >> "'"${UFS_SIM}"'/insmod.order"
    [ "${1##*/}" != "ufs-exynos.ko" ]
}
if load_ufs_modules; then exit 1; fi
[ "$(tr "\n" " " < "'"${UFS_SIM}"'/insmod.order")" = "phy-exynos-ufs.ko ufshcd-core.ko ufshcd-pltfrm.ko ufs-exynos.ko " ]
grep -q "UFS insmod ufs-exynos.ko failed (USB/SSH unaffected)" "${P3S_LOG}"
' && ${SH_BIN} -c '
set -e
export P3S_INIT_SOURCE_ONLY=1
export P3S_UFS_MODULES_DIR="'"${UFS_SIM}"'/mods"
export P3S_ROOT="'"${UFS_SIM}"'/root"
export P3S_CMDLINE="'"${UFS_SIM}"'/cmdline"
export P3S_LOG="'"${UFS_SIM}"'/skip.log"
echo "console=ttyGS0 p3s.noufs" > "${P3S_CMDLINE}"
. "'"${RESCUE_DIR}"'/initramfs/init"
insmod() { exit 99; }
load_ufs_modules
grep -q "UFS module load skipped (rescue override)" "${P3S_LOG}"
'; then
	ok "load_ufs_modules loads in dependency order, survives UFS failure, and honors p3s.noufs"
else
	bad "load_ufs_modules host simulation failed"
fi
rm -rf "${UFS_SIM}"

section "p3s-reboot-recovery, p3s-flash-boot & p3s-ufs-stress host simulation (#48)"
REBOOT_SIM=$(mktemp -d)
mkdir -p "${REBOOT_SIM}/bin"
cat <<'EOF' > "${REBOOT_SIM}/bin/sync"
#!/bin/sh
echo "sync" >> "${REBOOT_SIM_LOG}"
EOF
cat <<'EOF' > "${REBOOT_SIM}/bin/devmem"
#!/bin/sh
echo "devmem $*" >> "${REBOOT_SIM_LOG}"
[ "${REBOOT_SIM_FAIL_DEVMEM:-0}" = "0" ]
EOF
cat <<'EOF' > "${REBOOT_SIM}/bin/busybox"
#!/bin/sh
echo "busybox $*" >> "${REBOOT_SIM_LOG}"
EOF
chmod 0755 "${REBOOT_SIM}/bin/sync" "${REBOOT_SIM}/bin/devmem" "${REBOOT_SIM}/bin/busybox"
if REBOOT_SIM_LOG="${REBOOT_SIM}/calls.log" PATH="${REBOOT_SIM}/bin:${PATH}" \
   sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-reboot-recovery" >/dev/null 2>&1 \
   && [ "$(tr '\n' ';' < "${REBOOT_SIM}/calls.log")" = "sync;devmem 0x1586080c 32 0x12345604;busybox reboot -f;" ]; then
	ok "p3s-reboot-recovery runs sync -> devmem 0x1586080c 32 0x12345604 -> busybox reboot -f"
else
	bad "p3s-reboot-recovery command sequence mismatch"
fi
: > "${REBOOT_SIM}/fail.log"
if ! REBOOT_SIM_LOG="${REBOOT_SIM}/fail.log" REBOOT_SIM_FAIL_DEVMEM=1 PATH="${REBOOT_SIM}/bin:${PATH}" \
     sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-reboot-recovery" >/dev/null 2>&1 \
     && ! grep -q "busybox reboot" "${REBOOT_SIM}/fail.log"; then
	ok "p3s-reboot-recovery aborts before reboot if devmem fails"
else
	bad "p3s-reboot-recovery failed to abort on devmem failure"
fi
rm -rf "${REBOOT_SIM}"

FLASH_SIM=$(mktemp -d)
mkdir -p "${FLASH_SIM}/dev/block/by-name" "${FLASH_SIM}/sys/class/block/sda13" "${FLASH_SIM}/sys/class/block/sda15" "${FLASH_SIM}/run"
dd if=/dev/zero of="${FLASH_SIM}/dev/sda13" bs=4096 count=1 status=none
dd if=/dev/zero of="${FLASH_SIM}/dev/sda15" bs=4096 count=1 status=none
dd if=/dev/urandom of="${FLASH_SIM}/newboot.img" bs=4096 count=1 status=none
NEW_SHA=$(sha256sum "${FLASH_SIM}/newboot.img" | awk '{print $1}')
echo 8 > "${FLASH_SIM}/sys/class/block/sda13/size"
printf 'DEVNAME=sda13\nPARTN=13\nPARTNAME=boot\n' > "${FLASH_SIM}/sys/class/block/sda13/uevent"
echo 8 > "${FLASH_SIM}/sys/class/block/sda15/size"
printf 'DEVNAME=sda15\nPARTN=15\nPARTNAME=recovery\n' > "${FLASH_SIM}/sys/class/block/sda15/uevent"
ln -sf "${FLASH_SIM}/dev/sda13" "${FLASH_SIM}/dev/block/by-name/boot"
if P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${FLASH_SIM}/dev" P3S_SYSFS_DIR="${FLASH_SIM}/sys" \
   P3S_RUN_DIR="${FLASH_SIM}/run" P3S_EXPECTED_BOOT_SIZE=4096 P3S_TEST_AVAIL_BYTES=16777216 \
   P3S_TEST_SKIP_BLOCKDEV=1 \
   sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-flash-boot" "${FLASH_SIM}/newboot.img" "${NEW_SHA}" >/dev/null 2>&1 \
   && [ "$(sha256sum "${FLASH_SIM}/dev/sda13" | awk '{print $1}')" = "${NEW_SHA}" ]; then
	ok "p3s-flash-boot writes valid PARTNAME=boot (sda13) and verifies readback"
else
	bad "p3s-flash-boot positive test failed"
fi
ln -sf "${FLASH_SIM}/dev/sda15" "${FLASH_SIM}/dev/block/by-name/boot"
if ! P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${FLASH_SIM}/dev" P3S_SYSFS_DIR="${FLASH_SIM}/sys" \
     P3S_RUN_DIR="${FLASH_SIM}/run" P3S_EXPECTED_BOOT_SIZE=4096 P3S_TEST_AVAIL_BYTES=16777216 \
     P3S_TEST_SKIP_BLOCKDEV=1 \
     sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-flash-boot" "${FLASH_SIM}/newboot.img" "${NEW_SHA}" >/dev/null 2>&1; then
	ok "p3s-flash-boot refuses non-sda13 / PARTNAME=recovery target"
else
	bad "p3s-flash-boot failed to block sda15 / PARTNAME=recovery"
fi
ln -sf "${FLASH_SIM}/dev/sda13" "${FLASH_SIM}/dev/block/by-name/boot"
if ! P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${FLASH_SIM}/dev" P3S_SYSFS_DIR="${FLASH_SIM}/sys" \
     P3S_RUN_DIR="${FLASH_SIM}/run" P3S_EXPECTED_BOOT_SIZE=4096 P3S_TEST_AVAIL_BYTES=16777216 \
     P3S_TEST_SKIP_BLOCKDEV=1 \
     sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-flash-boot" "${FLASH_SIM}/newboot.img" \
     "0000000000000000000000000000000000000000000000000000000000000000" >/dev/null 2>&1; then
	ok "p3s-flash-boot refuses mismatched pre-write sha256"
else
	bad "p3s-flash-boot failed to catch bad pre-write sha256"
fi
dd if=/dev/zero of="${FLASH_SIM}/badreadback.img" bs=4096 count=1 status=none
if ! P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${FLASH_SIM}/dev" P3S_SYSFS_DIR="${FLASH_SIM}/sys" \
     P3S_RUN_DIR="${FLASH_SIM}/run" P3S_EXPECTED_BOOT_SIZE=4096 P3S_TEST_AVAIL_BYTES=16777216 \
     P3S_TEST_SKIP_BLOCKDEV=1 P3S_TEST_READBACK_DEV="${FLASH_SIM}/badreadback.img" \
     sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-flash-boot" "${FLASH_SIM}/newboot.img" "${NEW_SHA}" >/dev/null 2>&1; then
	ok "p3s-flash-boot detects readback sha256 mismatch"
else
	bad "p3s-flash-boot failed to detect readback mismatch"
fi
rm -rf "${FLASH_SIM}"

STRESS_SIM=$(mktemp -d)
mkdir -p "${STRESS_SIM}/dev/block/by-name" "${STRESS_SIM}/sys/class/block/sda34" "${STRESS_SIM}/sys/class/block/sda13"
truncate -s 20971520 "${STRESS_SIM}/dev/sda34"
truncate -s 4194304 "${STRESS_SIM}/dev/sda13"
echo 40960 > "${STRESS_SIM}/sys/class/block/sda34/size"
echo 0 > "${STRESS_SIM}/sys/class/block/sda34/ro"
printf 'DEVNAME=sda34\nPARTN=34\nPARTNAME=userdata\n' > "${STRESS_SIM}/sys/class/block/sda34/uevent"
echo 8192 > "${STRESS_SIM}/sys/class/block/sda13/size"
printf 'DEVNAME=sda13\nPARTN=13\nPARTNAME=boot\n' > "${STRESS_SIM}/sys/class/block/sda13/uevent"
ln -sf "${STRESS_SIM}/dev/sda34" "${STRESS_SIM}/dev/block/by-name/userdata"
if P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${STRESS_SIM}/dev" P3S_SYSFS_DIR="${STRESS_SIM}/sys" \
   P3S_TEST_SKIP_BLOCKDEV=1 P3S_TEST_SKIP_DMESG=1 P3S_TEST_NO_DIRECT=1 \
   sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-ufs-stress" --confirm-userdata-wipe \
   --streams 3 --chunk-mib 4 --bs-mib 4 --persist-out "${STRESS_SIM}/persist.txt" >/dev/null 2>&1 \
   && P_OFF=$(awk '{print $1}' "${STRESS_SIM}/persist.txt") \
   && P_SHA=$(awk '{print $2}' "${STRESS_SIM}/persist.txt") \
   && P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${STRESS_SIM}/dev" P3S_SYSFS_DIR="${STRESS_SIM}/sys" \
      P3S_TEST_SKIP_BLOCKDEV=1 \
      sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-ufs-stress" --verify-persist "${P_SHA}" --persist-offset-mib "${P_OFF}" >/dev/null 2>&1; then
	ok "p3s-ufs-stress runs 3x parallel write+readback checksums and verifies persistence on userdata (sda34)"
else
	bad "p3s-ufs-stress positive simulation failed"
fi
if ! P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${STRESS_SIM}/dev" P3S_SYSFS_DIR="${STRESS_SIM}/sys" \
     P3S_TEST_SKIP_BLOCKDEV=1 \
     sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-ufs-stress" --verify-persist "0000000000000000000000000000000000000000000000000000000000000000" --persist-offset-mib "${P_OFF}" >/dev/null 2>&1; then
	ok "p3s-ufs-stress detects persistence checksum mismatch"
else
	bad "p3s-ufs-stress failed to detect persistence mismatch"
fi
ln -sf "${STRESS_SIM}/dev/sda13" "${STRESS_SIM}/dev/block/by-name/userdata"
if ! P3S_TEST_ALLOW_NONROOT=1 P3S_DEV_DIR="${STRESS_SIM}/dev" P3S_SYSFS_DIR="${STRESS_SIM}/sys" \
     P3S_TEST_SKIP_BLOCKDEV=1 P3S_TEST_SKIP_DMESG=1 P3S_TEST_NO_DIRECT=1 \
     sh "${RESCUE_DIR}/initramfs/usr/sbin/p3s-ufs-stress" --confirm-userdata-wipe --streams 1 --chunk-mib 4 --bs-mib 4 >/dev/null 2>&1; then
	ok "p3s-ufs-stress refuses non-sda34 / non-userdata target"
else
	bad "p3s-ufs-stress failed to reject sda13 target"
fi
rm -rf "${STRESS_SIM}"

section "packaged boot.img (if present)"
BOOTIMG="${OUTDIR}/boot.img"
AVBTOOL="${P3S_AVBTOOL:-/home/gregor/.local/var/pmbootstrap/chroot_native/usr/bin/avbtool}"
if [ -s "${BOOTIMG}" ]; then
	if [ "$(stat -c %s "${BOOTIMG}")" = "67108864" ]; then
		ok "boot.img size is 67108864 bytes"
	else
		bad "boot.img size is $(stat -c %s "${BOOTIMG}"), expected 67108864"
	fi
	if [ -x "${AVBTOOL}" ] && "${AVBTOOL}" verify_image --image "${BOOTIMG}" >/dev/null 2>&1; then
		ok "avbtool verify_image passed"
	else
		bad "avbtool verify_image failed"
	fi
	UNPACK_DIR=$(mktemp -d)
	if unpack_bootimg --boot_img "${BOOTIMG}" --out "${UNPACK_DIR}" > "${UNPACK_DIR}/hdr.txt" 2>&1; then
		if grep -q "boot image header version: 3" "${UNPACK_DIR}/hdr.txt" \
		   && cmp -s "${UNPACK_DIR}/kernel" "${IMAGE}" \
		   && cmp -s "${UNPACK_DIR}/ramdisk" "${INITRAMFS}"; then
			ok "boot.img header v3 matches built Image and initramfs"
		else
			bad "boot.img header or payloads differ from built artifacts"
		fi
	else
		bad "unpack_bootimg failed on ${BOOTIMG}"
	fi
	rm -rf "${UNPACK_DIR}"
fi

echo
echo "Summary: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
