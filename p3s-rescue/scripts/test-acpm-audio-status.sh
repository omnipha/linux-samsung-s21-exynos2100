#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-acpm-audio-status.sh (#60).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-acpm-audio-status.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-acpm-audio-status.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & invalid CLI usage guards
[ -x "${TARGET}" ] || fail "p3s-acpm-audio-status.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" --unknown-flag >/dev/null 2>&1; then
	fail "expected unknown flag to exit 2"
fi
if "${TARGET}" --port abc >/dev/null 2>&1; then
	fail "expected non-numeric port to exit 2"
fi
if "${TARGET}" --host 10.0.0.2 10.0.0.3 >/dev/null 2>&1; then
	fail "expected extra positional target to exit 2"
fi
ok "executable, bash -n, and CLI guards pass"

# 2. Default --dry-run does not invoke SSH or create logs
SSH_CALLED="${TMPDIR_ROOT}/ssh_called"
FAKE_SSH="${TMPDIR_ROOT}/fake-ssh"
cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
touch "${SSH_CALLED}"
exit 99
EOF
chmod +x "${FAKE_SSH}"

DRY_OUT=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --log "${TMPDIR_ROOT}/dry.log" rescue@10.0.0.2)
[ ! -e "${SSH_CALLED}" ] || fail "dry-run unexpectedly invoked SSH"
[ ! -e "${TMPDIR_ROOT}/dry.log" ] || fail "dry-run must not write a log"
grep -q '^DRY_RUN_OK target=rescue@10.0.0.2$' <<< "${DRY_OUT}" || fail "missing DRY_RUN_OK: ${DRY_OUT}"
ok "default --dry-run prints plan without invoking SSH"

# 3. Direct unit tests of shared p3s_acpm_classify_facts
P3S_ACPM_SOURCE_ONLY=1 source "${TARGET}"

OUT=$(p3s_acpm_classify_facts "y" "yes" "yes" "okay" "okay" "okay" "yes" "okay" "okay" "y" "exynos-acpm-mbox")
grep -q '^ACPM_AUDIO_RESULT=READY reason=fw_interface_present_and_audio_nodes_enabled evidence=sysfs_acpm_driver+proc_device_tree scope=prereqs_only fw=1 ' <<< "${OUT}" || fail "unit READY wrong: ${OUT}"

OUT=$(p3s_acpm_classify_facts "unset" "no" "yes" "okay" "okay" "okay" "yes" "okay" "okay" "y" "exynos-acpm-mbox")
grep -q '^ACPM_AUDIO_RESULT=NO_HW reason=fw_interface_missing fw=0 ' <<< "${OUT}" || fail "unit acpm_cfg unset wrong: ${OUT}"

OUT=$(p3s_acpm_classify_facts "y" "no" "yes" "okay" "okay" "okay" "yes" "okay" "okay" "y" "exynos-acpm-mbox")
grep -q '^ACPM_AUDIO_RESULT=NO_HW reason=fw_interface_missing fw=0 ' <<< "${OUT}" || fail "unit fw_iface missing wrong: ${OUT}"

OUT=$(p3s_acpm_classify_facts "y" "yes" "no" "okay" "okay" "okay" "yes" "okay" "okay" "y" "wrong-mailbox-drv")
grep -q '^ACPM_AUDIO_RESULT=NO_HW reason=fw_interface_missing fw=0 acpm_cfg=y fw_drv=yes mbox=no mbox_drv=wrong-mailbox-drv$' <<< "${OUT}" || fail "unit mailbox wrong driver wrong: ${OUT}"

OUT=$(p3s_acpm_classify_facts "unknown" "yes" "yes" "okay" "okay" "okay" "yes" "okay" "okay" "unknown" "exynos-acpm-mbox")
grep -q '^ACPM_AUDIO_RESULT=NO_HW reason=kconfig_unavailable fw=1 acpm_cfg=unknown ' <<< "${OUT}" || fail "unit unknown kconfig with drivers bound wrong: ${OUT}"

OUT=$(p3s_acpm_classify_facts "unknown" "yes" "yes" "okay" "okay" "okay" "no" "absent" "absent" "unknown" "exynos-acpm-mbox")
grep -q '^ACPM_AUDIO_RESULT=NO_HW reason=audio_nodes_disabled fw=1 acpm_cfg=unknown ' <<< "${OUT}" || fail "unit unknown kconfig with v83 disabled nodes wrong: ${OUT}"

