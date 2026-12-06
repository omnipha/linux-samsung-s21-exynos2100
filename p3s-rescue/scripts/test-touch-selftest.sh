#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-side test and fault-injection suite for p3s-touch-selftest (#12).
#
# Usage: p3s-rescue/scripts/test-touch-selftest.sh

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
SELFTEST_BIN="${SCRIPT_DIR}/../initramfs/usr/sbin/p3s-touch-selftest"

PASS=0
FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

[ -f "${SELFTEST_BIN}" ] || { echo "FAIL: missing ${SELFTEST_BIN}" >&2; exit 1; }

TEST_TMP=$(mktemp -d "/tmp/p3s-test-touch-selftest.XXXXXX")
trap 'rm -rf "${TEST_TMP}"' EXIT

setup_env() {
	local d="$1"
	rm -rf "${d}"
	mkdir -p "${d}/sys/bus/i2c/devices/2-0048/power" \
	         "${d}/sys/bus/i2c/drivers/s6sy761" \
	         "${d}/sys/class/input/event0/device/capabilities" \
	         "${d}/sys/class/regulator/reg0" \
	         "${d}/sys/class/regulator/reg1" \
	         "${d}/proc" "${d}/dev" "${d}/bin"

	ln -s ../../drivers/s6sy761 "${d}/sys/bus/i2c/devices/2-0048/driver"
	echo "0x3792" > "${d}/sys/bus/i2c/devices/2-0048/devid"
	echo "devid=0x3792 fw=01.02.03.04 para=00.01.02.03 img=04.05.06.07 integrity=0x80" > "${d}/sys/bus/i2c/devices/2-0048/fw_version"
	echo "max_x=4095 max_y=4095 tx=16 rx=34 event_size=16" > "${d}/sys/bus/i2c/devices/2-0048/panel_info"
	echo "1" > "${d}/sys/bus/i2c/devices/2-0048/irq_level"
	echo "10" > "${d}/sys/bus/i2c/devices/2-0048/irq_count"
	echo "on" > "${d}/sys/bus/i2c/devices/2-0048/power/control"
	echo "status=NOT_RUN" > "${d}/sys/bus/i2c/devices/2-0048/selftest"

	echo "60000000000000" > "${d}/sys/class/input/event0/device/capabilities/abs"
	echo "tsp_io" > "${d}/sys/class/regulator/reg0/name"
	echo "enabled" > "${d}/sys/class/regulator/reg0/state"
	echo "1800000" > "${d}/sys/class/regulator/reg0/microvolts"
	echo "tsp_avdd" > "${d}/sys/class/regulator/reg1/name"
	echo "enabled" > "${d}/sys/class/regulator/reg1/state"
	echo "3300000" > "${d}/sys/class/regulator/reg1/microvolts"

	cat > "${d}/proc/interrupts" <<'EOF'
           CPU0       CPU1
 53:          5          5   exynos7_wkup_irq_chip   0 Edge      s6sy761_irq
EOF

	cat > "${d}/proc/bus_input_devices" <<'EOF'
I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="s6sy761"
H: Handlers=event0 cpufreq
B: ABS=60000000000000

EOF

	cat > "${d}/bin/mock-dmesg" <<'EOF'
#!/bin/sh
cat "${MOCK_DMESG_FILE:-/dev/null}"
EOF
	: > "${d}/dmesg.log"
	echo "[    2.100000] s6sy761 2-0048: probed devid=0x3792 max=4095x4095 event_size=16 irq=53" > "${d}/dmesg.log"

	cat > "${d}/bin/mock-trigger" <<'EOF'
#!/bin/sh
sf="$1"
dir="${MOCK_ENV_DIR}"
echo "status=${MOCK_STATUS:-PASS} devid=0x3792 boot_status=0x20 fw_integrity=0x80 panel=4095x4095 tx=16 rx=34 sense_rc=0/0 sense_irq_delta=${MOCK_SENSE_IRQ_DELTA:-1} sense_event_delta=1 irq_delta=${MOCK_DRV_IRQ_DELTA:-2} event_delta=${MOCK_DRV_EV_DELTA:-2} ack_delta=1 boot_ack_delta=${MOCK_BOOT_ACK_DELTA:-0} selftest_ack=1 sw_reset_fallback=0 all_ev_rc=0 all_ev=00000000 status_ev=01000000 sft_rc=0 sft_sig=0x53465452 sft_res=0x00000000 mutu_min=1180 mutu_max=1940 mutu_nz=544 mutu_plausible=${MOCK_MUTU_PLAUS:-1} self_min=410 self_max=980 self_nz=50 self_plausible=${MOCK_SELF_PLAUS:-1}" > "${sf}"
if [ "${MOCK_BUMP_PROC_IRQ:-1}" = "1" ]; then
	cat > "${dir}/proc/interrupts" <<'EOP'
           CPU0       CPU1
 53:          7          5   exynos7_wkup_irq_chip   0 Edge      s6sy761_irq
EOP
	echo "12" > "${dir}/sys/bus/i2c/devices/2-0048/irq_count"
fi
EOF
	chmod 0755 "${d}/bin/mock-dmesg" "${d}/bin/mock-trigger"
	: > "${d}/dev/uinput"
}

