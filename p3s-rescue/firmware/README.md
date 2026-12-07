# Local p3s BCM4389 Firmware Staging (Never Committed)

Stock Samsung SM-G998B (`p3s`) BCM4389 (`14e4:4441`, chip `0x4389`) Wi-Fi
firmware, NVRAM calibration files, and CLM regulatory blobs are proprietary and
must never be committed to git or copied from another phone model.

When supplied locally under gitignored `p3s-rescue/firmware/p3s/` (or via
`P3S_WLAN_FW_DIR`):

- `brcmfmac4389-pcie.bin` -> staged as `/lib/firmware/brcm/brcmfmac4389-pcie.bin`
- `brcmfmac4389-pcie.clm_blob` -> staged as `/lib/firmware/brcm/brcmfmac4389-pcie.clm_blob`
- `brcmfmac4389-pcie.txt` -> staged as `/lib/firmware/brcm/brcmfmac4389-pcie.txt`
- `BCM.samsung,p3s.hcd` (optional Bluetooth patchram, e.g. `bcm4389C1_semco.hcd` starting at `BRCMcfgS` `0x00250000` with the 11-byte pre-Minidriver AXI header removed) -> staged as `/lib/firmware/brcm/BCM.samsung,p3s.hcd`

Optional stock p3s stepping/module fallback variants placed under
`p3s-rescue/firmware/p3s/alt/` are staged into `/lib/firmware/brcm-p3s/` so
`p3s-pcie-init --select-fw <variant>` can switch C0/C1/B0 or SEMCO/Murata
NVRAM in-place before Stage 7 bind if physical OTP/chiprev on hardware requires a
different stock p3s stepping or module vendor.

If any required file is absent at build time, `p3s-rescue/scripts/build.sh`
succeeds cleanly in non-strict mode (for CI), logs the missing input(s), and
fails only when `P3S_REQUIRE_WLAN_FW=1`. Never print or commit NVRAM RF
calibration parameters, credentials, or firmware bytes.

## Verified Local Stock `p3s` (`mb011`) Input Inventory

Source: `mb011` stock `vendor.img`
(`samsung/p3sxxx/p3s:11/RP1A.200720.012/G998BXXSJHZC2:user/release-keys`,
extracted from `~/phone-second-life-data/mb011/stock/super.img.lz4` into
`~/phone-second-life-data/mb011/stock/wifi-vendor/`):

| Staged Target | Source Filename | Size (B) | SHA-256 | Notes |
|---|---|---:|---|---|
| `brcmfmac4389-pcie.bin` | `bcmdhd_sta.bin_c0` | 1678144 | `7ddb80fc031d54bbfabe2a1cd30a22c0d74728d0141281e6a84c811b42c718e8` | 4389C0 STA firmware (`20.80.56.2`) |
| `brcmfmac4389-pcie.clm_blob` | `bcmdhd_clm.blob` | 57440 | `d52bc311084ebfbfaf45ee2d483bf9de43438f6ef89e2cb43afa7d9d2300ce4c` | Shared p3s CLM regulatory blob |
| `brcmfmac4389-pcie.txt` | `nvram.txt_ES32_semco_c0` | 17789 | `e8f03991c00612eb70e485372560ce0bec28767a35e9296dd81521b407d92025` | 4389C0 SEMCO SWB-E53 ES3.2 candidate |

Additional verified stock `p3s` variants kept in `p3s-rescue/firmware/p3s/alt/`
(`bcmdhd_sta.bin_c1` `234e3abe...` + `nvram.txt_ES40_semco_c1` `bb111969...`,
`bcmdhd_sta.bin` `605ce149...` + `nvram.txt` `aa73ca35...`,
`nvram.txt_4389_3321` / `nvram.txt_4389_3323` `4ff3fabf...`, `nvram.txt_4389_3332` `1951c29a...`,
`nvram.txt_ES30_semco_c0` `2178c239...`, and Murata `nvram.txt_1wk_es40_c0`..`es43_c0`)
cover C1 / C0 / B0 / SEMCO / Murata 1WK modules without guessing cross-board blobs;
exact live chiprev/CID/RF calibration remains unproven until hardware verification on `mb011`.
