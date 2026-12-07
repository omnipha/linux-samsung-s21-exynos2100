#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-side test and fault-injection suite for p3s-wlan-try.sh (#52).
#
# Usage: p3s-rescue/scripts/test-wlan-try.sh

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TRY_BIN="${SCRIPT_DIR}/p3s-wlan-try.sh"
PCIE_LIB="${SCRIPT_DIR}/../initramfs/usr/lib/p3s-pcie.sh"
PCIE_INIT_BIN="${SCRIPT_DIR}/../initramfs/usr/sbin/p3s-pcie-init"

PASS=0
FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

[ -f "${TRY_BIN}" ] || { echo "FAIL: missing ${TRY_BIN}" >&2; exit 1; }

TEST_TMP=$(mktemp -d "/tmp/p3s-test-wlan-try.XXXXXX")
trap 'rm -rf "${TEST_TMP}"' EXIT

setup_env() {
	local d="$1"
	rm -rf "${d}"
	mkdir -p "${d}/alt" "${d}/brcm" \
	         "${d}/sys/bus/pci/devices/0000:01:00.0" \
	         "${d}/sys/class/net/ncm0" \
	         "${d}/proc" "${d}/bin"

	printf 'fw-c1\n' > "${d}/alt/bcmdhd_sta.bin_c1"
	printf 'fw-c0\n' > "${d}/alt/bcmdhd_sta.bin_c0"
	printf 'fw-b0\n' > "${d}/alt/bcmdhd_sta.bin"
	printf 'nv-c1\n' > "${d}/alt/nvram.txt_ES40_semco_c1"
	printf 'nv-c0\n' > "${d}/alt/nvram.txt_ES32_semco_c0"
	printf 'clm\n'   > "${d}/alt/bcmdhd_clm.blob"

	echo "0x14e4" > "${d}/sys/bus/pci/devices/0000:01:00.0/vendor"
	echo "0x4441" > "${d}/sys/bus/pci/devices/0000:01:00.0/device"
	: > "${d}/sys/bus/pci/devices/0000:01:00.0/remove"
	: > "${d}/sys/bus/pci/rescan"
	echo "up" > "${d}/sys/class/net/ncm0/operstate"

	cat > "${d}/proc/net_tcp" <<'EOF'
  sl  local_address rem_address   st
   0: 00000000:0016 00000000:0000 0A
EOF
	: > "${d}/proc/net_tcp6"
	: > "${d}/dmesg.log"
	: > "${d}/actions.log"

	cat > "${d}/bin/mock-pcie-init" <<'EOF'
#!/bin/sh
echo "pcie-init $*" >> "${MOCK_ACTIONS_FILE}"
exit 0
EOF
	cat > "${d}/bin/mock-modprobe" <<'EOF'
#!/bin/sh
echo "modprobe $*" >> "${MOCK_ACTIONS_FILE}"
if [ "$1" = "-r" ]; then
	rm -rf "${MOCK_NET_DIR}/wlan0"
	exit 0
fi
if [ -n "${MOCK_WIN_FW:-}" ]; then
	if cmp -s "${MOCK_WIN_FW}" "${MOCK_BRCM_DIR}/brcmfmac4389-pcie.bin" && \
	   cmp -s "${MOCK_WIN_NV}" "${MOCK_BRCM_DIR}/brcmfmac4389-pcie.txt"; then
		mkdir -p "${MOCK_NET_DIR}/wlan0"
		echo "down" > "${MOCK_NET_DIR}/wlan0/operstate"
		exit 0
	fi
	echo "[   99.000000] brcmfmac: FW failed to initialize (written=0xffffffff bar1_win=0x400000 cfg_win=0x400000)" >> "${MOCK_DMESG_FILE}"
	exit 0
fi
if [ "${MOCK_FAIL_FW:-0}" = "1" ]; then
	echo "[   50.100000] brcmfmac: FW failed to initialize (written=0xffffffff bar1_win=0x400000 cfg_win=0x400000)" >> "${MOCK_DMESG_FILE}"
	exit 0
fi
mkdir -p "${MOCK_NET_DIR}/wlan0"
echo "down" > "${MOCK_NET_DIR}/wlan0/operstate"
EOF
	cat > "${d}/bin/mock-rmmod" <<'EOF'
#!/bin/sh
exit 0
EOF
	cat > "${d}/bin/mock-lsmod" <<'EOF'
#!/bin/sh
exit 0
EOF
	cat > "${d}/bin/mock-dmesg" <<'EOF'
#!/bin/sh
cat "${MOCK_DMESG_FILE}"
EOF
	cat > "${d}/bin/mock-iw" <<'EOF'
#!/bin/sh
if [ "$1" = "dev" ] && [ "${2:-}" = "" ]; then
	[ -d "${MOCK_NET_DIR}/wlan0" ] && echo "	Interface wlan0"
	exit 0
fi
if [ "${MOCK_HIDE_SSID:-0}" = "1" ]; then
	echo "	SSID: OTHER"
else
	echo "	SSID: MINDSTORMS"
fi
EOF
	cat > "${d}/bin/mock-ip" <<'EOF'
#!/bin/sh
exit 0
EOF
	cat > "${d}/bin/mock-sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
	chmod 0755 "${d}/bin/"*
}