run_selftest() {
	local d="$1"; shift
	MOCK_ENV_DIR="${d}" \
	MOCK_DMESG_FILE="${d}/dmesg.log" \
	P3S_TOUCH_DMESG_CMD="${d}/bin/mock-dmesg" \
	P3S_TOUCH_PROC_IRQS="${d}/proc/interrupts" \
	P3S_TOUCH_PROC_INPUT="${d}/proc/bus_input_devices" \
	P3S_TOUCH_I2C_DIR="${d}/sys/bus/i2c/devices" \
	P3S_TOUCH_INPUT_CLASS="${d}/sys/class/input" \
	P3S_TOUCH_REG_DIR="${d}/sys/class/regulator" \
	P3S_TOUCH_UINPUT_DEV="${d}/dev/uinput" \
	P3S_TOUCH_TRIGGER_CMD="${d}/bin/mock-trigger" \
	sh "${SELFTEST_BIN}" "$@"
}

# Case 1: Positive non-finger selftest + optional labeled synthetic check
c1="${TEST_TMP}/c1"
setup_env "${c1}"
out=$(run_selftest "${c1}" --with-uinput 2>&1)
rc=$?
if [ "${rc}" -eq 0 ] && printf '%s\n' "${out}" | grep -q 'RESULT=PASS' && printf '%s\n' "${out}" | grep -q 'SYNTHETIC-UINPUT-ONLY'; then
	ok "case 1 (positive): zero-finger IRQ+ACK + rawdata selftest passes and labels synthetic uinput non-HW"
else
	bad "case 1 failed (rc=${rc}): ${out}"
fi

# Case 2: Negative control - missing 2-0048
c2="${TEST_TMP}/c2"
setup_env "${c2}"
rm -rf "${c2}/sys/bus/i2c/devices/2-0048"
out=$(run_selftest "${c2}" 2>&1)
rc=$?
if [ "${rc}" -ne 0 ] && printf '%s\n' "${out}" | grep -q 'i2c-missing'; then
	ok "case 2 (negative): missing 2-0048 detected"
else
	bad "case 2 failed (rc=${rc}): ${out}"
fi

# Case 3: Negative control - axis warning present in dmesg
c3="${TEST_TMP}/c3"
setup_env "${c3}"
echo "[    2.100000] s6sy761 2-0048: the axis have not been set" >> "${c3}/dmesg.log"
out=$(run_selftest "${c3}" 2>&1)
rc=$?
if [ "${rc}" -ne 0 ] && printf '%s\n' "${out}" | grep -q 'axis-warning'; then
	ok "case 3 (negative): axis warning detected"
else
	bad "case 3 failed (rc=${rc}): ${out}"
fi

# Case 4: Negative control - bad fw_integrity
c4="${TEST_TMP}/c4"
setup_env "${c4}"
echo "devid=0x3792 fw=01.02.03.04 para=00.01.02.03 img=04.05.06.07 integrity=0x00" > "${c4}/sys/bus/i2c/devices/2-0048/fw_version"
out=$(run_selftest "${c4}" 2>&1)
rc=$?
if [ "${rc}" -ne 0 ] && printf '%s\n' "${out}" | grep -q 'fw-integrity'; then
	ok "case 4 (negative): bad firmware integrity detected"
else
	bad "case 4 failed (rc=${rc}): ${out}"
fi

# Case 5: Negative control - /proc/interrupts does NOT advance on SW reset
c5="${TEST_TMP}/c5"
setup_env "${c5}"
out=$(MOCK_BUMP_PROC_IRQ=0 run_selftest "${c5}" 2>&1)
rc=$?
if [ "${rc}" -ne 0 ] && printf '%s\n' "${out}" | grep -q 'irq-ack-failed'; then
	ok "case 5 (negative): zero /proc/interrupts delta rejected"
else
	bad "case 5 failed (rc=${rc}): ${out}"
fi

# Case 6: Negative control - implausible raw data (0/0xFF)
c6="${TEST_TMP}/c6"
setup_env "${c6}"
out=$(MOCK_MUTU_PLAUS=0 run_selftest "${c6}" 2>&1)
rc=$?
if [ "${rc}" -ne 0 ] && printf '%s\n' "${out}" | grep -q 'rawdata-implausible'; then
	ok "case 6 (negative): implausible Cm/Self raw data rejected"
else
	bad "case 6 failed (rc=${rc}): ${out}"
fi

# Case 7: Static syntax check
if sh -n "${SELFTEST_BIN}" && bash -n "${SELFTEST_BIN}"; then
	ok "case 7: shell syntax valid on p3s-touch-selftest"
else
	bad "case 7: syntax error in p3s-touch-selftest"
fi

echo "### test-touch-selftest summary: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
