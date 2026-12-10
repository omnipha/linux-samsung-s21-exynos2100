# Display Gray After Idle Blank & Delayed Power-Key Wake (`p3s` / `mb011`, Issue #129)

## 1. Current `v83` Panel & DCS Command Path (Source Analysis)

1. **Why DPMS Off does not power off the panel on `v83`:**
   - Scanout runs on `/chosen/framebuffer` (`simple-framebuffer`) via `drivers/gpu/drm/sysfb/simpledrm.c:580-590,931-1003` (`DRM_SYSFB_CRTC_HELPER_FUNCS` in `drivers/gpu/drm/sysfb/drm_sysfb_helper.h:170-172` defines only `.mode_valid` and `.atomic_check` — no `.atomic_enable` or `.atomic_disable`). `drm_sysfb_plane_helper_atomic_disable()` (`drivers/gpu/drm/sysfb/drm_sysfb_modeset.c:373-405`) clears `sysfb->fb_addr` (`memset_io(dst_vmap, 0, ...)`) on plane disable.
   - `p3s-dpms-bl-sync` (`p3s-rescue/scripts/build-rootfs.sh:491-569`) polls `/sys/class/drm/card*-*/dpms` (`0.15 s`) and writes `4` (`!= "On"`) or `0` (`== "On"`) to `/sys/class/backlight/s6e3had-backlight/bl_power`.
   - `bl_power_store()` (`drivers/video/backlight/backlight.c:145-175`) invokes `exynos_dsim_bl_update_status()` (`drivers/video/backlight/exynos_dsim_bl.c:202-231`), which maps `backlight_is_blank(bd) || brightness <= 0` to `dbv = 0` (`:219-220`) and calls `exynos_dsim_bl_send_dbv()` (`:146-200`).
   - `exynos_dsim_bl_send_dbv()` waits for `exynos_dsim_bl_hw_ready()` (`DSIM_VERSION == 0x02060000`, Command Mode active, `WORDCLK_EN | ESCCLK_EN`), `exynos_dsim_bl_wait_blanking()` (`!FRM_PROCESSING`, lanes `STOPSTATE`, TX FIFOs empty), clears `ESCMODE_CMD_LPDT`, writes `DSIM_PAYLOAD` + `DSIM_PKTHDR` bracketed by `CMD_PKT_GO_EN`, and checks `FIFOCTRL` + `INTSRC`.

2. **Which DCS commands can be issued today vs. hardware capability:**
   - **Runnable from `v83` without kernel changes:** **Only DCS `0x51` (`MIPI_DCS_SET_DISPLAY_BRIGHTNESS`, 11-bit `[0x51, msb, lsb]`)** via `MIPI_DSI_DCS_LONG_WRITE` (`0x39`) (`exynos_dsim_bl.c:170-171`). There is no debugfs hook, no raw DCS sysfs/ioctl attribute (`:245-316`), and no `/dev/mem` (`CONFIG_DEVMEM` unset in `arch/arm64/configs/p3s_rescue_defconfig`). `exynos_dsim_bl_get_brightness()` (`:233-243`) returns cached `current_dbv` without reading hardware. **Sending DCS `0x28`/`0x29` or reading DCS registers is NOT possible from userspace/debugfs on `v83` and requires a kernel change.**
   - **`0x28` (Display Off) / `0x29` (Display On) path comparison (follow-up kernel work):** Uses the exact same DSIM0 TX path (`hw_ready`, blanking wait, `CMD_PKT_GO_EN`, `DSIM_PKTHDR`, `FIFOCTRL`/`INTSRC`), except using `MIPI_DSI_DCS_SHORT_WRITE` (`0x05`) directly in `DSIM_PKTHDR` (`0x0058`) with no `DSIM_PAYLOAD` write (`vendor:drivers/video/fbdev/exynos/dpu30/cal_2100/regs-dsim.h:224-230`, `dsim_reg.c:2419-2430`, `dsim_drv.c:673-674`; `vendor:panel-samsung-s6e3had.c:122,255,416`).
   - **DCS/Generic readback (`0x0A` RDDPM, `0x0D` RDDISPM, `0x52` RDDISBV; `0x53` WRCTRLD readback is `0x54` RDCTRLD per `s6e3had.c:2072-2114`):** Impossible on running `v83` without new code. At the DSIM0 register block (`0x19ec0000`, `0x300` span covers `DSIM_RXFIFO` `0x0060`, `FIFOCTRL_EMPTY_RX` `BIT(12)`, `INTSRC_RX_DATA_DONE` `BIT(18)`, `regs-dsim.h:191-198,235,246`), reads share `DSIM_PKTHDR` TX **with** BTA enabled (`DSIM_PKTHDR_BTA_TYPE(1)` = `BIT(24)`), `MIPI_DSI_SET_MAXIMUM_RETURN_PACKET_SIZE` (`0x37`), and `RXFIFO` reads (`vendor:dsim_drv.c:686-693,747-830`), carrying BTA timeout stall risk (`:781-790`) if the panel fails to turn around.

