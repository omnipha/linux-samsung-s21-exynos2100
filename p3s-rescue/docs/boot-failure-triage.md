# p3s-rescue v14 Boot-Failure Triage Tree (`v14-gadget-retry`)

Target unit: `mb011` (Samsung Galaxy S21 Ultra 5G, `SM-G998B`, Exynos 2100 / `p3s`).
Reference image: `v14-gadget-retry` (`afb5cc87e` / `main` `73a9cea4c`, `boot.img` `67108864` bytes, SHA-256 `91f4135a2845607ed07b909fe23f0bdb3e95510bdb4c196c9c4c92d71d74561c`, expected `UTS_VERSION` `#1 SMP PREEMPT 1796538463`; `v13` `CMU_TOP` `CLK_IS_CRITICAL` gates in `drivers/clk/samsung/clk-exynos2100.c:218-236` + single-variable PID 1 USB gadget retry/rebind loop in `p3s-rescue/initramfs/init:126-157,200-215,242-252` and `p3s-rescue/initramfs/usr/lib/p3s-gadget.sh:35-47,70-91,112-126`).

> Scope: facts and file/line references from this repository only. Measurement entrypoints:
> - Host USB / SSH probe: [`p3s-rescue/scripts/measure.sh`](../scripts/measure.sh)
> - TWRP recovery probe (`/sys/fs/pstore`, `/proc/last_kmsg`, `boot` partition SHA-256): [`p3s-rescue/scripts/measure-twrp.sh`](../scripts/measure-twrp.sh)

---

## Quick Triage Decision Tree

```text
Reboot from TWRP -> System
  |
  +-- No M1..M4 screen bands, returns to TWRP or stays black
  |     -> Failed at Stage 1 (boot.img header / offset / DTB / sboot handoff)
  |
  +-- Screen shows partial bands M1..M4 / C1..C3, no C4/C8 and no pmsg-ramoops-0 logs
  |     -> Failed at Stage 1/2/3 before postcore_initcall(ramoops_init) or panic in initramfs unpack
  |
  +-- Screen shows C3/C4 and/or /sys/fs/pstore/pmsg-ramoops-0 has mainline boot logs, no C8 pink
  |     -> Failed at Stage 2/3 (initramfs unpack or simpledrm/pre-/init kernel boot)
  |
  +-- Screen shows C8 pink, pmsg-ramoops-0 has "Run /init as init process", no "p3s-rescue: init start"
  |     -> Failed at Stage 4 (/init execution)
  |
  +-- pmsg-ramoops-0 has "init start", C5 teal missing or "stage=2:udc-absent"
  |     -> Failed at Stage 5 (UDC 10e00000.usb)
  |
  +-- C5 teal present, C6 dark red ("bind-failed-*") OR no 18d1:4ee2 on host
  |     -> Failed at Stage 6 (ConfigFS gadget bind / Type-C / DWC3 role)
  |
  +-- 18d1:4ee2 on host, C6 violet, missing C7 spring green or no cdc_ncm/ttyACM0/ping
  |     -> Failed at Stage 7 (NCM / ACM link or host udev)
  |
  +-- ping 172.16.42.2 OK, ssh root@172.16.42.2 fails
        -> Failed at Stage 8 (dropbear / authorized_keys)
```

### Screen Milestone Ladder (`CONFIG_P3S_DIAG=y`)

`arch/arm64/configs/p3s_rescue_defconfig:27` enables `CONFIG_P3S_DIAG=y`, which paints 128-row horizontal colour bands into `0xfa000000` (stride `5760` B, `a8r8g8b8`) and kicks `DECON0` (`0x19f00000`):

| Band | Rows | Colour | Kernel site | File / line |
|---|---|---|---|---|
| `M1` | `0..127` | White (`0xffffffff`) | `primary_entry` (MMU off) + `p3s_decon_refresh m1` | `arch/arm64/kernel/head.S:169-173` |
| `M1b` | `256..383` | Green (`0xff00ff00`) | After `__pi_create_init_idmap` | `arch/arm64/kernel/head.S:208-211` |
| `M3` | `384..511` | Blue (`0xff0000ff`) | After `__enable_mmu` (ID map active) | `arch/arm64/kernel/head.S:611-614` |
| `M4` | `512..639` | Magenta (`0xffff00ff`) | After `__pi_early_map_kernel` | `arch/arm64/kernel/head.S:623-626` |
| `M2` | `128..255` | Red (`0xffff0000`) | `__primary_switched` (TTBR1 active) + `p3s_decon_refresh m2` | `arch/arm64/kernel/head.S:314-318` |
| `C1` | `640..767` | Yellow (`0xffffff00`) | `start_kernel()` entry | `init/main.c:993`, `arch/arm64/kernel/p3s_diag_bands.c:130` |
| `C2` | `768..895` | Cyan (`0xff00ffff`) | `setup_arch()` returned | `init/main.c:1013` |
| `C3` | `896..1023` | Orange (`0xffffa500`) | `console_init()` returned | `init/main.c:1136` |
| `C4` | `1024..1151` | Chartreuse (`0xff80ff00`) | `do_basic_setup()` returned | `init/main.c:1687` |
| `C5` | `2304..2431` | Teal (`0xff008080`) | `usb_add_gadget()` registered UDC | `drivers/usb/gadget/udc/core.c:1471` |
| `C6` | `2432..2559` | Violet (`0xff9400d3`) / Dark Red (`0xff8b0000`) | `gadget_bind_driver()` bound (or fail) | `drivers/usb/gadget/udc/core.c:1683,1698` |
| `C7` | `2560..2687` | Spring Green (`0xff00ff7f`) | `gether_connect()` USB carrier on | `drivers/usb/gadget/function/u_ether.c:1200` |
| `C8` | `2688..2815` | Pink (`0xffffc0cb`) / Dark Red (`0xff8b0000`) | `run_init_process("/init")` attempted (or exec fail) | `init/main.c:1491-1494` |

---

## Stage-by-Stage Failure Analysis

### Stage 1: `boot.img` Header / Offset / DTB (Bootloader Handoff)

- **Mechanism in repo**:
  - `p3s-rescue/scripts/package-bootimg.sh:61-131` packages an Android header-v3 `boot.img` (`67108864` B, `os_version=11.0.0`, `os_patch_level=2026-01`, `avbtool add_hash_footer --partition_name boot --algorithm NONE`).
  - `sboot` loads `Image` at `0x80008000` (`text_offset=0x80000`, `arch/arm64/configs/p3s_rescue_defconfig:26`, `arch/arm64/kernel/head.S:63`) below the `0x81f00000` DTB load address (`p3s-rescue/scripts/verify.sh:35-37`).
  - `CONFIG_BUILTIN_DTB=y`, `CONFIG_BUILTIN_DTB_NAME="exynos/exynos2100-p3s"`, `CONFIG_BUILTIN_DTB_COMPAT="samsung,p3s"`, `CONFIG_BUILTIN_DTB_FORCE=y` (`arch/arm64/configs/p3s_rescue_defconfig:30-33`) make `early_map_kernel()` (`arch/arm64/kernel/pi/map_kernel.c:252`) and `setup_machine_fdt()` (`arch/arm64/kernel/setup.c:190-199`) ignore sboot's `x0` FDT pointer and use embedded `__dtb_start` (`__dtb_exynos2100_p3s_begin`, `scripts/Makefile.vmlinux:40-51`).
