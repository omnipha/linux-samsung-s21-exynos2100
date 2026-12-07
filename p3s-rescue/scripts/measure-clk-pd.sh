#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Read-only SSH measurement script for Issue #54 (clk_ignore_unused / pd_ignore_unused).
# Collects clk_summary, pm_genpd_summary, regulator_summary, and per-consumer
# runtime PM / driver states from a running Debian (or rescue) session on mb011.
#
# Usage:
#   p3s-rescue/scripts/measure-clk-pd.sh [--host ADDR] [--user USER] [--port PORT]
#                                        [--identity KEY] [--out FILE] [--local]

set -uo pipefail

TARGET_HOST="${P3S_SSH_HOST:-172.16.42.2}"
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
SSH_TIMEOUT="${P3S_SSH_TIMEOUT:-5}"
OUT_FILE=""
LOCAL_MODE=0

usage() {
	sed -n '2,12p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--host|--ip) require_arg $# "$1"; TARGET_HOST="$2"; shift 2 ;;
	--user)      require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)      require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)  require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--out)       require_arg $# "$1"; OUT_FILE="$2"; shift 2 ;;
	--local)     LOCAL_MODE=1; shift ;;
	-h|--help)   usage; exit 0 ;;
	*)           echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

REMOTE_SCRIPT=$(cat <<'EOF'
set -u

SUDO=""
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
	SUDO="sudo -n"
fi

ro_cat() {
	local path="$1"
	if [ -r "$path" ]; then
		cat "$path" 2>&1
	elif [ -n "$SUDO" ]; then
		$SUDO cat "$path" 2>&1
	else
		printf '<unreadable: %s>\n' "$path"
		return 1
	fi
}

section() {
	printf '\n### %s\n' "$1"
}

printf 'timestamp_utc: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'hostname: %s\n' "$(hostname 2>/dev/null || echo unknown)"

section "kernel / cmdline / boot_id"
uname -a 2>&1 || true
printf 'boot_id: %s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)"
printf 'proc_cmdline: %s\n' "$(cat /proc/cmdline 2>/dev/null || echo unreadable)"
if [ -r /proc/device-tree/chosen/bootargs ]; then
	printf 'dt_bootargs: %s\n' "$(tr '\0' ' ' < /proc/device-tree/chosen/bootargs 2>/dev/null || true)"
fi

section "debugfs /sys/kernel/debug/clk/clk_summary"
CLK_TMP=$(mktemp)
if ro_cat /sys/kernel/debug/clk/clk_summary > "$CLK_TMP"; then
	cat "$CLK_TMP"
else
	cat "$CLK_TMP"
fi

section "clk_summary unused candidates (enable_cnt=0 prepare_cnt=0)"
if [ -s "$CLK_TMP" ]; then
	awk 'NR <= 3 || ($2 ~ /^[0-9]+$/ && $2 == 0 && $3 == 0)' "$CLK_TMP"
fi
rm -f "$CLK_TMP"

section "debugfs /sys/kernel/debug/clk/clk_orphan_summary"
ro_cat /sys/kernel/debug/clk/clk_orphan_summary || true

section "debugfs /sys/kernel/debug/pm_genpd/pm_genpd_summary"
ro_cat /sys/kernel/debug/pm_genpd/pm_genpd_summary || true

section "debugfs /sys/kernel/debug/regulator/regulator_summary"
ro_cat /sys/kernel/debug/regulator/regulator_summary || true

section "consumer platform devices (driver / runtime_pm / dt clocks & pds)"
for dev_name in \
	10e00000.usb \
	10c00000.phy \
	13100000.ufs \
	13104000.phy \
	chosen:framebuffer \
	10400000.clock-controller \
	10700000.clock-controller \
	11000000.clock-controller \
	10a00000.clock-controller \
	18400000.clock-controller \
	19c00000.clock-controller \
	19e00000.clock-controller \
	105600c0.usi/10560000.i2c \
	105700c0.usi/10570000.i2c \
	105d00c0.usi/105d0000.i2c \
	18500000.gpu \
	113b0000.pcie \
	10430000.pinctrl \
	10730000.pinctrl \
	11040000.pinctrl \
	15900000.mailbox \
	15862000.power-domain \
	15862080.power-domain \
	15862100.power-domain \
	15862300.power-domain \
	15862480.power-domain
do
	dev_path="/sys/devices/platform/soc@0/${dev_name}"
	[ -d "$dev_path" ] || dev_path="/sys/devices/platform/${dev_name}"
	if [ ! -d "$dev_path" ]; then
		printf '%s: <absent>\n' "$dev_name"
		continue
	fi
	drv=$(readlink -f "${dev_path}/driver" 2>/dev/null || echo "<unbound>")
	drv="${drv##*/}"
	rst=$(cat "${dev_path}/power/runtime_status" 2>/dev/null || echo "n/a")
	rctl=$(cat "${dev_path}/power/control" 2>/dev/null || echo "n/a")
	ruse=$(cat "${dev_path}/power/runtime_usage" 2>/dev/null || echo "n/a")
	has_clk=$([ -e "${dev_path}/of_node/clocks" ] && echo "yes" || echo "no")
	has_pd=$([ -e "${dev_path}/of_node/power-domains" ] && echo "yes" || echo "no")
	printf '%s: drv=%s rpm_status=%s rpm_ctrl=%s rpm_usage=%s dt_clks=%s dt_pds=%s\n' \
		"$dev_name" "$drv" "$rst" "$rctl" "$ruse" "$has_clk" "$has_pd"
done

section "i2c touchscreen / pmic / typec & stageable consumers"
for i2c_dev in /sys/bus/i2c/devices/*; do
	[ -e "$i2c_dev" ] || continue
	name=$(cat "${i2c_dev}/name" 2>/dev/null || echo "n/a")
	drv=$(readlink -f "${i2c_dev}/driver" 2>/dev/null || echo "<unbound>")
	rst=$(cat "${i2c_dev}/power/runtime_status" 2>/dev/null || echo "n/a")
	printf '%s: name=%s drv=%s rpm_status=%s\n' "${i2c_dev##*/}" "$name" "${drv##*/}" "$rst"
done

for stage_dev in /sys/devices/platform/soc@0/18500000.gpu /sys/devices/platform/soc@0/113b0000.pcie; do
	if [ -d "$stage_dev" ]; then
		st=$(ro_cat "${stage_dev}/stage" 2>/dev/null | tr -d '\n' || echo "n/a")
		ss=$(ro_cat "${stage_dev}/status" 2>/dev/null | tr -d '\n' || echo "n/a")
		printf '%s: stage=%s status=(%s)\n' "${stage_dev##*/}" "$st" "$ss"
	fi
done

if [ -d /sys/class/net/wlp1s0 ]; then
	printf 'wlp1s0: operstate=%s carrier=%s\n' \
		"$(cat /sys/class/net/wlp1s0/operstate 2>/dev/null || echo n/a)" \
		"$(cat /sys/class/net/wlp1s0/carrier 2>/dev/null || echo n/a)"
else
	printf 'wlp1s0: <absent>\n'
fi

section "phy class devices & dmesg clk/genpd status"
for phy_dev in /sys/class/phy/*; do
	[ -e "$phy_dev" ] || continue
	rst=$(cat "${phy_dev}/power/runtime_status" 2>/dev/null || echo "n/a")
	rctl=$(cat "${phy_dev}/power/control" 2>/dev/null || echo "n/a")
	printf '%s: rpm_status=%s rpm_ctrl=%s\n' "${phy_dev##*/}" "$rst" "$rctl"
