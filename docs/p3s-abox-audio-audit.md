# Exynos 2100 (p3s) ABOX & Audio DT Audit (#60)

Stand: 2026-12-07 (`main` auf `v67`/`v68`-Audio-Basis; `v66-ldo2-only` **FAIL BOOTLOOP** bestätigt, kein `cs35l41`/`gpb1`/`ldo2`).
Quellenabgleich gegen `android_kernel_samsung_universal2100` (`arch/arm64/boot/dts/exynos/exynos2100.dts`, `arch/arm64/boot/dts/samsung/p3s/p3s_eur_openx_w01_r22.dts`, `sound/soc/samsung/abox/`).

## 0. Live-Messung auf `v67` (`d84ff445`, `bafa3102`, SSH read-only 2026-12-07 19:25 CET)

- **`/proc/asound`:** Verzeichnis vorhanden (`cards`, `devices`, `modules`, `pcm`, `timers`, `version`), `/proc/asound/cards` und `/proc/asound/modules` leer (`--- no soundcards ---`).
- **Running Kernel Config (`/proc/config.gz`) & `lsmod`:**
  - `CONFIG_SND=y`, `CONFIG_SND_USB=y`, `# CONFIG_SND_USB_AUDIO is not set` (`# CONFIG_USB_AUDIO is not set`).
  - `lsmod` zeigt ausschließlich `brcmfmac_wcc`, `brcmfmac`, `brcmutil`, `ufs_exynos`, `ufshcd_pltfrm`, `ufshcd_core`, `phy_exynos_ufs` (kein Sound-Modul geladen).
- **PipeWire / WirePlumber (`rescue` UID 1000, `wpctl status`):**
  - `PipeWire 1.4.2` + `WirePlumber 0.5.8` (`libspa-0.2-bluetooth 1.4.2-1`), `Phone Shell Volume Control` (`phosh`) & `GNOME Volume Control Media Keys` verbunden; aktive Default-Sink ist `35. Dummy Output [vol: 0.64]` (keine Hardware-Audio-Devices/Sources).
- **Bluetooth-Audio-Pfad (`hci0`, `BlueZ 5.82-1.1`):**
  - `hciconfig -a hci0`: `UP RUNNING`, `BD Address 43:89:00:00:1F:AC`, `BT 5.2`, `Service Classes: Rendering, Capturing, Audio, Telephony`, `errors: 0`.
  - `bluetoothctl show`: `Powered: yes`, registrierte Audio-Profile/UUIDs aktiv: `Audio Source (0000110a-...)`, `Audio Sink (0000110b-...)`, `A/V Remote Control (0000110e-...)`, `A/V Remote Control Target (0000110c-...)`, `Handsfree (0000111e-...)`, `Handsfree Audio Gateway (0000111f-...)`.

## 1. Warum `/proc/asound` leer ist (Dummy Output)

In `v62` sind `CONFIG_SOUND=y`, `CONFIG_SND=y` und `CONFIG_SND_SOC=y` aktiv, sodass `/proc/asound/{cards,devices,modules,pcm,timers,version}` existiert (`--- no soundcards ---`). PipeWire zeigt deshalb `Dummy Output` solange keine ALSA- oder Bluetooth-Audio-Sink verbunden ist.

## 2. Vendor-ABOX Architektur (`exynos2100.dts` + `abox/`)