- **Expected log lines** (buffered in printk until Stage 3 `ramoops` / `fbcon` registers):
  - `Booting Linux on physical CPU 0x...` (`arch/arm64/kernel/setup.c:98`)
  - `Linux version ... (p3s-rescue@p3s-rescue) ...` (`init/main.c:1011`)
  - `Machine model: Samsung Galaxy S21 Ultra 5G (SM-G998B)` (`arch/arm64/kernel/setup.c:232`, `arch/arm64/boot/dts/exynos/exynos2100-p3s.dts:16`)
  - `Kernel command line: console=ttyGS0 loglevel=8 ignore_loglevel panic=10 panic_on_oops=1 fbcon=font:TER16x32 console=tty0 printk.devkmsg=on ramoops.mem_address=0x8f000000 ...` (`init/main.c:1027`, `arch/arm64/configs/p3s_rescue_defconfig:28-29`)
- **Proving artifacts**:
  - `screen`: `M1`..`M4`, `M2`, `C1`, `C2` bands (`arch/arm64/kernel/head.S:169-318`, `init/main.c:993,1013`). If execution stops before Stage 3, screen bands are the sole evidence.
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` contains the four log lines above **only** if boot subsequently reaches `ramoops_init()` (`postcore_initcall`) at Stage 3.
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4 (`p3s-rescue/scripts/measure-twrp.sh:126-139`).
  - `USB`: none at this stage.
- **Next single-variable fix if missing**:
  - If `M1` is missing: confirm `boot` partition SHA-256 equals `91f4135a...` (`91f4135a2845607ed07b909fe23f0bdb3e95510bdb4c196c9c4c92d71d74561c`) via `p3s-rescue/scripts/measure-twrp.sh:141-160`, and check `boot.img` header v3 / `ARM64_TEXT_OFFSET=0x80000` / `Image` size `< 29360128` B / `avbtool verify_image` (`p3s-rescue/scripts/verify.sh:34-40,69,95-99,325-350`).
  - If `M1..M4/M2/C1` appear without `C2`: `setup_arch()` / `setup_machine_fdt()` failed — verify `CONFIG_BUILTIN_DTB*` (`arch/arm64/configs/p3s_rescue_defconfig:30-33`) and `memory@*` / `reserved-memory` ranges (`arch/arm64/boot/dts/exynos/exynos2100-p3s.dts:80-315`).

### Stage 2: Kernel Decompress & Built-in Initramfs Unpack

- **Mechanism in repo**:
  - The ARM64 kernel `Image` is **uncompressed** (`p3s-rescue/scripts/package-bootimg.sh:44,98-99`, `p3s-rescue/scripts/verify.sh:95`); there is no kernel self-decompressor stub.
  - Decompression at boot is **built-in initramfs decompression**: `p3s-rescue/scripts/build.sh:316,325-328` embeds `initramfs.cpio.gz` (`gzip -9 -n`) via `CONFIG_INITRAMFS_SOURCE="initramfs.cpio.gz"` and `CONFIG_INITRAMFS_FORCE=y` (`arch/arm64/configs/p3s_rescue_defconfig:22-23`, `CONFIG_RD_GZIP=y`).
  - Because `CONFIG_INITRAMFS_FORCE=y`, `unpack_initramfs()` (`init/initramfs.c:720-728`) unpacks `__initramfs_start..__initramfs_size` and returns at line `728`, skipping `boot.img`'s external `--ramdisk` (`initrd_start`). On failure it calls `panic_show_mem("%s", err)` (`init/initramfs.c:724-725`).
  - `wait_for_initramfs()` synchronizes rootfs population after `do_basic_setup()` (`init/main.c:1686-1691`).
- **Expected log lines**:
  - Absence of panic from `init/initramfs.c:725` and absence of `"Initramfs unpacking failed:"` (`init/initramfs.c:740`). Note that `"Unpacking initramfs..."` (`init/initramfs.c:733`) is **not** printed when `CONFIG_INITRAMFS_FORCE=y`.
  - Followed by `Run /init as init process` (`init/main.c:1484`).
- **Proving artifacts**:
  - `screen`: `C4` (chartreuse, `init/main.c:1687`) followed by `C8` (pink, `init/main.c:1491`). If `/init` failed to exec, `C8` turns dark red (`init/main.c:1494`).
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` reaches `Run /init as init process`; `/sys/fs/pstore/dmesg-ramoops-0` captures any `unpack_to_rootfs` panic (`panic=10`, `arch/arm64/configs/p3s_rescue_defconfig:34`).
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4.
  - `USB`: none at this stage.
- **Next single-variable fix if missing**:
  - If `dmesg-ramoops-0` shows `unpack_to_rootfs` panic or `C4` hangs before `C8`: verify `initramfs_inc_data` matches `initramfs.cpio.gz` (`p3s-rescue/scripts/verify.sh:80-85`) and `CONFIG_BLK_DEV_INITRD=y` / `CONFIG_INITRAMFS_FORCE=y` / `CONFIG_RD_GZIP=y` (`arch/arm64/configs/p3s_rescue_defconfig:22-23`, `verify.sh:62`).
  - If `C8` is dark red (`init/main.c:1494`): verify `/init` (`0755`) and `/bin/busybox` + `/bin/sh` entries in `cpio.list` (`p3s-rescue/scripts/build.sh:193-195,260-261,288-290`).

### Stage 3: `earlycon` / `ramoops` / `simpledrm` Console

- **Mechanism in repo**:
  - No UART `earlycon` is configured in `CONFIG_CMDLINE` (`arch/arm64/configs/p3s_rescue_defconfig:28`) or `arch/arm64/boot/dts/exynos/exynos2100-p3s.dts`. Pre-console visibility relies on `CONFIG_P3S_DIAG=y` (`M1..M4`, `C1..C3`).
  - `console_init()` completes (`C3` orange, `init/main.c:1132-1136`).
  - `postcore_initcall(ramoops_init)` (`fs/pstore/ram.c:995`) registers platform device from `CONFIG_CMDLINE` parameters (`ramoops.mem_address=0x8f000000 ramoops.mem_size=0x40000 ramoops.record_size=0x20000 ramoops.pmsg_size=0x20000`, `arch/arm64/configs/p3s_rescue_defconfig:28`). With `CONFIG_PSTORE_CONSOLE_TO_PMSG=y` (`p3s_rescue_defconfig:108`) and `console_size=0`, `ramoops_probe()` sets `PSTORE_FLAGS_CONSOLE` (`fs/pstore/ram.c:833-835`) and routes `PSTORE_TYPE_CONSOLE` into `cxt->mprz` (`pmsg-ramoops-0`, `fs/pstore/ram.c:318-326`). `pstore_register_console()` (`fs/pstore/platform.c:414-425`) sets `CON_PRINTBUFFER | CON_ENABLED | CON_ANYTIME`, flushing earlier ring-buffer messages into `pmsg-ramoops-0`.
  - `simpledrm_probe()` (`drivers/gpu/drm/sysfb/simpledrm.c:972-1004`) sets a 64-bit DMA mask (`simpledrm.c:983`), calls `simpledrm_unmask_exynos_decon()` (`simpledrm.c:931-970`) against `0x19f00000` (`exynos2100-p3s.dts:30`), and registers `fb0` (`drivers/gpu/drm/drm_fb_helper.c:1750`) + `fbcon` (`console=tty0 fbcon=font:TER16x32`, `p3s_rescue_defconfig:28,37,54-59`).