done
if command -v dmesg >/dev/null 2>&1; then
	{ dmesg 2>/dev/null || $SUDO dmesg 2>/dev/null || true; } | grep -E 'clk:|genpd:|exynos-pd|10c00000\.phy|10e00000\.usb|15862480\.power-domain|15862300\.power-domain|15862000\.power-domain|15862080\.power-domain|15862100\.power-domain|10700000\.clock-controller|18400000\.clock-controller|18500000\.gpu|19c00000\.clock-controller|19e00000\.clock-controller|10430000\.pinctrl|10730000\.pinctrl|11040000\.pinctrl|simple-framebuffer|chosen:framebuffer' | tail -n 40 || true
fi
EOF
)

run_collect() {
	if [ "${LOCAL_MODE}" -eq 1 ]; then
		sh -s <<EOF
${REMOTE_SCRIPT}
EOF
		return $?
	fi

	local -a ssh_opts=(
		-o BatchMode=yes
		-o ConnectTimeout="${SSH_TIMEOUT}"
		-o StrictHostKeyChecking=accept-new
		-p "${SSH_PORT}"
	)
	if [ -n "${SSH_IDENTITY}" ]; then
		ssh_opts+=(-i "${SSH_IDENTITY}")
	fi

	ssh "${ssh_opts[@]}" "${SSH_USER}@${TARGET_HOST}" "sh -s" <<EOF
${REMOTE_SCRIPT}
EOF
}

if [ -n "${OUT_FILE}" ]; then
	run_collect | tee "${OUT_FILE}"
	rc=${PIPESTATUS[0]}
else
	run_collect
	rc=$?
fi

exit "${rc}"