## 2. Diagnostic Plan on `v83` (`p3s-blank-diag.sh`)

- **Script:** `p3s-rescue/scripts/p3s-blank-diag.sh` (tests: `p3s-rescue/scripts/test-blank-diag.sh`).
- **Command:**
  ```bash
  ./p3s-rescue/scripts/p3s-blank-diag.sh --run 192.168.178.155
  ```
- **What it measures without modifying the kernel:**
  1. Verifies `boot_id`, `pstore`, connected DRM `dpms`, `/sys/class/backlight/s6e3had-backlight`, `/dev/fb0`, and Wayland output (`wlr-randr`), and documents runtime DCS interface availability (`write_0x51` only).
  2. **Phase A (blank without black fill):** saves `/dev/fb0`, runs `wlr-randr --off`, waits `--wait-secs` (default `2 s`), records `dpms`, `bl_power`, `brightness`, `actual_brightness`, `/dev/fb0` SHA-256 + non-zero byte count, battery `status`/`current_now`, then wakes (`wlr-randr --on`).
  3. **Phase B (black fill + blank):** zeros `/dev/fb0`, runs `wlr-randr --off`, waits `2 s`, records the same metrics, restores saved `/dev/fb0`, then wakes (`wlr-randr --on`). An `EXIT` trap guarantees `/dev/fb0` restore and display wake even on abort.
  4. **Phase C (`KEY_POWER` wake symptom):** samples `s2mps23-pwrkey` IRQ counts (`/proc/interrupts`) before/after plus the bounded `--journal-mins` window (`p3s-dpms-bl-sync`, `systemd-logind`, `keel`, `dmesg`).
- **What SSH cannot measure:** optical panel darkness (`v83` has no DCS readback, and `battery/current_now` under `status=Full` cannot prove dark current), and short runs examine historical journal rather than waiting >10 minutes.

## 3. Acceptance Criteria for `#129`

1. **Baseline diagnostic (completed on `v83`):** `p3s-blank-diag.sh --run` completed on `mb011` (`2026-12-10 06:08 UTC`, `boot_id` `6b117458`, comment `7576958464`): `BLANK_DIAG_OK MEASURED reason=fb0_retained_on_dpms_off_separated` (`Phase A fb0_nonzero=1526664`, `Phase B fb0_nonzero=0`, both `dpms=Off`, `bl_power=4`, `actual_brightness=0`). Because optical blackness cannot be verified over SSH and `current_now` under `status=Full` is invalid, the kernel `0x28`/`0x29` change is required.
2. **Kernel DCS `0x28`/`0x29` change (`drivers/video/backlight/exynos_dsim_bl.c`) & hardware acceptance:**
   - **Implementation:** On blank entry (`backlight_is_blank(bd) || brightness <= 0` when `!blanked`), `exynos_dsim_bl_update_status()` sends **DCS `0x28` (`MIPI_DCS_SET_DISPLAY_OFF`)** via `MIPI_DSI_DCS_SHORT_WRITE` (`0x05`, no `PAYLOAD`), sets `blanked = true`, and still sends `DCS 0x51 DBV 0`. On wake entry (`!want_blank && blanked`), it sends **DCS `0x29` (`MIPI_DCS_SET_DISPLAY_ON`)** via `0x05`, clears `blanked = false`, and still sends the requested DBV. Repeated updates without a blank/unblank edge do not re-emit `0x28`/`0x29`; DCS `0x10`/`0x11` (sleep-in/out) is never sent; TX errors log ratelimited, still attempt DBV, and always release `dsim_bl->lock`.
   - **Host verification:** `p3s-rescue/scripts/test-exynos-dsim-bl.sh` (`11/11 PASS`), arm64 `W=1` `exynos_dsim_bl.o` compile, and `checkpatch.pl --strict` (`0` errors/warnings/checks).
   - **Hardware acceptance (pending next supervisor-built kernel image + owner check):**
     1. Panel is **visibly black** (no gray glow) after idle blank and `KEY_POWER` blank, confirmed by the owner.
     2. Wake succeeds reliably across **20 blank/wake cycles after a `>10 min` blank** with `s2mps23-pwrkey` / touch IRQ counters, `dpms=On`, `bl_power=0`, `actual_brightness > 0`, `pstore` empty, and session usable.
     3. `#129` stays **OPEN** until the owner confirms.