- **Expected log lines**:
  - `ramoops: using module parameters` (`fs/pstore/ram.c:947`)
  - `ramoops: using 0x40000@0x8f000000, ecc: 0` (`fs/pstore/ram.c:876`)
  - `pstore: Registered ramoops as persistent store backend` (`fs/pstore/platform.c:534`)
  - `printk: legacy console [ramoops-1] enabled` (`kernel/printk/printk.c:4212`, `kernel/printk/internal.h:18-21`)
  - `simple-framebuffer ...: DECON0 TE trigger unmasked ...` or `DECON0 TE trigger active ...` (`drivers/gpu/drm/sysfb/simpledrm.c:959-965`)
  - `[drm] fb0: simpledrmdrmfb frame buffer device` (`drivers/gpu/drm/drm_fb_helper.c:1750`)
  - `Console: switching to colour frame buffer device ...` (`drivers/tty/vt/vt.c:4069-4076`)
  - `printk: legacy console [tty0] enabled` (`kernel/printk/printk.c:4212`)
- **Proving artifacts**:
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` (collected in TWRP via `p3s-rescue/scripts/measure-twrp.sh:107-124`) proves `ramoops` + `PSTORE_CONSOLE_TO_PMSG` captured kernel logs from `Booting Linux...` onward; `/sys/fs/pstore/dmesg-ramoops-0` proves oops/panic dump capture.
  - `screen`: `C3` (orange) + `C4` (chartreuse) + `TER16x32` kernel console text on `tty0` proves `simpledrm` + `DECON0` + `fbcon`.
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4.
  - `USB`: none yet (`ttyGS0` registers at Stage 6).
- **Next single-variable fix if missing**:
  - If `pmsg-ramoops-0` lacks mainline logs after TWRP reboot while `C3` appeared on screen: check `CONFIG_PSTORE_CONSOLE_TO_PMSG=y` (`p3s_rescue_defconfig:108`), `ramoops.*` cmdline (`p3s_rescue_defconfig:28`), and `ramoops@8f000000` `no-map` (`exynos2100-p3s.dts:211-217`).
  - If `pmsg-ramoops-0` shows `simpledrm` / `C4` but screen has no text: check `simple-framebuffer` `samsung,decon-trig = <0x00 0x19f00000 0x0030>` (`exynos2100-p3s.dts:27-35`), `clk_ignore_unused pd_ignore_unused` (`p3s_rescue_defconfig:28`), and `# CONFIG_FB_SIMPLE is not set` (`p3s_rescue_defconfig:58`).

### Stage 4: `/init` (PID 1 Userspace Entry)

- **Mechanism in repo**:
  - `run_init_process("/init")` (`init/main.c:1478-1496`) paints `C8` pink (`init/main.c:1491`) and executes `p3s-rescue/initramfs/init`.
  - `/init` sources `/etc/rescue.conf` (`init:10`), mounts `proc`, `sysfs`, `devtmpfs`, `devpts`, `tmpfs` (`/run`, `/tmp`), `configfs` (`/sys/kernel/config`), `pstore` (`/sys/fs/pstore`) (`init:24-32`), sets hostname `p3s-rescue` (`init:34`).
  - Because `/sys/module/pstore/parameters/backend` is `ramoops` (`CONFIG_PSTORE_CONSOLE_TO_PMSG=y`), `/init` skips spawning `cat /proc/kmsg > /dev/pmsg0` (`init:36-45`); `log()` writes directly to `/dev/kmsg` (mirrored to `tty0`, `ttyGS0`, and `pmsg-ramoops-0` via `printk.devkmsg=on`), `/dev/console`, and stdout (`init:14-22`).
  - After gadget setup, `/init` runs `p3s-blockmap` (`init:150-154`), `rescue-menu` (`init:156`, 5s timeout), spawns `/dev/console` and `/dev/ttyGS0` shells (`init:170-182`), and enters the PID 1 supervision loop (`init:184-235`).
- **Expected log lines**:
  - `Run /init as init process` (`init/main.c:1484`)
  - `p3s-rescue: init start: <uname -r> cpus=<N>` (`p3s-rescue/initramfs/init:47`)
  - Banner on `/dev/console`: `p3s-rescue (Galaxy S21 Ultra SM-G998B)` (`p3s-rescue/initramfs/init:49-56`)
  - `p3s-blockmap: mapped <N> partition(s) into /dev/block/by-name` (`p3s-rescue/initramfs/usr/sbin/p3s-blockmap:30`)
  - `p3s rescue boot menu (timeout 5s)` (`p3s-rescue/initramfs/usr/bin/rescue-menu:69`)
  - `p3s-rescue: init done, entering PID 1 supervision loop` (`p3s-rescue/initramfs/init:184`)
- **Proving artifacts**:
  - `screen`: `C8` (pink) + `p3s-rescue: init start` + ASCII banner + `p3s rescue boot menu`.
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` contains all `p3s-rescue: ...` lines written to `/dev/kmsg`.
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4.
  - `USB`: not yet active until `p3s_gadget_setup` (Stages 5–6).
- **Next single-variable fix if missing**:
  - If `Run /init as init process` is in `pmsg-ramoops-0` without `p3s-rescue: init start`: verify `CONFIG_DEVTMPFS_MOUNT=y`, `CONFIG_TMPFS=y`, `CONFIG_USB_CONFIGFS=y` (`p3s_rescue_defconfig:42-44,69`), and `/init` + `/bin/sh` permissions/symlinks (`p3s-rescue/scripts/build.sh:193-195,260-261`).

### Stage 5: UDC `10e00000.usb`

- **Mechanism in repo**:
  - Hardware dependency chain: `acpm_ipc` (`arch/arm64/boot/dts/exynos/exynos2100.dtsi:178-196`) -> `main_pmic`/`sub_pmic` (`s2mps2x-acpm-regulator`: `usb_ldo10`, `usb_ldo12`, `usb_ldo6s`, `arch/arm64/boot/dts/exynos/exynos2100-p3s.dts:397-415`) -> `pd_hsi0` (`exynos2100.dtsi:697-701`) + `clk_hsi0_26m`/`clk_hsi0_bus` (`exynos2100.dtsi:163-175`) -> `usbdrd_phy` (`10c00000`, PMU isol `0x72c`/`0x730`, `drivers/phy/samsung/phy-exynos5-usbdrd.c:2942-2957`, `exynos2100-p3s.dts:371-377`) -> `usb_dwc3` (`10e00000`, `dr_mode = "otg"`, `usb-role-switch`, `role-switch-default-mode = "peripheral"`, `exynos2100.dtsi:718-730`, `exynos2100-p3s.dts:379-384`) + `max77705-typec` (`0x66` on `hsi2c_2`, `drivers/usb/typec/max77705_typec.c:251-301,420-494`).
  - `dwc3_core_probe()` (`drivers/usb/dwc3/core.c:2412`) -> `dwc3_core_init_mode()` (`core.c:1652-1656`) -> `dwc3_drd_init()` -> `dwc3_setup_role_switch()` (`drivers/usb/dwc3/drd.c:504-540`) defaults to `DWC3_GCTL_PRTCAP_DEVICE` -> `dwc3_gadget_init()` (`drd.c:411`) -> `usb_add_gadget()` (`drivers/usb/gadget/udc/core.c:1411-1472`), creating `/sys/class/udc/10e00000.usb` and painting `C5` teal (`core.c:1471`).
  - `p3s_gadget_setup()` (`p3s-rescue/initramfs/usr/lib/p3s-gadget.sh:93-130,173-186`) checks that `<udc>/function` is non-empty and not `configfs-gadget.*` before taking `kernel-bound` (`#31` guard + retry safety), polls `/sys/class/udc` up to `P3S_UDC_TRIES=10` x `P3S_UDC_DELAY=0.5`s on initial `/init` pass (`p3s-gadget.sh:16-17`), and then continues polling every `1`s in the PID 1 loop (`p3s-rescue/initramfs/init:126-140,242-252,269`) with `P3S_UDC_TRIES=1`, `P3S_BIND_TRIES=1`, `P3S_QUIET_RETRY=1`.