| Komponente | Vendor-Quelle (`universal2100`) | Abhängigkeit / Blocker im Mainline-Port |
| :--- | :--- | :--- |
| **`abox-gic@18cf0000`** | `gicd` (`0x18cf1000`), `gicc` (`0x18cf2000`), SPI `0x19` (`abox_gic.c`) | `abox_gic_init_gic()` und Register-Zugriffe nutzen `exynos_smc(SMC_CMD_REG, SMC_REG_ID_SFR_W(...))` — erfordern EL3-Secure-Monitor-Freigabe. |
| **`abox@18c50000`** | `sfr` (`0x18c50000`), `sysreg` (`0x18c10000`), `sram` (`0x18e00000`), `timer` (`0x18ce0000`), `mailbox_apm` (`0x15500000`), `pd_aud`, `cmu_aud` (`pll`, `pll1`, `audif`, `bus`, `cnt`, `cp_pcmc`, `aud_pcmc`), IOMMU + `reserved-memory` | Kein `CMU_AUD`, kein `pd_aud` und kein `abox`-Subsystem im Mainline-Kernel. |
| **`abox-core@18c55000` / `@18c55080`** | Dual CA32 Calliope DSPs, PMU `0x36c0..0x3724`, `calliope_sram.bin` (`samsung,fw-signed`), `calliope_dram.bin`, `calliope_sram_2.bin`, `calliope_dram_2.bin` + 20 `samsung,abox-ext-bin` Blobs | Signierte Calliope-Firmware + 20 ABOX-Blobs (dürfen nicht ins Git); DSP-Boot (`abox_enable()`) scheitert ohne Firmware/EL3. |
| **`abox-rdma@18c51000..` / `abox-wdma` / `abox-uaif2`** | `abox_rdma.c` (`samsung,abox-rdma`), `sound` (`exynos2100_madera`) mit `uaif2` (`dsp_a`) -> `cs35l41@41` & `cs35l41@40` | **Kein Host-only DMA ohne Calliope:** `abox_rdma.c` und `abox_tplg.c` kommunizieren über `abox_request_ipc()` mit laufendem Calliope-DSP (`CALLIOPE_ENABLED`). Eigenständige `samsung-i2s`-Host-Blöcke existieren in Exynos 2100 für den internen Lautsprecher nicht. |

## 3. Befund CS35L41 / PERIC2 / Hardware-Reset (`v60`–`v66`)

- **PERIC2 / HSI2C_19 (`v61`, `v62`):** `CMU_PERIC2` (`11d00000`), `pinctrl_peric2` (`11d30000`), `usi@11f100c0`, `hsi2c@11f10000` (`/dev/i2c-3`) sind sauber und ohne Bootloop (`measure-clk-pd` `16/0 PASS`).
- **CS35L41 / Reset / `vdd_ldo2` (`v60`, `v63`, `v64`, `v65`, `v66`):** `v66-ldo2-only` (`23b97e7d0`) bestätigte **FAIL BOOTLOOP** (~9 s nach Rescue-Start, Rollback auf `v62` `3a1f09a0` -> `fcc4c587`). Damit löst bereits das Einschalten von `vdd_ldo2` (`S2MPS23 LDO2`) allein den Hardware-Reset aus (unabhängig von `gpb1` und `cs35l41`). Alle `cs35l41`/`gpb1`/`ldo2`-DT-Änderungen bleiben deaktiviert; `v63`, `v64`, `v65`, `v66` werden nie erneut paketiert oder geflasht.

## 4. Aktiver Einzelschritt (`v68-usb-audio`) ohne `cs35l41`-DT/Reset/`vdd_ldo2`

1. **USB-Audio (`CONFIG_SND_USB_AUDIO=y` -> `v68-usb-audio`):** Einzige Konfigurationsänderung in `p3s_rescue_defconfig` (mit Kconfig-Abhängigkeiten `CONFIG_SND_USB=y`, `CONFIG_SND_HWDEP=y`, `CONFIG_SND_RAWMIDI=y`, ohne DT-Änderung) für USB-C Audio-Adapter/DACs in `/proc/asound/cards` und PipeWire.
2. **Bluetooth A2DP (`hci0`):** Bereits aktiv im Userspace (`BlueZ 5.82-1.1`, `PipeWire 1.4.2-1`, `WirePlumber 0.5.8-2`, `libspa-0.2-bluetooth 1.4.2-1` mit `Audio Source`/`Audio Sink`/`AVRCP`/`HFP`-UUIDs).
