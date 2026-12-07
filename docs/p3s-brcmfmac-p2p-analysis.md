# `brcmfmac` P2P-Device Timeout Analysis (`p2p-dev-wlp1s0`, BCM4389)

## Observed Symptom (`v54` / `measure-47-soak-1207-0810.txt`)

During boot on `mb011` (`BCM4389/3 wl0: Jul 25 2024 01:41:47 version 20.80.87.4 (wlan=r1074309 c1 release) FWID 01-3fe70789`), `dmesg` consistently logs at ~10–13 s after boot (around 2.5 s after `brcmf_c_preinit_dcmds` prints the firmware banner):

```text
[   11.304953] brcmfmac: brcmf_c_preinit_dcmds: Firmware: BCM4389/3 wl0: Jul 25 2024 01:41:47 version 20.80.87.4 (wlan=r1074309 c1 release) FWID 01-3fe70789
[   13.792992] ieee80211 phy0: brcmf_p2p_create_p2pdev: timeout occurred
[   13.804987] ieee80211 phy0: brcmf_cfg80211_add_iface: add iface p2p-dev-wlp1s0 type 10 failed: err=-5
```

STA operation (`wlp1s0`, `NL80211_IFTYPE_STATION`) is unaffected (`wlp1s0:connected:mindstorms`, SSH over WLAN ok, `stalls=0`).

---

## Root Cause Trace in Driver Source

1. **Capability advertisement (`feature.c` -> `cfg80211.c`)**:
   - `brcmf_feat_attach()` -> `brcmf_feat_firmware_capabilities()` (`drivers/net/wireless/broadcom/brcm80211/brcmfmac/feature.c:231-254`, `brcmf_fwcap_map[]` at `feature.c:40`) reads the firmware `"cap"` iovar. Samsung's BCM4389 `bcmdhd_sta.bin_c1` includes `"p2p"`, so `BRCMF_FEAT_P2P` is set in `drvr->feat_flags`.
   - `brcmf_setup_ifmodes()` (`drivers/net/wireless/broadcom/brcm80211/brcmfmac/cfg80211.c:7680, 7694-7697`) checks `brcmf_feat_is_enabled(ifp, BRCMF_FEAT_P2P)` and exposes `BIT(NL80211_IFTYPE_P2P_CLIENT) | BIT(NL80211_IFTYPE_P2P_GO) | BIT(NL80211_IFTYPE_P2P_DEVICE)` in `wiphy->interface_modes` and `wiphy->iface_combinations`.
   - Because `p2pon` defaults to `0` (`common.c:45, 528`), `core.c:1287-1288` calls `brcmf_p2p_attach(cfg, false)`, which sets `p2p->p2pdev_dynamically = true` (`p2p.c:2547`).

2. **Userspace triggers `NL80211_IFTYPE_P2P_DEVICE` (`type = 10`)**:
   - When `NetworkManager` / `wpa_supplicant` starts right after `p3s-pcie-wlan.service`, it sees `NL80211_IFTYPE_P2P_DEVICE` in `wiphy->interface_modes` and requests `p2p-dev-wlp1s0` (`type = 10`).
   - `nl80211_new_interface()` (`net/wireless/nl80211.c:5163, 5178`) passes `cfg80211_iftype_allowed()` and invokes `brcmf_cfg80211_add_iface()` (`cfg80211.c:978-1024`).
   - `brcmf_cfg80211_add_iface()` validates the interface combination (`brcmf_vif_add_validate()`, `cfg80211.c:518-531`) and dispatches `NL80211_IFTYPE_P2P_DEVICE` to `brcmf_p2p_add_vif()` (`p2p.c:2284, 2310-2312`) -> `brcmf_p2p_create_p2pdev()` (`p2p.c:2173-2252`).