- **Expected log lines**:
  - Kernel: `max77705-typec ...: probe: cc=sink ...` and `MAX77705 USB-C hw ... fw ...` (`drivers/usb/typec/max77705_typec.c:333-339,491-493`).
  - Userspace: `p3s-rescue: gadget branch=configfs udc=10e00000.usb function=empty state=<...>` (`p3s-rescue/initramfs/usr/lib/p3s-gadget.sh:127`).
  - Initial miss / retry: `p3s-rescue: gadget stage=2:udc-absent no UDC in /sys/class/udc` (`p3s-gadget.sh:184`, deduplicated across retries by `p3s_glog_fail` at `40-47`) and `p3s-rescue: USB stage 2: no UDC present - will keep retrying in PID 1 loop` (`p3s-rescue/initramfs/init:207`).
- **Proving artifacts**:
  - `screen`: `C5` (teal, rows `2304..2431`) + `gadget branch=configfs udc=10e00000.usb` on `tty0`.
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` contains `max77705-typec` probe and `gadget branch=configfs udc=10e00000.usb` (or any deferred/failed `dwc3`/`phy`/`acpm`/`s2mps2x` probe error).
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4.
  - `USB`: host still sees nothing until Stage 6 binds the gadget.
- **Next single-variable fix if missing**:
  - If `C5` is missing and `stage=2:udc-absent` persists even with the 1s PID 1 retry loop: inspect `pmsg-ramoops-0` for the first failing/deferred dependency (`exynos-acpm`, `s2mps2x-acpm-regulator`, `pd_hsi0`, `usbdrd_phy`, or `dwc3`) and fix that single DT node or driver dependency.
  - If `gadget branch=kernel-bound` is taken unexpectedly: verify `# CONFIG_USB_CDC_COMPOSITE is not set` (`arch/arm64/configs/p3s_rescue_defconfig:68`, `p3s-rescue/scripts/verify.sh:73-77`).

### Stage 6: ConfigFS Gadget Bind

- **Mechanism in repo**:
  - `p3s_gadget_setup()` (`p3s-rescue/initramfs/usr/lib/p3s-gadget.sh:132-227`) idempotently configures `/sys/kernel/config/usb_gadget/p3s` (`idVendor=0x18d1`, `idProduct=0x4ee2`, `manufacturer="omnipha"`, `product="p3s rescue"`, `serialnumber="p3s-rescue"`), links `acm.usb2` (`console=1`), `ncm.usb0` (`dev_addr=02:50:33:50:00:01`, `host_addr=02:50:33:50:00:02`), and `rndis.usb1` (`02:50:33:50:00:03`/`04`) via `p3s_link_net_func` (`70-91`), then writes `10e00000.usb` to `UDC` (`p3s_bind_udc`, `49-61`, `P3S_BIND_TRIES=5` x `1`s on initial pass, `P3S_BIND_TRIES=1` in PID 1 loop).
  - `gadget_dev_desc_UDC_store()` (`drivers/usb/gadget/configfs.c:271-312`) -> `gadget_bind_driver()` (`drivers/usb/gadget/udc/core.c:1643-1709`) binds the composite driver, connects pullup, and paints `C6` violet (`core.c:1683`) or `C6 fail` dark red (`core.c:1698`). On full-bind failure, `p3s-gadget.sh:196-217` unlinks `ncm.usb0` + `rndis.usb1` and retries ACM-only bind; if ACM-only also fails (`stage=3:bind-failed-all`), `supervise_gadget_step` (`init:126-140`) keeps retrying every `1`s and also detects an unexpected ConfigFS `UDC` unbind (`gadget UDC unbound; retrying bind`, `init:129-132`).
- **Expected log lines**:
  - Userspace:
    - `p3s-rescue: gadget stage=0:acm-linked ttyGS0 console registered` (first-pass log at `p3s-gadget.sh:168`; suppressed when `P3S_QUIET_RETRY=1`)
    - `p3s-rescue: gadget stage=0:ncm-linked` (`p3s-gadget.sh:84`)
    - `p3s-rescue: gadget stage=0:rndis-linked` (`p3s-gadget.sh:84`)
    - `p3s-rescue: gadget branch=configfs stage=0:bound udc=10e00000.usb state=<...> linked=[acm.usb2 ncm.usb0 rndis.usb1]` (`p3s-gadget.sh:194`)
    - (Fallback/failure: `stage=1:bind-failed-full ...; retrying ACM only` -> `stage=0:bound-acm-fallback`, or `stage=3:bind-failed-all` + `USB stage 3: UDC present but initial bind attempts failed - will keep retrying in PID 1 loop`, `p3s-gadget.sh:197-215`, `init:210`)
  - Kernel:
    - `configfs-gadget.p3s gadget.0: HOST MAC 02:50:33:50:00:02` / `MAC 02:50:33:50:00:01` (`drivers/usb/gadget/function/u_ether.c:813-814,889-890`)
    - `configfs-gadget.p3s gadget.0: configfs-gadget.p3s ready` (`drivers/usb/gadget/composite.c:2572`)
    - `printk: legacy console [ttyGS0] enabled` (`kernel/printk/printk.c:4212`, `drivers/usb/gadget/function/u_serial.c:1106,1155`)