OUT=$(p3s_acpm_classify_facts "y" "yes" "yes" "okay" "okay" "okay" "yes" "disabled" "disabled" "unset" "exynos-acpm-mbox")
grep -q '^ACPM_AUDIO_RESULT=NO_HW reason=audio_nodes_disabled fw=1 ' <<< "${OUT}" || fail "unit disabled audio nodes wrong: ${OUT}"

OUT=$(p3s_acpm_classify_facts "y" "yes" "yes" "okay" "okay" "okay" "no" "absent" "absent" "unset" "exynos-acpm-mbox")
grep -q '^ACPM_AUDIO_RESULT=NO_HW reason=audio_nodes_disabled fw=1 ' <<< "${OUT}" || fail "unit v83 absent audio nodes wrong: ${OUT}"
ok "direct unit tests on shared p3s_acpm_classify_facts cover all state rules"

setup_fake_remote() {
	local name="$1"
	local root="${TMPDIR_ROOT}/${name}"
	local bin="${root}/bin"
	mkdir -p "${bin}" \
		"${root}/proc/device-tree/firmware/power-management" \
		"${root}/proc/device-tree/soc@0/mailbox@15900000" \
		"${root}/proc/device-tree/soc@0/power-domain@15861880" \
		"${root}/proc/device-tree/soc@0/clock-controller@18c00000" \
		"${root}/proc/device-tree/soc@0/audio-controller@18c50c20" \
		"${root}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@40" \
		"${root}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@41" \
		"${root}/proc/device-tree/sound" \
		"${root}/sys/bus/platform/drivers/exynos-acpm-protocol" \
		"${root}/sys/bus/platform/drivers/exynos-acpm-mbox" \
		"${root}/sys/bus/platform/drivers/s2mps2x-acpm-pmic" \
		"${root}/sys/bus/platform/devices/firmware:power-management/s2mps23-pmic" \
		"${root}/sys/bus/platform/devices/15900000.mailbox"

	ln -sfn "${root}/sys/bus/platform/drivers/exynos-acpm-protocol" \
		"${root}/sys/bus/platform/devices/firmware:power-management/driver"
	ln -sfn "${root}/sys/bus/platform/drivers/s2mps2x-acpm-pmic" \
		"${root}/sys/bus/platform/devices/firmware:power-management/s2mps23-pmic/driver"
	ln -sfn "${root}/sys/bus/platform/drivers/exynos-acpm-mbox" \
		"${root}/sys/bus/platform/devices/15900000.mailbox/driver"

	printf 'okay\0' > "${root}/proc/device-tree/firmware/power-management/status"
	printf 'okay\0' > "${root}/proc/device-tree/soc@0/mailbox@15900000/status"
	printf 'okay\0' > "${root}/proc/device-tree/soc@0/power-domain@15861880/status"
	printf 'okay\0' > "${root}/proc/device-tree/soc@0/clock-controller@18c00000/status"
	printf 'okay\0' > "${root}/proc/device-tree/soc@0/audio-controller@18c50c20/status"
	printf 'okay\0' > "${root}/proc/device-tree/sound/status"
	printf 'okay\0' > "${root}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@40/status"
	printf 'okay\0' > "${root}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@41/status"
	printf 'samsung-p3s\0' > "${root}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@40/cirrus,subsystem-id"
	printf 'samsung-p3s\0' > "${root}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@41/cirrus,subsystem-id"

	{
		echo "CONFIG_EXYNOS_ACPM_PROTOCOL=y"
		echo "CONFIG_MAILBOX=y"
		echo "CONFIG_REGULATOR_S2MPS2X_ACPM=y"
		echo "# CONFIG_EXYNOS_ACPM_CLK is not set"
		echo "CONFIG_SND_SOC_SAMSUNG=y"
		echo "CONFIG_SND_SOC_SAMSUNG_P3S_CS35L40=y"
		echo "CONFIG_SND_SOC_CS35L41_I2C=y"
	} | gzip -c > "${root}/proc/config.gz"

	cat > "${bin}/uname" <<'EOF'
#!/bin/bash
echo "7.3.0-p3s-rescue"
EOF
	cat > "${bin}/cat" <<EOF
#!/bin/bash
case "\${1:-}" in
/proc/sys/kernel/random/boot_id) echo "6b117458-test-boot-id" ;;
/proc/*|/sys/*) /bin/cat "${root}\$1" ;;
*) /bin/cat "\$@" ;;
esac
EOF
	cat > "${bin}/readlink" <<EOF
#!/bin/bash
arg="\${@: -1}"
if [[ "\${arg}" == /sys/* ]]; then
	/bin/readlink -f "${root}\${arg}"
else
	/bin/readlink "\$@"
fi
EOF
	cat > "${bin}/zcat" <<EOF
#!/bin/bash
if [ "\${1:-}" = "/proc/config.gz" ]; then
	/bin/zcat "${root}/proc/config.gz"
else
	/bin/zcat "\$@"
fi
EOF
	cat > "${bin}/sudo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-n" ]; then shift; fi
case "${1:-}" in
dmesg)
	echo "[    0.310000] exynos-acpm-protocol firmware:power-management: Exynos ACPM initialized"
	echo "[    0.312000] pd_aud 15861880.power-domain: registered"
	;;
*) exit 1 ;;
esac
EOF
	chmod +x "${bin}/uname" "${bin}/cat" "${bin}/readlink" "${bin}/zcat" "${bin}/sudo"
	echo "${root}"
}

make_rewriting_ssh() {
	local root="$1"
	local ssh_log="$2"
	local minimal_path="${root}/bin:/bin:/usr/bin"
	cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
set -euo pipefail
printf 'ARGS: %s\n' "\$*" >> "${ssh_log}"
while [ \$# -gt 0 ]; do
	case "\$1" in
	-p|-i|-o) shift 2 ;;
	*) shift ;;
	esac
done
SCRIPT=\$(cat)
SCRIPT=\${SCRIPT//\/sys\/bus\/platform/${root}\/sys\/bus\/platform}
SCRIPT=\${SCRIPT//\/proc\/device-tree/${root}\/proc\/device-tree}
SCRIPT=\${SCRIPT//\/proc\/config.gz/${root}\/proc\/config.gz}
PATH="${minimal_path}" bash -s <<< "\${SCRIPT}"
EOF
	chmod +x "${FAKE_SSH}"
}

# 4. Positive case: fw interface present + audio nodes enabled -> ACPM_AUDIO_READY, preserves known_hosts
R1=$(setup_fake_remote "ready")
make_rewriting_ssh "${R1}" "${R1}/ssh.args"
KH_FILE="${TMPDIR_ROOT}/known_hosts"
printf '10.0.0.2 ssh-ed25519 AAAATESTKEY\n' > "${KH_FILE}"

OUT1=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --known-hosts "${KH_FILE}" --log "${TMPDIR_ROOT}/ready.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_READY reason=fw_interface_present_and_audio_nodes_enabled scope=prereqs_only ' <<< "${OUT1}" || fail "expected ACPM_AUDIO_READY: ${OUT1}"
grep -q 'FW_INTERFACE: acpm_driver_registered=yes fw_pm_drv=exynos-acpm-protocol fw_bound=yes mailbox_drv=exynos-acpm-mbox mailbox_bound=yes ' "${TMPDIR_ROOT}/ready.log" || fail "missing FW_INTERFACE line in log"
grep -q 'StrictHostKeyChecking=accept-new' "${R1}/ssh.args" || fail "missing accept-new option"
grep -q 'AAAATESTKEY' "${KH_FILE}" || fail "known_hosts modified"
ok "fw interface present + audio nodes enabled returns ACPM_AUDIO_READY (prereqs_only)"

# 5. Unreadable/missing /proc/config.gz with both real drivers bound -> kconfig_unavailable (DT okay) or audio_nodes_disabled (v83), never fw_interface_missing or READY
R_NOCFG=$(setup_fake_remote "nocfg-ready-dt")
rm -f "${R_NOCFG}/proc/config.gz"
make_rewriting_ssh "${R_NOCFG}" "${R_NOCFG}/ssh.args"

OUT_NOCFG=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nocfg.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_NO_HW reason=kconfig_unavailable ' <<< "${OUT_NOCFG}" || fail "expected kconfig_unavailable when config.gz missing: ${OUT_NOCFG}"
grep -q 'fw_bound=yes mailbox_drv=exynos-acpm-mbox mailbox_bound=yes' "${TMPDIR_ROOT}/nocfg.log" || fail "expected real drivers bound in log"
grep -q 'ACPM_AUDIO_RESULT=NO_HW reason=kconfig_unavailable fw=1 acpm_cfg=unknown ' "${TMPDIR_ROOT}/nocfg.log" || fail "missing fw=1 acpm_cfg=unknown in log"

R_NOCFG_V83=$(setup_fake_remote "nocfg-v83")
rm -f "${R_NOCFG_V83}/proc/config.gz"
rm -rf "${R_NOCFG_V83}/proc/device-tree/soc@0/audio-controller@18c50c20" \
	"${R_NOCFG_V83}/proc/device-tree/sound" \
	"${R_NOCFG_V83}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@40/cirrus,subsystem-id" \
	"${R_NOCFG_V83}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@41/cirrus,subsystem-id"
make_rewriting_ssh "${R_NOCFG_V83}" "${R_NOCFG_V83}/ssh.args"

OUT_NOCFG_V83=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/nocfg-v83.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_NO_HW reason=audio_nodes_disabled ' <<< "${OUT_NOCFG_V83}" || fail "expected audio_nodes_disabled when v83 DT + missing config.gz: ${OUT_NOCFG_V83}"
if grep -qE 'No such file or directory|bash:' "${TMPDIR_ROOT}/nocfg-v83.log"; then
	fail "unexpected shell error noise in nocfg-v83.log"
fi
ok "missing /proc/config.gz with bound drivers avoids fw_interface_missing and false READY"

# 6. Wrong mailbox driver or unbound firmware power-management -> fw_interface_missing
R_WRONG_MBOX=$(setup_fake_remote "wrong-mbox")
mkdir -p "${R_WRONG_MBOX}/sys/bus/platform/drivers/dummy-mailbox"
ln -sfn "${R_WRONG_MBOX}/sys/bus/platform/drivers/dummy-mailbox" \
	"${R_WRONG_MBOX}/sys/bus/platform/devices/15900000.mailbox/driver"
make_rewriting_ssh "${R_WRONG_MBOX}" "${R_WRONG_MBOX}/ssh.args"

OUT_WRONG_MBOX=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/wrongmbox.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_NO_HW reason=fw_interface_missing ' <<< "${OUT_WRONG_MBOX}" || fail "wrong mailbox driver must fail fw_interface check: ${OUT_WRONG_MBOX}"
grep -q 'mailbox_drv=dummy-mailbox mailbox_bound=no' "${TMPDIR_ROOT}/wrongmbox.log" || fail "missing mailbox_drv=dummy-mailbox in log"

R2=$(setup_fake_remote "fw-missing")
rm -f "${R2}/sys/bus/platform/devices/firmware:power-management/driver"
make_rewriting_ssh "${R2}" "${R2}/ssh.args"

OUT2=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/fwmissing.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_NO_HW reason=fw_interface_missing ' <<< "${OUT2}" || fail "expected fw_interface_missing: ${OUT2}"
ok "wrong mailbox driver and unbound firmware power-management return fw_interface_missing"

# 7. Audio nodes disabled (main DT PR#99 disabled + v83 absent) -> ACPM_AUDIO_NO_HW reason=audio_nodes_disabled without shell errors
R3=$(setup_fake_remote "nodes-disabled")
printf 'disabled\0' > "${R3}/proc/device-tree/soc@0/audio-controller@18c50c20/status"
printf 'disabled\0' > "${R3}/proc/device-tree/sound/status"
make_rewriting_ssh "${R3}" "${R3}/ssh.args"

OUT3=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/disabled.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_NO_HW reason=audio_nodes_disabled ' <<< "${OUT3}" || fail "expected audio_nodes_disabled: ${OUT3}"

R4=$(setup_fake_remote "v83-absent")
rm -rf "${R4}/proc/device-tree/soc@0/audio-controller@18c50c20" \
	"${R4}/proc/device-tree/sound" \
	"${R4}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@40/cirrus,subsystem-id" \
	"${R4}/proc/device-tree/soc@0/usi@11f100c0/i2c@11f10000/cs35l40@41/cirrus,subsystem-id"
{
	echo "CONFIG_EXYNOS_ACPM_PROTOCOL=y"
	echo "CONFIG_MAILBOX=y"
	echo "# CONFIG_SND_SOC_SAMSUNG is not set"
} | gzip -c > "${R4}/proc/config.gz"
make_rewriting_ssh "${R4}" "${R4}/ssh.args"

OUT4=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/v83.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_NO_HW reason=audio_nodes_disabled ' <<< "${OUT4}" || fail "expected v83 audio_nodes_disabled: ${OUT4}"
grep -q 'subsys_40=absent subsys_41=absent abox_uaif2=absent sound=absent' "${TMPDIR_ROOT}/v83.log" || fail "missing v83 DT facts in log"
if grep -qE 'No such file or directory|bash:' "${TMPDIR_ROOT}/v83.log"; then
	fail "unexpected shell error noise in v83.log when optional DT properties are absent"
fi
ok "disabled and v83-absent audio DT nodes return ACPM_AUDIO_NO_HW reason=audio_nodes_disabled cleanly"

# 7. Denied sudo -n dmesg tolerated cleanly without aborting
R5=$(setup_fake_remote "dmesg-denied")
cat > "${R5}/bin/sudo" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "${R5}/bin/sudo"
make_rewriting_ssh "${R5}" "${R5}/ssh.args"

OUT5=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/dmesgdenied.log" rescue@10.0.0.2)
grep -q '^ACPM_AUDIO_READY ' <<< "${OUT5}" || fail "denied dmesg must be tolerated: ${OUT5}"
grep -q '^DMESG_ACPM_STATE: readable=0$' "${TMPDIR_ROOT}/dmesgdenied.log" || fail "expected readable=0 in log"
ok "denied sudo -n dmesg tolerated read-only without failing probe"

# 8. Failing remote stage & SSH failure -> ACPM_AUDIO_FAIL exit 1
R6=$(setup_fake_remote "dt-missing")
rm -rf "${R6}/proc/device-tree"
make_rewriting_ssh "${R6}" "${R6}/ssh.args"

ERR6=""
if ERR6=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/dtmissing.log" rescue@10.0.0.2 2>&1); then
	fail "expected missing /proc/device-tree to exit 1"
fi
grep -q 'ACPM_AUDIO_ERR stage=devicetree' "${TMPDIR_ROOT}/dtmissing.log" || fail "missing stage=devicetree in log"
grep -q 'ACPM_AUDIO_FAIL stage=devicetree' <<< "${ERR6}" || fail "missing ACPM_AUDIO_FAIL stage=devicetree: ${ERR6}"

cat > "${FAKE_SSH}" <<'EOF'
#!/bin/bash
echo "ssh: connect to host 10.0.0.2 port 22: Connection timed out" >&2
exit 255
EOF
chmod +x "${FAKE_SSH}"
ERR_SSH=""
if ERR_SSH=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/sshfail.log" rescue@10.0.0.2 2>&1); then
	fail "expected SSH rc=255 failure to exit 1"
fi
grep -q 'ACPM_AUDIO_FAIL stage=remote_exec rc=255 ' <<< "${ERR_SSH}" || fail "missing SSH rc=255 fail: ${ERR_SSH}"
ok "failing remote stage and SSH failure exit 1 cleanly"

# 9. Missing, truncated, malformed, and duplicate remote terminal markers -> ACPM_AUDIO_FAIL stage=result_marker
for kind in missing truncated malformed malformed_ready duplicate; do
	cat > "${FAKE_SSH}" <<EOF
#!/bin/bash
cat >/dev/null
case "${kind}" in
missing)
	echo "META: kernel=7.3.0-p3s-rescue"
	;;
truncated)
	printf 'ACPM_AUDIO_RES'
	;;
malformed)
	echo "ACPM_AUDIO_RESULT=BOGUS"
	;;
malformed_ready)
	echo "ACPM_AUDIO_RESULT=READY reason=ok_without_evidence"
	;;
duplicate)
	echo "ACPM_AUDIO_RESULT=NO_HW reason=audio_nodes_disabled fw=1"
	echo "ACPM_AUDIO_RESULT=READY reason=fw_interface_present_and_audio_nodes_enabled evidence=sysfs_acpm_driver+proc_device_tree fw=1"
	;;
esac
EOF
	chmod +x "${FAKE_SSH}"
	ERR_MK=""
	if ERR_MK=$(P3S_SSH_CMD="${FAKE_SSH}" "${TARGET}" --run --log "${TMPDIR_ROOT}/mk-${kind}.log" rescue@10.0.0.2 2>&1); then
		fail "expected ${kind} remote marker to fail non-zero"
	fi
	grep -q 'ACPM_AUDIO_FAIL stage=result_marker ' <<< "${ERR_MK}" || fail "expected stage=result_marker for ${kind}: ${ERR_MK}"
done
ok "missing, truncated, malformed, and duplicate remote markers fail closed (ACPM_AUDIO_FAIL)"

echo "ALL_TESTS_PASSED (${PASS})"
