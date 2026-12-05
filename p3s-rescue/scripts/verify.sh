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
         COMMON_CLK_SAMSUNG EXYNOS_ARM64_COMMON_CLK \
         MFD_SEC_CORE MFD_SEC_I2C REGULATOR_S2DOS05 \
         INPUT_TOUCHSCREEN TOUCHSCREEN_S6SY761 \
         NET PACKET UNIX INET DEVTMPFS TMPFS BLK_DEV_INITRD RD_GZIP \
         DRM DRM_SIMPLEDRM DRM_FBDEV_EMULATION FB FRAMEBUFFER_CONSOLE \
         FONTS FONT_TER16x32 INPUT_EVDEV KEYBOARD_GPIO \
         PSTORE PSTORE_CONSOLE PSTORE_PMSG PSTORE_CONSOLE_TO_PMSG PSTORE_RAM IKCONFIG IKCONFIG_PROC; do
	require_cfg "$s" y
done
require_cfg ARM64_TEXT_OFFSET "0x80000"
require_cfg BUILTIN_DTB_NAME "exynos/exynos2100-p3s"
require_cfg BUILTIN_DTB_COMPAT "samsung,p3s"
require_cfg LOCALVERSION "-p3s-rescue"
if grep -qE "^CONFIG_MODULES=y" "${CONFIG}" 2>/dev/null; then
	bad "CONFIG_MODULES=y (must be built-in only)"
else
	ok "CONFIG_MODULES is not set"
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
   && grep -q 'compatible = "samsung,exynos2100-cmu-peric0"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "maxim,max77705-typec"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "maxim,max77705-charger"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "samsung,s2dos05"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "samsung,s6sy792"' "${OUTDIR}/verify-dtb.dts" \
   && grep -q 'compatible = "samsung,exynos850-usi"' "${OUTDIR}/verify-dtb.dts"; then
	ok "DTB has simple-framebuffer, DECON0 trig, no-map ramoops, CMU_PERIC0, USI, MAX77705, S2DOS05, and S6SY792 touch"
else
	bad "DTB missing required nodes (simple-framebuffer/DECON0/CMU_PERIC0/USI/MAX77705/S2DOS05/S6SY792)"
fi

section "initramfs contents"
CPIO_DIR=$(mktemp -d)
(cd "${CPIO_DIR}" && gzip -dc "${INITRAMFS}" | cpio -idm --no-absolute-filenames >/dev/null 2>&1)
for f in init bin/busybox usr/sbin/dropbear usr/bin/dropbearkey usr/bin/sudo \
         usr/lib/p3s-gadget.sh usr/bin/rescue-menu usr/bin/rescue-menu-keys \
         usr/bin/rescue-telnet usr/sbin/p3s-blockmap etc/rescue.conf etc/sudoers; do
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
rm -rf "${CPIO_DIR}"

section "hardened kernel symbols"
if grep -q "eth_note_gadget" "${OUTDIR}/verify-vmlinux.syms"; then
	ok "vmlinux includes u_ether eth_note_gadget guard"
else
	bad "vmlinux missing u_ether eth_note_gadget guard"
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
export P3S_LOG="$1/gadget.log"
export P3S_BIND_TRIES=1
export P3S_UDC_TRIES=1
. "$2"
p3s_gadget_setup
echo "status=$P3S_GADGET_STATUS stage=$P3S_GADGET_STAGE udc=$P3S_GADGET_UDC linked=$P3S_GADGET_LINKED"
EOF
if sh "${SIM_DIR}/run-sim.sh" "${SIM_DIR}" "${RESCUE_DIR}/initramfs/usr/lib/p3s-gadget.sh" | grep -q "status=0 stage=bound udc=10e00000.usb" \
   && [ "$(cat "${SIM_DIR}/cfg/usb_gadget/p3s/functions/ncm.usb0/dev_addr" 2>/dev/null)" = "02:50:33:50:00:01" ] \
   && [ "$(cat "${SIM_DIR}/cfg/usb_gadget/p3s/functions/ncm.usb0/host_addr" 2>/dev/null)" = "02:50:33:50:00:02" ]; then
	ok "p3s-gadget.sh binds ACM+NCM+RNDIS with deterministic MACs to fake UDC"
else
	bad "p3s-gadget.sh simulation failed"
fi
rm -rf "${SIM_DIR}"

section "UFS storage & real CMU clocks (#14)"
DTS14=$(mktemp)
dtc -I dtb -O dts "${DTB}" > "${DTS14}" 2>/dev/null || true
for sym in CONFIG_SCSI_UFSHCD CONFIG_SCSI_UFSHCD_PLATFORM CONFIG_SCSI_UFS_EXYNOS \
	   CONFIG_PHY_SAMSUNG_UFS CONFIG_SCSI_UFS_CRYPTO; do
	if grep -q "^${sym}=y" "${CONFIG}"; then
		ok "${sym}=y"
	else
		bad "missing ${sym}=y in .config"
	fi
done
if grep '^CONFIG_CMDLINE=' "${CONFIG}" | grep -qE 'clk_ignore_unused|pd_ignore_unused'; then
	bad "CONFIG_CMDLINE still carries clk_ignore_unused or pd_ignore_unused"
else
	ok "CONFIG_CMDLINE retired clk_ignore_unused and pd_ignore_unused"
fi
if grep -qE 'clk_ignore_unused|pd_ignore_unused' "${DTS14}"; then
	bad "DTB bootargs still carries clk_ignore_unused or pd_ignore_unused"
else
	ok "DTB bootargs retired clk_ignore_unused and pd_ignore_unused"
fi
for node in 'clock-controller@1a330000' 'clock-controller@10a00000' 'clock-controller@11000000' \
	    'syscon@11020000' 'pinctrl@10730000' 'pinctrl@11040000' \
	    'phy@13104000' 'ufs@13100000' 'regulator-ufs-vcc'; do
	if grep -q "${node}" "${DTS14}"; then
		ok "DTB has ${node}"
	else
		bad "DTB missing ${node}"
	fi
done
if grep -q 'samsung,exynos2100-ufs' "${DTS14}" && grep -q 'samsung,exynos2100-ufs-phy' "${DTS14}"; then
	ok "DTB enables samsung,exynos2100-ufs and samsung,exynos2100-ufs-phy"
else
	bad "DTB missing samsung,exynos2100-ufs or samsung,exynos2100-ufs-phy"
fi
rm -f "${DTS14}"

section "Mali-G78 GPU & ACE-Lite coherency (#13)"
DTS13=$(mktemp)
dtc -I dtb -O dts "${DTB}" > "${DTS13}" 2>/dev/null || true
if grep -q "^CONFIG_DRM_PANFROST=y" "${CONFIG}"; then
	ok "CONFIG_DRM_PANFROST=y"
else
	bad "missing CONFIG_DRM_PANFROST=y in .config"
fi
if grep -q 'gpu@18500000' "${DTS13}" && grep -q 'samsung,exynos2100-mali' "${DTS13}"; then
	ok "DTB has gpu@18500000 (samsung,exynos2100-mali)"
else
	bad "DTB missing gpu@18500000 or samsung,exynos2100-mali"
fi
if sed -n '/gpu@18500000/,/};/p' "${DTS13}" | grep -q 'dma-coherent' && \
   sed -n '/gpu@18500000/,/};/p' "${DTS13}" | grep -q 'status = "okay"'; then
	ok "DTB enables gpu@18500000 with dma-coherent"
else
	bad "DTB gpu@18500000 missing dma-coherent or status okay"
fi
rm -f "${DTS13}"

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