- **Proving artifacts**:
  - `USB` (host): `lsusb -d 18d1:4ee2` (`p3s-rescue/scripts/measure.sh:65-95`) shows `18d1:4ee2`, `manufacturer=omnipha`, `product=p3s rescue`, `serial=p3s-rescue`.
  - `screen`: `C6` violet (or dark red on bind failure) + `gadget branch=configfs stage=0:bound` on `tty0`.
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` contains the `gadget stage=...` lines and any `failed to start configfs-gadget.p3s: <err>` (`drivers/usb/gadget/udc/core.c:1700`).
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4.
- **Next single-variable fix if missing**:
  - If `C6` is dark red (`bind-failed-all` persisting across retries): inspect `failed to start ...: <err>` in `pmsg-ramoops-0` (if endpoint exhaustion on full composite, drop `rndis.usb1` in `p3s-gadget.sh:171` and re-test `acm.usb2 + ncm.usb0`; if UDC/PHY start fails, fix the single failing DT/driver error logged before `failed to start`).
  - If `C6` is violet (`stage=0:bound`) yet host `lsusb -d 18d1:4ee2` is empty: check `state=` and `max77705-typec` role lines in `pmsg-ramoops-0`, `snps,dis_u2_susphy_quirk` (`arch/arm64/boot/dts/exynos/exynos2100.dtsi:727`), `max77705-typec` role switch (`drivers/usb/typec/max77705_typec.c:261-295`), and `usbdrd_phy` regulators (`arch/arm64/boot/dts/exynos/exynos2100-p3s.dts:371-377`), changing one variable at a time.

### Stage 7: NCM / ACM Interfaces Up

- **Mechanism in repo**:
  - `p3s-gadget.sh:219-225` reads `ncm.usb0/ifname` (`ncm0`) and `rndis.usb1/ifname` (`rndis0`).
  - `p3s-rescue/initramfs/init:75-96` assigns `172.16.42.2/24` to `ncm0` and `192.168.62.1/24` to `rndis0` (`p3s-rescue/initramfs/etc/rescue.conf:7-9`) and brings interfaces up (re-checked every `1`s in `supervise_gadget_step` at `init:142-143` once `GADGET_STATUS=0`).
  - When USB host sets configuration, `gether_connect()` (`drivers/usb/gadget/function/u_ether.c:1199-1200`) calls `netif_carrier_on()` and paints `C7` spring green (`0xff00ff7f`).
  - `spawn_acm_shell()` (`init:69-73,148-155,238`) runs `setsid cttyhack sh` on `/dev/ttyGS0`.
  - On host, `cdc_acm` binds `/dev/ttyACM0`, and `cdc_ncm` + udev rule `/etc/udev/rules.d/90-omnipha-usb-net.rules` (`p3s-gadget.sh:6`, `rescue.conf:5`) assign `172.16.42.1/24`.
- **Expected log lines**:
  - Target:
    - `p3s-rescue: gadget stage=bound:netdevs ncm=ncm0 rndis=rndis0` (`p3s-gadget.sh:225`)
    - `p3s-rescue: addresses: ncm=ncm0=172.16.42.2 rndis=rndis0=192.168.62.1` (`p3s-rescue/initramfs/init:93`)
  - Host (`p3s-rescue/scripts/measure.sh:97-141`):
    - `tty_driver: ttyACM0 -> cdc_acm`
    - `net_if: <iface> driver=cdc_ncm` with `inet 172.16.42.1/24`
    - `ping_rc: 0` (`ping -c 3 -W 2 172.16.42.2`, `0% packet loss`)
- **Proving artifacts**:
  - `USB` (host): `measure.sh` reports `/dev/ttyACM0`, `cdc_ncm` interface on `172.16.42.1/24`, and `ping 172.16.42.2` succeeding; `/dev/ttyACM0` provides interactive root shell + kernel console.
  - `screen`: `C7` (spring green, rows `2560..2687`) + `addresses: ncm=ncm0=172.16.42.2` on `tty0`.
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` contains `stage=bound:netdevs` and `addresses: ncm=ncm0=172.16.42.2`.
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4.
- **Next single-variable fix if missing**:
  - If `18d1:4ee2` enumerates and `C6` is violet, but `C7` is missing or host lacks `cdc_ncm`: check `pmsg-ramoops-0` for `ncm-skipped` or `bound-acm-fallback` (`p3s-gadget.sh:89,204`), and verify `CONFIG_USB_CONFIGFS_NCM=y` (`p3s_rescue_defconfig:71`) + `eth_note_gadget()` (`drivers/usb/gadget/function/u_ether.c:113,803,909`).
  - If `cdc_ncm` appears on host without `172.16.42.1/24`: check host udev rule `/etc/udev/rules.d/90-omnipha-usb-net.rules` (`rescue.conf:5`), and verify target `ncm0` address via `/dev/ttyACM0`.

### Stage 8: `dropbear` (SSH Up)

- **Mechanism in repo**:
  - When `P3S_NCM_IF` or `P3S_RNDIS_IF` is non-empty, `p3s-rescue/initramfs/init:98-114` checks `/home/rescue/.ssh/authorized_keys` and `/root/.ssh/authorized_keys`, enforces `0700`/`0600` modes, and calls `start_dropbear()` (`init:36-51`):
    `dropbear -R -F -E -b /etc/issue -P /run/dropbear.pid -p 172.16.42.2:22 -p 192.168.62.1:22 >> /run/dropbear.log 2>&1 &`
  - Compiled with `p3s-rescue/dropbear/localoptions.h:9-14` (`DROPBEAR_SVR_PUBKEY_AUTH 1`, `DROPBEAR_SVR_PASSWORD_AUTH 0`, `DROPBEAR_SVR_PAM_AUTH 0`, `DROPBEAR_SVR_MULTIUSER 1`).
  - Supervised by PID 1 loop (`init:144-147`).
- **Expected log lines**:
  - Target:
    - `p3s-rescue: dropbear start` (`p3s-rescue/initramfs/init:37`)
    - `p3s-rescue: dropbear hostkey: ssh-ed25519 ...` (`p3s-rescue/initramfs/init:44`)
    - `p3s-rescue: dropbear up on 172.16.42.2:22 and 192.168.62.1:22 (pubkey only)` (`p3s-rescue/initramfs/init:110`)
    - (If keys absent: `p3s-rescue: no authorized_keys for rescue or root: dropbear NOT started`, `init:112`)
  - Host (`p3s-rescue/scripts/measure.sh:143-262`):
    - `ssh_rc: 0`, `uid=0(root) ...` (or `uid=1000(rescue) ...` + `sudo -n id`), followed by `uname -a`, `/proc/cmdline`, `/proc/partitions`, `sha256sum /dev/block/by-name/boot`, and `dmesg`.
- **Proving artifacts**:
  - `USB` (host): `measure.sh` returns `ssh_rc: 0` and collects target state over NCM `172.16.42.2:22`.
  - `screen`: `p3s-rescue: dropbear up on 172.16.42.2:22 and 192.168.62.1:22 (pubkey only)` on `tty0`.
  - `/sys/fs/pstore`: `/sys/fs/pstore/pmsg-ramoops-0` contains `dropbear start`, `dropbear hostkey:`, and `dropbear up on ...`.
  - `/proc/last_kmsg`: `<empty>` on TWRP 5.4.
- **Next single-variable fix if missing**:
  - If `pmsg-ramoops-0` shows `no authorized_keys for rescue or root: dropbear NOT started`: rebuild with `P3S_AUTHORIZED_KEYS=/home/gregor/.ssh/authorized_keys` (`p3s-rescue/scripts/build.sh:226-233,294-299`).
  - If `dropbear up` was logged and `ping 172.16.42.2` works yet `ssh` fails: connect over `/dev/ttyACM0` and inspect `/run/dropbear.log`, `/dev/pts` mount (`init:167`), and `.ssh/authorized_keys` ownership/permissions (`build.sh:250-254,294-299`).