## 4. `v85-dcs2829` Boot Image Package (`BOOT-READY`)

Built host-only from clean `main` `6f9293da4ccbdedf901034f4f0eda649bfc1352d` (PR `#131`) via throwaway worktree with `P3S_WLAN_FW_DIR` staged and packaged into `/home/gregor/phone-second-life-data/mb011/images/v85-dcs2829/` (Mode `700`/`600`, device untouched):

- **Status (`FLASH-REQUEST.txt`):** `BOOT-READY` (boot partition only; never touch `recovery`, `vbmeta`, `dtbo`, or `vendor_boot`).
- **Fallback:** `/home/gregor/phone-second-life-data/mb011/images/v83-panel-mm-fwdevlink/boot.img` (`sha256: f5c2452b5743bc1c7891e351b815d3f5501718873c4122d4de3ed714a1d762ce`; never use `v82` or `v63`/`v64`/`v65`/`v66`/`v69`/`v75`/`v76`/`v77`).
- **Artifacts:**
  - `boot.img` (`67108864` B): `20113ca3d93d4931e2ec62f92dbda0d01badcc37fd34cc57dea3c18ee24ad8bb`
  - `Image` (`24132096` B): `f3b7f534c8777be6c899446272c714a04094108b649bbc1153c3e3ae27a63a3d`
  - `exynos2100-p3s.dtb` (`33272` B): `595772c3123058f37e5e1df9c78861ee5f10dab7377a47c744633710dc2772a0`
  - `initramfs.cpio.gz` (`8865122` B): `ae1b930cfdab7e3ee2124d023f99e3cbb76c2403f4fc05cc4cdf2b1b202b3097`
  - `.config` (`133213` B): `eb68f1eea41acf1255baf3fb2c858f7f9167e073c6bed355bf9c35572e6e4b33`
- **Host Verification & Unpacked Proof:**
  - `p3s-rescue/scripts/verify.sh /tmp/p3s-v85-out`: **`385 passed, 0 failed`** (`exit 0`, `avbtool verify_image PASS`).
  - `p3s-rescue/scripts/test-simpledrm-panel.sh --outdir /tmp/p3s-v85-out`: **`ALL_TESTS_PASSED (5)`**.
  - `p3s-rescue/scripts/test-packaged-bootimg.sh --pkg-dir .../v85-dcs2829 --ref-dir .../v83-panel-mm-fwdevlink`: **`PKG_RESULT=PASS`** (`dtb_offset=0xd2a300`, `panel=71x158`, `uaif2=disabled`, `sound=disabled`, `subsys=samsung-p3s/samsung-p3s`, `BCM.samsung,p3s.hcd` + `brcmfmac4389-pcie.{bin,clm_blob,txt}` SHA-256 match local inputs, `262/262` ramdisk files and `20/20` `.ko` identical to `v83`, `cirrus=NONE`).
  - Unpacked `Image` (`sha256: f3b7f534c8777be6c899446272c714a04094108b649bbc1153c3e3ae27a63a3d`) contains `"Exynos DSIM0 DCS 0x51 + 0x28/0x29 backlight ready (dbv %u..%u, default %u, enable=%u)"` and `vmlinux` `exynos_dsim_bl_update_status` disassembly emits `mov w1, #0x2805` and `mov w1, #0x2905` calls to `exynos_dsim_bl_send_pkt`.