3. **Why `brcmf_p2p_create_p2pdev()` times out with `-5` (`-EIO`)**:
   - `brcmf_p2p_create_p2pdev()` calls `brcmf_p2p_set_firmware(pri_ifp, p2p->dev_addr)` (`p2p.c:2203`) and **ignores its return value**.
   - Inside `brcmf_p2p_set_firmware()` (`p2p.c:455-477`), `BRCMF_C_DOWN`, `"apsta" = 1`, `BRCMF_C_UP`, and `"p2p_disc" = 0` are all issued **without checking return codes**; only `"p2p_da_override"` is checked (`p2p.c:471-475`).
   - In `dmesg`, neither `"failed to update device address ret %d"` (`p2p.c:474`) nor `"set p2p_disc error"` (`p2p.c:2211`) appears. Thus `"p2p_da_override"` and `"p2p_disc" = 1` (`p2p.c:2209`) return `0`, **but the firmware never delivers the `BRCMF_E_IF` (`BRCMF_E_IF_ADD`) event** expected by `brcmf_fweh_handle_if_event()` (`fweh.c:144-168`) / `brcmf_notify_vif_event()` (`cfg80211.c:6914-6930`) — either because `apsta = 1` failed silently in `bcmdhd_sta` firmware or because Samsung's `bcmdhd_101_18` firmware does not emit an upstream-style `BRCMF_E_IF_ADD` (`NOIF`) on `p2p_disc = 1`.
   - `brcmf_cfg80211_wait_vif_event(p2p->cfg, BRCMF_E_IF_ADD, BRCMF_VIF_EVENT_TIMEOUT)` (`p2p.c:2218-2219`, `cfg80211.h:95`: `1500 ms`) times out (`err == 0`), logs `bphy_err(drvr, "timeout occurred\n")` (`p2p.c:2223`), leaves `p2p_disc` set to `1`, frees `p2p_vif`, and returns `ERR_PTR(-EIO)` (`-5`).
   - `brcmf_cfg80211_add_iface()` (`cfg80211.c:1017-1019`) then logs `add iface p2p-dev-wlp1s0 type 10 failed: err=-5`.

---

## Proposed Minimal Patch & Rationale

Patch file (not applied to the kernel tree in this documentation-only step):
[brcmfmac-bcm4389-skip-p2pdev.patch](brcmfmac-bcm4389-skip-p2pdev.patch)

1. **Clear `BRCMF_FEAT_P2P` on `BRCM_CC_4389_CHIP_ID` (`feature.c`)**:
   - Directly alongside the existing `BRCM_CC_4389_CHIP_ID` guard for `BRCMF_FEAT_FWSUP`, clear `BIT(BRCMF_FEAT_P2P)`.
   - `brcmf_setup_ifmodes()` (`cfg80211.c:7680`) then omits `P2P_DEVICE`/`P2P_CLIENT`/`P2P_GO` from `wiphy->interface_modes`. Userspace (`NetworkManager`/`wpa_supplicant`) never requests `p2p-dev-wlp1s0`, eliminating:
     - the 1500 ms `BRCMF_VIF_EVENT_TIMEOUT` stall during boot,
     - the `BRCMF_C_DOWN` -> `apsta=1` -> `BRCMF_C_UP` bounce on `wlp1s0` during STA startup,
     - both `dmesg` error lines and the stale `p2p-dev-wlp1s0:disconnected:` NM entry.
   - Note: returning `NULL` from `brcmf_cfg80211_add_iface()` is **not** valid (`nl80211_new_interface()` triggers `WARN_ON(!wdev)` and returns `-EPROTO`); returning `ERR_PTR(-EOPNOTSUPP)` alone still triggers `bphy_err` in `cfg80211.c:1018` unless `BRCMF_FEAT_P2P` is cleared from `wiphy->interface_modes`.
2. **Harden `p2p.c` error paths (`brcmf_p2p_set_firmware` / `brcmf_p2p_create_p2pdev` / `brcmf_p2p_add_vif` / `brcmf_p2p_attach`)**:
   - Check the return value of `"apsta" = 1` in `brcmf_p2p_set_firmware()` (bringing the interface back `BRCMF_C_UP` before returning) and propagate `brcmf_p2p_set_firmware()` errors in `brcmf_p2p_create_p2pdev()` as `-EOPNOTSUPP` before arming `vif_event`.
   - Reset `p2p_disc = 0` on `BRCMF_E_IF_ADD` timeout so firmware state is not left dirty.
   - Gate `brcmf_p2p_add_vif()` and `brcmf_p2p_attach(..., p2pdev_forced)` on `brcmf_feat_is_enabled(..., BRCMF_FEAT_P2P)`.
3. **Zero STA impact**:
   - `NL80211_IFTYPE_STATION`, `brcmf_apsta_add_vif()`, `brcmf_p2p_scan_prep()` (which immediately returns `0` when no `DIRECT-` P2P wildcard SSID is present), and all STA join/connect/TX/RX paths remain completely untouched.