---

## Host Dry-Run of `p3s-flash-boot` (64 MiB Backing File)

`p3s-rescue/initramfs/usr/sbin/p3s-flash-boot` supports `P3S_DEV_DIR`, `P3S_SYSFS_DIR`, and `P3S_RUN_DIR` (`p3s-flash-boot:55-57`), allowing a full 64 MiB (`67108864` B) host dry-run against a fake `/dev/block/by-name/boot` symlink and sysfs `uevent` without touching any real block device.

Observed host dry-run against `v12-boot-writer/boot.img` (`67108864` B, SHA-256 `ed5879c17e3342624af4f5502fbba920275303f8a7fdb8a4dc30602879460f45`):

1. **Positive path (`PARTNAME=boot`, 64 MiB)**:
   - Setup: zeroed 64 MiB file `${DRY_DIR}/dev/sda1`, `size=131072` (`131072 * 512 = 67108864` B), `uevent` (`DEVNAME=sda1`, `PARTNAME=boot`), symlink `${DRY_DIR}/dev/block/by-name/boot -> ${DRY_DIR}/dev/sda1`.
   - Result: backed up original 64 MiB target (`3b6a07d0...`), wrote `boot.img` (`67108864` B), readback SHA-256 matched `ed5879c17e3342624af4f5502fbba920275303f8a7fdb8a4dc30602879460f45`, exited `0`.
2. **Negative path (`PARTNAME=recovery`)**:
   - Changed `uevent` to `PARTNAME=recovery` and re-ran `p3s-flash-boot`.
   - Result: rejected immediately with `FAIL: refusing target PARTNAME='recovery' (must be strictly 'boot')`, exited `1`.

---

## Recovery Path Back to TWRP & Rollback to `v5-boot-usb`

If a `v14-gadget-retry` boot shows no USB (`18d1:4ee2` absent on host):

### 1. Hardware Key Combo Back to TWRP (Primary Path Without USB)

- **Key hardware / DT mapping**: `arch/arm64/boot/dts/exynos/exynos2100-p3s.dts:38-57` defines `Volume Down` (`gpa0 4`, `KEY_VOLUMEDOWN`) and `Volume Up` (`gpa0 3`, `KEY_VOLUMEUP`); the `SM-G998B` (`p3s`) side key is `Power` (no separate Bixby button).
- **Verified `mb011` key sequence** (documented in `phone-second-life/devices/mb011/tastenkombis-usb-modes.md:7-15`, matching `phone-second-life-data/mb011/images/v2-usb-fbcon/RESULT.txt:7-8` and `recovery/RESEARCH-REPORT.md:26,64`):
  1. Keep the USB-C cable plugged in.
  2. Hold **`Vol Down + Power`** for ~7 s until the display turns black (forced hardware reset).
  3. Release both keys and **immediately hold `Vol Up + Power`** until TWRP (`18d1:6860`, `adb` state `recovery`) appears.
- **Why single combos fail when mainline is running**:
  - Holding `Vol Up + Power` alone while mainline Linux is running has no effect (`tastenkombis-usb-modes.md:10`).
  - Holding `Vol Down + Power` continuously reboots back into `boot` rather than TWRP (`tastenkombis-usb-modes.md:11`).
  - Automatic fallback to TWRP only occurred when the kernel failed to start at all (`v2-usb-fbcon`, `v2-usb-fbcon/RESULT.txt:1-3`); once a kernel starts (`v5`, `v12`), `boot` is retried unless the recovery key combo or PMU recovery token is set.

### 2. PMU `syscon-reboot-mode` Path (`0x80c = 0x12345604`)

- **Mechanism in repo**:
  - `arch/arm64/boot/dts/exynos/exynos2100.dtsi:662-695` configures `pmu_system_controller@15860000` with:
    - `syscon-reboot` (`offset = <0x3c00>`, `mask = <0x2>`, `value = <0x2>`)
    - `syscon-reboot-mode` (`offset = <0x80c>`, `mode-normal = <0x12345600>`, `mode-download = <0x12345601>`, `mode-recovery = <0x12345604>`, `mode-bootloader = <0x1234560d>`)
  - These offsets and tokens match `parts-twrp-20261205/dtbo.img` (entries `0` and `7`: `sec-reboot { panic-inform = <0x80c>; magic-inform = <0x808>; }`), `x_twrp370/recovery.img` `recovery_dtbo`, and `android_kernel_samsung_universal2100/drivers/samsung/sec_reboot.c:90-104,364-365` (`SEC_RESET_REASON_RECOVERY = 0x12345604`).
  - `p3s-rescue/initramfs/usr/sbin/p3s-reboot-recovery:1-10` invokes `p3s-rescue/src/p3s-reboot-mode.c:14-24`, which calls `sync()` and `syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_RESTART2, "recovery")`. `reboot_mode_notify()` (`drivers/power/reset/reboot-mode.c:104-116`) + `syscon_reboot_mode_write()` (`drivers/power/reset/syscon-reboot-mode.c:23-37`) writes `0x12345604` to PMU offset `0x80c`, then `syscon_restart_handle()` (`drivers/power/reset/syscon-reboot.c:38-64`) asserts `0x3c00` bit `1`.
- **Scope / limit when USB is down**:
  - Without USB (`18d1:4ee2` / `ttyACM0` / SSH), `p3s-reboot-recovery` cannot be invoked remotely (only via `/dev/console` if an interactive local shell + input device is available, untested on `v12`).
  - A kernel panic reboot (`panic=10`, `arch/arm64/configs/p3s_rescue_defconfig:28`) calls `emergency_restart()` with `cmd == NULL`, which triggers `syscon-reboot` (`0x3c00`) **without** writing `mode-recovery` (`0x12345604`) to `0x80c`. Use the hardware key combo above when USB is absent.
- **TWRP `ramoops` compatibility**:
  - `TWRP 3.7.0` (`x_twrp370/recovery.img` `dtb` and `android_kernel_samsung_universal2100/arch/arm64/boot/dts/exynos/exynos2100.dts:8952-8957`) uses `ramoops@8f000000` (`reg = <0x00 0x8f000000 0x40000>`, `record-size = <0x20000>`, `pmsg-size = <0x20000>`), matching `arch/arm64/boot/dts/exynos/exynos2100-p3s.dts:211-217` and `CONFIG_CMDLINE` (`arch/arm64/configs/p3s_rescue_defconfig:28`). After returning to TWRP via the hardware key combo, inspect `/sys/fs/pstore` with [`p3s-rescue/scripts/measure-twrp.sh`](../scripts/measure-twrp.sh).

### 3. Restoring `v5-boot-usb` (`c9b86def...`) via TWRP/`adb` Is Sufficient