run_try() {
	local d="$1"; shift
	MOCK_DMESG_FILE="${d}/dmesg.log" \
	MOCK_ACTIONS_FILE="${d}/actions.log" \
	MOCK_NET_DIR="${d}/sys/class/net" \
	MOCK_BRCM_DIR="${d}/brcm" \
	P3S_WLAN_ALT_DIR="${d}/alt" \
	P3S_WLAN_FW_DIR="${d}/brcm" \
	P3S_WLAN_NET_DIR="${d}/sys/class/net" \
	P3S_WLAN_PCI_DIR="${d}/sys/bus/pci/devices" \
	P3S_WLAN_PCI_RESCAN="${d}/sys/bus/pci/rescan" \
	P3S_WLAN_PROC_NET_TCP="${d}/proc/net_tcp" \
	P3S_WLAN_PROC_NET_TCP6="${d}/proc/net_tcp6" \
	P3S_WLAN_PCIE_INIT_CMD="${d}/bin/mock-pcie-init" \
	P3S_WLAN_MODPROBE_CMD="${d}/bin/mock-modprobe" \
	P3S_WLAN_RMMOD_CMD="${d}/bin/mock-rmmod" \
	P3S_WLAN_LSMOD_CMD="${d}/bin/mock-lsmod" \
	P3S_WLAN_DMESG_CMD="${d}/bin/mock-dmesg" \
	P3S_WLAN_IW_CMD="${d}/bin/mock-iw" \
	P3S_WLAN_IP_CMD="${d}/bin/mock-ip" \
	P3S_WLAN_SLEEP_CMD="${d}/bin/mock-sleep" \
	bash "${TRY_BIN}" --wait 1 "$@"
}

# Case 1: Single <fw> <nvram> <clm> pass + stages into brcm + passes debug=0xfffff
c1="${TEST_TMP}/c1"
setup_env "${c1}"
out=$(run_try "${c1}" bcmdhd_sta.bin_c0 nvram.txt_ES32_semco_c0 bcmdhd_clm.blob 2>&1)
rc=$?
if [ "${rc}" -eq 0 ] \
   && printf '%s\n' "${out}" | grep -q '^PASS: ' \
   && grep -q 'modprobe brcmfmac debug=0xfffff' "${c1}/actions.log" \
   && cmp -s "${c1}/alt/bcmdhd_sta.bin_c0" "${c1}/brcm/brcmfmac4389-pcie.bin" \
   && cmp -s "${c1}/alt/nvram.txt_ES32_semco_c0" "${c1}/brcm/brcmfmac4389-pcie.txt"; then
	ok "case 1 (positive): stages fw+nvram+clm, modprobe debug=0xfffff, scan MINDSTORMS -> PASS"
else
	bad "case 1 failed (rc=${rc}): ${out}"
fi

# Case 2: Firmware init failure extracts dmesg delta error line cleanly
c2="${TEST_TMP}/c2"
setup_env "${c2}"
out=$(MOCK_FAIL_FW=1 run_try "${c2}" bcmdhd_sta.bin_c1 nvram.txt_ES40_semco_c1 2>&1)
rc=$?
if [ "${rc}" -eq 1 ] && printf '%s\n' "${out}" | grep -q 'reason=no-wlan-iface' \
   && printf '%s\n' "${out}" | grep -q 'written=0xffffffff'; then
	ok "case 2 (negative): FW failed to initialize extracted from dmesg delta"
else
	bad "case 2 failed (rc=${rc}): ${out}"
fi

# Case 3: Missing firmware file fails cleanly before touching module
c3="${TEST_TMP}/c3"
setup_env "${c3}"
out=$(run_try "${c3}" nonexistent.bin nvram.txt_ES40_semco_c1 2>&1)
rc=$?
if [ "${rc}" -eq 3 ] && printf '%s\n' "${out}" | grep -q 'reason=fw-missing' && [ ! -s "${c3}/actions.log" ]; then
	ok "case 3 (negative): missing firmware rejected with 0 modprobe calls"
else
	bad "case 3 failed (rc=${rc}): ${out}"
fi

# Case 4: --all mode iterates until winning combination (c0-semco) and stops
c4="${TEST_TMP}/c4"
setup_env "${c4}"
out=$(MOCK_WIN_FW="${c4}/alt/bcmdhd_sta.bin_c0" MOCK_WIN_NV="${c4}/alt/nvram.txt_ES32_semco_c0" run_try "${c4}" --all 2>&1)
rc=$?
if [ "${rc}" -eq 0 ] \
   && printf '%s\n' "${out}" | grep -q 'WINNER=bcmdhd_sta.bin_c0+nvram.txt_ES32_semco_c0' \
   && printf '%s\n' "${out}" | grep -q 'FAIL: fw=bcmdhd_sta.bin_c1 nvram=nvram.txt_ES40_semco_c1'; then
	ok "case 4 (--all sweep): iterates failing C1 then discovers winning C0+ES32 and stops"
else
	bad "case 4 failed (rc=${rc}): ${out}"
fi

# Case 5: --reset-pci writes 1 to PCI remove and rescan cleanly
c5="${TEST_TMP}/c5"
setup_env "${c5}"
out=$(run_try "${c5}" --preset c1-semco --reset-pci 2>&1)
rc=$?
if [ "${rc}" -eq 0 ] \
   && [ "$(tr -d '\n' < "${c5}/sys/bus/pci/devices/0000:01:00.0/remove")" = "1" ] \
   && [ "$(tr -d '\n' < "${c5}/sys/bus/pci/rescan")" = "1" ]; then
	ok "case 5 (--reset-pci): triggers remove + PCI rescan and succeeds"
else
	bad "case 5 failed (rc=${rc}): ${out}"
fi

# Case 6: Syntax check
if bash -n "${TRY_BIN}"; then
	ok "case 6: bash -n passed on p3s-wlan-try.sh"
else
	bad "case 6: syntax error in p3s-wlan-try.sh"
fi

echo "### test-wlan-try summary: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