- **`v14-gadget-retry` modifies only `boot` (`sda13`)**:
  - `pit/pit.txt:346-389,496-508` defines `BOOT` (`sda13`, `16384` x `4096` B = `67108864` B) separately from `DTBO`, `VENDOR_BOOT`, `RECOVERY` (`sda15`), and `VBMETA` (`sda23`).
  - `v14-gadget-retry` embeds its own DTB (`CONFIG_BUILTIN_DTB_FORCE=y`) and initramfs (`CONFIG_INITRAMFS_FORCE=y`, `p3s_rescue_defconfig:22-23,30-33`) inside `boot.img`; flashing `v14` touches `boot` only (`v14-gadget-retry/FLASH-REQUEST.txt:4`).
  - During boot, `p3s-rescue/initramfs/init:163-171` mounts only virtual filesystems (`proc`, `sysfs`, `devtmpfs`, `devpts`, `tmpfs`, `configfs`, `pstore`) and never mounts or writes UFS partitions (`p3s-blockmap` at `init:218-221,263-267` maps block symlinks read-only); `p3s-rescue/initramfs/usr/sbin/p3s-flash-boot:58-86` is only invoked manually and hard-enforces `PARTNAME == "boot"`.
  - On `mb011`, `recovery` (`70ba6ba84224e2fba903f3e97db40384bb1a0ed7c9c1c37c28ba65c251701cc5`, TWRP 3.7.0) and `vbmeta` (`61c0116ccf43b61dcab3815ede70ebece6517a5886727976fc7fb9a46a91c0bb`, verification disabled) remain untouched (`phone-second-life/devices/mb011/README.md:14`, `v5-boot-usb/RESULT.txt:1`).
- **Rollback image verified on host**:
  - `phone-second-life-data/mb011/images/v5-boot-usb/boot.img` is `67108864` B, SHA-256 `c9b86def8dbdb7ade2c716774d9b8423bb16080175ee9b747637bfca5330da36` (`v5-boot-usb/SHA256SUMS`: `boot.img: OK`), self-contained (header v3 with embedded DTB + initramfs), and previously measured working on `mb011` (`18d1:4ee2`, `ttyACM0`, NCM `172.16.42.2`, SSH OK, `v5-boot-usb/RESULT.txt:7`).
  - Writing `v5-boot-usb/boot.img` back to the `boot` partition (`/dev/block/by-name/boot` -> `/dev/block/sda13`, equivalent to `/dev/block/platform/13100000.ufs/by-name/boot` per `measure-twrp.sh:143-160`) and verifying its `sha256sum` equals `c9b86def8dbdb7ade2c716774d9b8423bb16080175ee9b747637bfca5330da36` restores the prior working `boot` state without reflashing `recovery`, `vbmeta`, `dtbo`, or `vendor_boot`.

### 4. Boot-Only Flash, Current-`boot` Backup & Rollback Commands (TWRP `adb`, `R3CR30N3HGA`)

On `mb011` in TWRP (`recovery`), both `/dev/block/by-name/boot` and `/dev/block/platform/13100000.ufs/by-name/boot` resolve to `/dev/block/sda13`; no other partition is touched:

1. **Back up current `boot` partition to host before flashing `v14`**:
   ```bash
   adb -s R3CR30N3HGA shell 'dd if=/dev/block/by-name/boot of=/tmp/boot-backup.img bs=1048576 && sync'
   adb -s R3CR30N3HGA pull /tmp/boot-backup.img /tmp/mb011-boot-backup.img
   sha256sum /tmp/mb011-boot-backup.img
   ```
2. **Flash `v14-gadget-retry/boot.img` to `/dev/block/by-name/boot` ONLY & verify readback**:
   ```bash
   (cd /home/gregor/phone-second-life-data/mb011/images/v14-gadget-retry && sha256sum -c SHA256SUMS)
   adb -s R3CR30N3HGA push /home/gregor/phone-second-life-data/mb011/images/v14-gadget-retry/boot.img /tmp/v14-boot.img
   adb -s R3CR30N3HGA shell 'dd if=/tmp/v14-boot.img of=/dev/block/by-name/boot bs=1048576 && sync && sha256sum /dev/block/by-name/boot'
   ```
   Confirm readback equals `91f4135a2845607ed07b909fe23f0bdb3e95510bdb4c196c9c4c92d71d74561c` before rebooting (`adb -s R3CR30N3HGA reboot`).
3. **Rollback restore command (back to prior backup or `v5-boot-usb`, `/dev/block/by-name/boot` ONLY)**:
   ```bash
   adb -s R3CR30N3HGA push /tmp/mb011-boot-backup.img /tmp/rollback-boot.img
   adb -s R3CR30N3HGA shell 'dd if=/tmp/rollback-boot.img of=/dev/block/by-name/boot bs=1048576 && sync && sha256sum /dev/block/by-name/boot'
   ```
   (To restore `v5-boot-usb` instead of `/tmp/mb011-boot-backup.img`, push `/home/gregor/phone-second-life-data/mb011/images/v5-boot-usb/boot.img` and verify readback equals `c9b86def8dbdb7ade2c716774d9b8423bb16080175ee9b747637bfca5330da36`; inside a running `p3s-rescue` shell, `p3s-rescue/initramfs/usr/sbin/p3s-flash-boot:58-86,115-138` similarly writes strictly to `/dev/block/by-name/boot` after backing up to `/run/boot-backup.img`.)

---

## `v14-gadget-retry` Post-Boot Measurement Plan & Triage Matrix

Reference binary: `v14-gadget-retry` (`afb5cc87e` / `main` `73a9cea4c`, `67108864` B, SHA-256 `91f4135a2845607ed07b909fe23f0bdb3e95510bdb4c196c9c4c92d71d74561c`, expected `uname` / `Linux version` build timestamp `#1 SMP PREEMPT 1796538463`).

### Ordered Post-Boot Checks (Run in Order)

1. **`lsusb` `18d1:4ee2` (Host USB Enumeration)** (`p3s-rescue/scripts/measure.sh:65-95`):
   - Check `lsusb -d 18d1:4ee2` and `/sys/bus/usb/devices/*` (`manufacturer=omnipha`, `product=p3s rescue`, `serial=p3s-rescue`).
2. **`ttyACM` (Host Serial Console)** (`p3s-rescue/scripts/measure.sh:97-114`):
   - Check `/dev/ttyACM*` bound to `cdc_acm` (maps to target `/dev/ttyGS0`; available even when NCM falls back to `stage=0:bound-acm-fallback`).
3. **`172.16.42.2` `ping` / `ssh` (Host NCM Network + Target Collection)** (`p3s-rescue/scripts/measure.sh:116-262`):
   - Run `p3s-rescue/scripts/measure.sh --out /tmp/v14-measure.txt` to check `cdc_ncm` (`172.16.42.1/24`), `ping -c 3 -W 2 172.16.42.2`, key-only `ssh root@172.16.42.2`, target `uname -a`, `/proc/uptime`, `/proc/cmdline`, `/proc/partitions`, `/sys/class/udc/*`, `/sys/kernel/debug/clk`, `/sys/fs/pstore/*`, `/proc/last_kmsg`, `sha256sum /dev/block/by-name/boot`, and `dmesg`.
4. **`dmesg` Gadget Stage** (Target `dmesg` via `measure.sh`, `/dev/ttyACM0`, or TWRP `pstore/pmsg-ramoops-0`):
   - Inspect `max77705-typec` probe (`cc=...`), `gadget branch=configfs udc=10e00000.usb ...`, initial stage (`stage=0:bound`, `stage=0:bound-acm-fallback`, `USB stage 2: no UDC present - will keep retrying in PID 1 loop`, or `USB stage 3: UDC present but initial bind attempts failed - will keep retrying in PID 1 loop`), any late rebind (`gadget UDC unbound; retrying bind`), `stage=bound:netdevs`, `addresses: ncm=...`, and `dropbear up`.
5. **`pstore` / `/proc/last_kmsg` Timestamps (TWRP Fallback when USB Absent)** (`p3s-rescue/scripts/measure-twrp.sh --serial R3CR30N3HGA --out /tmp/v14-twrp.txt`):
   - After returning to TWRP via `Vol Down + Power` (~7s until black) then `Vol Up + Power`, verify:
     - `/dev/block/platform/13100000.ufs/by-name/boot` `sha256sum` equals `91f4135a2845607ed07b909fe23f0bdb3e95510bdb4c196c9c4c92d71d74561c`,
     - `/sys/fs/pstore/pmsg-ramoops-0` / `dmesg-ramoops-0` and `/proc/last_kmsg` contain `#1 SMP PREEMPT 1796538463` and monotonic `[0.xxxxxx]` timestamps from the failed boot (not an older timestamp or prior TWRP uptime),
     - On-screen color bands `M1..C8` (`v14` diagnostic bars if visible).

### Triage Matrix (Facts Only -> Single Next Variable)

| Observed Outcome (Checks 1–5) | Facts Established (No Speculation) | Single Next Variable to Change |
|---|---|---|
| `sha256sum` of `boot` `!= 91f4135a...` | Target did **not** boot `v14-gadget-retry`; flash/readback mismatch (`v14` untested). | Reflash `v14-gadget-retry/boot.img` to `boot` (`sda13`) only and verify readback `sha256sum == 91f4135a...` before rebooting. |
| `boot` `== 91f4135a...` + `lsusb 18d1:4ee2` + `/dev/ttyACM*` + `ping`/`ssh 172.16.42.2` + `uname` `#1 SMP PREEMPT 1796538463` + `stage=0:bound` | `v14` kernel, `CMU_TOP` `CLK_IS_CRITICAL` gates, `usbdrd_phy`, `10e00000.usb` `dwc3`, and ConfigFS gadget stack succeeded (check `dmesg` `USB stage` lines to see whether bind succeeded initially or in `supervise_gadget_step`). | None (rescue USB + SSH operational; capture `/tmp/v14-measure.txt` for records). |
| `lsusb 18d1:4ee2` + `/dev/ttyACM*` present, `172.16.42.2` `ping` or `ssh` fails | Gadget bound (`stage=0:bound` or `stage=0:bound-acm-fallback`) and USB enumeration succeeded; failure is in NCM, host udev rule, or `dropbear`. | Over `/dev/ttyACM0` inspect `dmesg` and host `ip -4 addr`: if `stage=0:bound-acm-fallback`, drop `rndis.usb1` (`p3s-gadget.sh:171`); else if host `cdc_ncm` lacks `172.16.42.1/24`, fix host `/etc/udev/rules.d/90-omnipha-usb-net.rules`; else if `ping` works and `ssh` fails, fix the single error in `/run/dropbear.log` or `authorized_keys`. |
| No USB (`18d1:4ee2` absent); `boot` `== 91f4135a...`; `pstore` and `/proc/last_kmsg` empty, absent, or only older build timestamp (not `#1 SMP PREEMPT 1796538463`) | Either stopped before Stage 3 `ramoops_probe()` (if screen shows `M1..C2` only) or `ramoops@8f000000` was overwritten before TWRP readback (`v14` runtime state after `C2` unknown without `pstore`). | Check screen bands `M1..C8`: if stopped at `M1..C2`, fix the single DT/FDT or early `init` error before `ramoops_probe()`; if `C3+` painted on screen yet `pstore` is empty in TWRP, relocate `ramoops@8f000000` in `arch/arm64/boot/dts/exynos/exynos2100-p3s.dts:211-217` + `CONFIG_CMDLINE` (`p3s_rescue_defconfig:28`). |
| No USB (`18d1:4ee2` absent); `boot` `== 91f4135a...`; `pstore` shows `#1 SMP PREEMPT 1796538463` + `[0.xxxxxx]` logs ending before `p3s-rescue: init start` | Kernel failed/panicked in early driver init (`critical clk ... failed`, `exynos-acpm`, `s2mps2x`, `usbdrd_phy`, `dwc3`) or failed executing `/init`. | Fix the single failing driver, clock entry, or `/init` defect identified by the last error/oops line before panic/stall in `pmsg-ramoops-0` / `dmesg-ramoops-0`. |
| No USB (`18d1:4ee2` absent); `boot` `== 91f4135a...`; `pstore` (`#1 SMP PREEMPT 1796538463`, `[0.xxxxxx]`) reaches PID 1 loop with `gadget stage=2:udc-absent` (`no UDC in /sys/class/udc`) | `dwc3` did not register `/sys/class/udc/10e00000.usb` even with `supervise_gadget_step` polling every `1`s indefinitely (rules out early initramfs timeout). | Inspect `pmsg-ramoops-0` for the first deferred/failed probe in the chain (`exynos-acpm` -> `s2mps2x-acpm-regulator` `usb_ldo*` -> `pd_hsi0` -> `usbdrd_phy` -> `10e00000.usb` `dwc3`) and fix that single DT/driver dependency. |
| No USB (`18d1:4ee2` absent); `boot` `== 91f4135a...`; `pstore` (`#1 SMP PREEMPT 1796538463`, `[0.xxxxxx]`) shows `10e00000.usb` (`C5`) and `stage=3:bind-failed-all` (`supervise_gadget_step` retrying) | UDC exists, yet both full composite bind and ACM-only bind fail continuously. | Read `failed to start configfs-gadget.p3s: <err>` (`drivers/usb/gadget/udc/core.c:1700`) in `pmsg-ramoops-0` and fix that single UDC/gadget start error (`dwc3` gadget start / EP / PHY error). |
| No USB (`18d1:4ee2` absent); `boot` `== 91f4135a...`; `pstore` (`#1 SMP PREEMPT 1796538463`, `[0.xxxxxx]`) shows `stage=0:bound` (or `stage=0:bound-acm-fallback`, `C6` violet) without `gadget UDC unbound`, yet host `lsusb -d 18d1:4ee2` stays empty | ConfigFS gadget bind and PID 1 retry loop succeeded; failure is between bound DWC3/PHY pullup/link (`usbdrd_phy`, `usb_dwc3`, `max77705-typec` role switch) and host enumeration (confirm same port/cable sees TWRP `18d1:6860`). | Check `state=` and `max77705-typec` lines in `pmsg-ramoops-0`, then change **one** unverified link variable: e.g. `usb_dwc3` `snps,dis_u2_susphy_quirk` / `maximum-speed` (`exynos2100.dtsi:718-730`), `usbdrd_phy` PMU isolation/regulators (`exynos2100-p3s.dts:371-377`), or `max77705-typec` device role switch (`drivers/usb/typec/max77705_typec.c:261-295`). |
