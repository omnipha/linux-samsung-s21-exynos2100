#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Read-only SSH measurement script for Issue #54 (clk_ignore_unused / pd_ignore_unused).
# Collects clk_summary, pm_genpd_summary, regulator_summary, and per-consumer
# runtime PM / driver states from a running Debian (or rescue) session on mb011.
#
# Usage:
#   p3s-rescue/scripts/measure-clk-pd.sh [--host ADDR] [--user USER] [--port PORT]
#                                        [--identity KEY] [--out FILE]
#                                        [--report FILE] [--compare REF]
#                                        [--input FILE] [--local]

set -uo pipefail

TARGET_HOST="${P3S_SSH_HOST:-172.16.42.2}"
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
SSH_TIMEOUT="${P3S_SSH_TIMEOUT:-5}"
OUT_FILE=""
REPORT_FILE=""
COMPARE_REF=""
INPUT_FILE="${P3S_MEASURE_INPUT:-}"
LOCAL_MODE=0

usage() {
	sed -n '2,14p' "$0"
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
	--report)    require_arg $# "$1"; REPORT_FILE="$2"; shift 2 ;;
	--compare)   require_arg $# "$1"; COMPARE_REF="$2"; shift 2 ;;
	--input|--file) require_arg $# "$1"; INPUT_FILE="$2"; shift 2 ;;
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
KERNEL_UNAME=$(uname -a 2>&1 || true)
printf '%s\n' "${KERNEL_UNAME}"
printf 'kernel: %s\n' "${KERNEL_UNAME}"
printf 'boot_id: %s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)"
printf 'proc_cmdline: %s\n' "$(cat /proc/cmdline 2>/dev/null || echo unreadable)"
if [ -r /proc/device-tree/chosen/bootargs ]; then
	printf 'dt_bootargs: %s\n' "$(tr '\0' ' ' < /proc/device-tree/chosen/bootargs 2>/dev/null || true)"
else
	printf 'dt_bootargs: <absent>\n'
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
	11d00000.clock-controller \
	10a00000.clock-controller \
	18400000.clock-controller \
	18c00000.clock-controller \
	19c00000.clock-controller \
	19e00000.clock-controller \
	105600c0.usi/10560000.i2c \
	105700c0.usi/10570000.i2c \
	105d00c0.usi/105d0000.i2c \
	11f100c0.usi/11f10000.i2c \
	18500000.gpu \
	113b0000.pcie \
	10430000.pinctrl \
	10730000.pinctrl \
	11040000.pinctrl \
	11d30000.pinctrl \
	15900000.mailbox \
	15861880.power-domain \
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
	{ dmesg 2>/dev/null || $SUDO dmesg 2>/dev/null || true; } | grep -E 'clk:|genpd:|exynos-pd|10c00000\.phy|10e00000\.usb|15861880\.power-domain|15862480\.power-domain|15862300\.power-domain|15862000\.power-domain|15862080\.power-domain|15862100\.power-domain|10700000\.clock-controller|18400000\.clock-controller|18c00000\.clock-controller|18500000\.gpu|19c00000\.clock-controller|19e00000\.clock-controller|10430000\.pinctrl|10730000\.pinctrl|11040000\.pinctrl|simple-framebuffer|chosen:framebuffer' | tail -n 40 || true
fi
EOF
)

run_collect() {
	if [ -n "${INPUT_FILE}" ]; then
		if [ ! -r "${INPUT_FILE}" ]; then
			echo "cannot read input file: ${INPUT_FILE}" >&2
			return 1
		fi
		cat "${INPUT_FILE}"
		return $?
	fi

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

write_report_file() {
	local dest="$1" src="$2"
	local dest_dir tmp_dest
	dest_dir=$(dirname -- "${dest}")
	mkdir -p "${dest_dir}" || return 1
	tmp_dest=$(umask 077 && mktemp "${dest_dir}/.measure-report.XXXXXX") || return 1
	chmod 600 "${tmp_dest}" || { rm -f "${tmp_dest}"; return 1; }
	cat "${src}" > "${tmp_dest}" || { rm -f "${tmp_dest}"; return 1; }
	chmod 600 "${tmp_dest}" || { rm -f "${tmp_dest}"; return 1; }
	mv -f "${tmp_dest}" "${dest}" || { rm -f "${tmp_dest}"; return 1; }
	chmod 600 "${dest}"
}

compare_with_ref() {
	local actual_file="$1" ref_file="$2"
	if [ ! -r "${ref_file}" ]; then
		echo "FAIL: reference_readable | Ist=unreadable (${ref_file}) | Soll=readable file"
		echo "RESULT: FAIL (0 passed, 1 failed)"
		return 1
	fi
	python3 - "${actual_file}" "${ref_file}" <<'PYEOF'
import re
import sys

actual_path, ref_path = sys.argv[1], sys.argv[2]

def read_text(path):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        return fh.read()

def split_sections(text):
    sections = {"__header__": []}
    current = "__header__"
    for line in text.splitlines():
        m = re.match(r"^### (.+)$", line)
        if m:
            current = m.group(1).strip()
            sections.setdefault(current, [])
        else:
            sections[current].append(line)
    return sections

def parse_report(text):
    sections = split_sections(text)
    hdr_lines = sections.get("__header__", []) + sections.get("kernel / cmdline / boot_id", [])
    fields = {}
    kernel_fallback = ""
    for line in hdr_lines:
        for key in ("timestamp_utc", "hostname", "kernel", "boot_id", "proc_cmdline", "dt_bootargs"):
            prefix = key + ":"
            if line.startswith(prefix):
                fields[key] = line[len(prefix):].strip()
        if not kernel_fallback and line.startswith("Linux "):
            kernel_fallback = line.strip()
    if not fields.get("kernel") and kernel_fallback:
        fields["kernel"] = kernel_fallback

    # clk_summary
    clk_lines = sections.get("debugfs /sys/kernel/debug/clk/clk_summary", [])
    clk_readable = False
    seen_sep = False
    cmu_hw_y = {}
    cmu_all = {}
    for line in clk_lines:
        if line.startswith("-----"):
            seen_sep = True
            clk_readable = True
            continue
        if not seen_sep:
            continue
        m = re.match(r"^\s*(gout_[A-Za-z0-9_]+)\s+\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+([YN])\b", line)
        if m:
            gate, hw = m.group(1), m.group(2)
            parts = gate.split("_")
            cmu = parts[1] if len(parts) > 2 else "unknown"
            cmu_all.setdefault(cmu, []).append(gate)
            if hw == "Y":
                cmu_hw_y.setdefault(cmu, []).append(gate)
    for cmu in list(cmu_hw_y.keys()):
        cmu_hw_y[cmu] = sorted(cmu_hw_y[cmu])

    # clk_orphan_summary
    orphan_lines_raw = sections.get("debugfs /sys/kernel/debug/clk/clk_orphan_summary", [])
    orphan_readable = False
    seen_orphan_sep = False
    orphan_entries = []
    for line in orphan_lines_raw:
        if line.startswith("-----"):
            seen_orphan_sep = True
            orphan_readable = True
            continue
        if not seen_orphan_sep:
            continue
        stripped = line.strip()
        if stripped:
            orphan_entries.append(stripped)

    # pm_genpd_summary
    genpd_lines = sections.get("debugfs /sys/kernel/debug/pm_genpd/pm_genpd_summary", [])
    seen_pd_sep = False
    pd_states = {}
    for line in genpd_lines:
        if line.startswith("-----"):
            seen_pd_sep = True
            continue
        if not seen_pd_sep:
            continue
        m = re.match(r"^(power-domain@[0-9a-fA-F]+)\s+(\S+)\b", line)
        if m:
            pd_states[m.group(1)] = m.group(2)

    # consumer platform devices
    dev_lines = sections.get("consumer platform devices (driver / runtime_pm / dt clocks & pds)", [])
    devices = {}
    for line in dev_lines:
        m = re.match(r"^([^:\s]+):\s+(.*)$", line.strip())
        if not m:
            continue
        dev_name, rest = m.group(1), m.group(2)
        if rest == "<absent>":
            devices[dev_name] = {"absent": True}
            continue
        info = {"absent": False}
        for tok in rest.split():
            if "=" in tok:
                k, v = tok.split("=", 1)
                info[k] = v
        devices[dev_name] = info

    return {
        "fields": fields,
        "clk_readable": clk_readable,
        "cmu_all": cmu_all,
        "cmu_hw_y": cmu_hw_y,
        "orphan_readable": orphan_readable,
        "orphan_entries": orphan_entries,
        "pd_states": pd_states,
        "devices": devices,
    }

actual = parse_report(read_text(actual_path))
ref = parse_report(read_text(ref_path))

passed = 0
failed = 0

def mark(ok, name, ist, soll):
    global passed, failed
    if ok:
        passed += 1
        print(f"PASS: {name} | Ist={ist} | Soll={soll}")
    else:
        failed += 1
        print(f"FAIL: {name} | Ist={ist} | Soll={soll}")

print(f"# compare actual_boot_id={actual['fields'].get('boot_id', '<missing>')} ref_boot_id={ref['fields'].get('boot_id', '<missing>')}")
print(f"# actual_timestamp={actual['fields'].get('timestamp_utc', '<missing>')} ref_timestamp={ref['fields'].get('timestamp_utc', '<missing>')}")

# 1. Header fields
req_headers = ("timestamp_utc", "hostname", "kernel", "boot_id", "proc_cmdline", "dt_bootargs")
missing_hdr = [
    k for k in req_headers
    if not actual["fields"].get(k) or actual["fields"][k] in ("unknown", "unreadable", "<absent>")
]
mark(
    len(missing_hdr) == 0,
    "report_headers",
    f"present={len(req_headers) - len(missing_hdr)}/{len(req_headers)}" + (f" missing={missing_hdr}" if missing_hdr else ""),
    f"all {len(req_headers)} headers non-empty ({','.join(req_headers)})",
)

# 2. cmdline & dt_bootargs without clk_ignore_unused / pd_ignore_unused
for key in ("proc_cmdline", "dt_bootargs"):
    val = actual["fields"].get(key, "")
    bad_tokens = re.findall(r"\b(?:clk_ignore_unused|pd_ignore_unused)\b", val)
    ok = bool(val) and val not in ("unreadable", "<absent>") and not bad_tokens
    ist = val if val else "<missing>"
    if bad_tokens:
        ist = f"forbidden={sorted(set(bad_tokens))} in '{val}'"
    mark(ok, f"{key}_no_ignore_unused", ist, "vorhanden und ohne clk_ignore_unused/pd_ignore_unused")

# 3. clk_orphan_summary empty
orphan_ok = actual["orphan_readable"] and len(actual["orphan_entries"]) == 0
if not actual["orphan_readable"]:
    orphan_ist = "<unreadable or missing>"
elif actual["orphan_entries"]:
    orphan_ist = f"{len(actual['orphan_entries'])} orphans ({'; '.join(actual['orphan_entries'][:5])})"
else:
    orphan_ist = "0 orphans"
mark(orphan_ok, "clk_orphan_summary_empty", orphan_ist, "0 orphans")

# 4. 8 CMUs (7 platform exynos2100-cmu with dt_clks=yes + CMU_TOP CLK_OF_DECLARE active)
platform_cmus = (
    "10400000.clock-controller",
    "10700000.clock-controller",
    "10a00000.clock-controller",
    "11000000.clock-controller",
    "18400000.clock-controller",
    "19c00000.clock-controller",
    "19e00000.clock-controller",
)
cmu_ok_cnt = 0
cmu_errs = []
for dev in platform_cmus:
    d = actual["devices"].get(dev)
    if d and not d.get("absent") and d.get("drv") == "exynos2100-cmu" and d.get("dt_clks") == "yes":
        cmu_ok_cnt += 1
    else:
        if not d or d.get("absent"):
            cmu_errs.append(f"{dev}=<absent>")
        else:
            cmu_errs.append(f"{dev}=(drv={d.get('drv','?')},dt_clks={d.get('dt_clks','?')})")
cmu_top_gates = actual["cmu_hw_y"].get("cmu", [])
cmu_top_ok = actual["clk_readable"] and len(cmu_top_gates) > 0
total_cmu_ok = cmu_ok_cnt + (1 if cmu_top_ok else 0)
cmu_all_ok = (cmu_ok_cnt == len(platform_cmus)) and cmu_top_ok
ist_str = f"{total_cmu_ok}/8 ({cmu_ok_cnt}/7 platform drv=exynos2100-cmu dt_clks=yes + CMU_TOP hw=Y gates={len(cmu_top_gates)})"
if cmu_errs:
    ist_str += f" errors={cmu_errs}"
mark(
    cmu_all_ok,
    "cmus_bound",
    ist_str,
    "8/8 CMUs (7/7 platform drv=exynos2100-cmu dt_clks=yes + CMU_TOP CLK_OF_DECLARE aktiv)",
)

# 5. 5 Power Domains on
expected_pds = (
    "power-domain@15862000",
    "power-domain@15862080",
    "power-domain@15862100",
    "power-domain@15862300",
    "power-domain@15862480",
)
pd_on_cnt = sum(1 for pd in expected_pds if actual["pd_states"].get(pd) == "on")
pd_detail = ", ".join(f"{pd.split('@')[1]}={actual['pd_states'].get(pd, '<absent>')}" for pd in expected_pds)
mark(pd_on_cnt == len(expected_pds), "pm_domains_on", f"{pd_on_cnt}/5 on ({pd_detail})", "5/5 on")

# 6. pinctrl peric0/peric1/hsi1 drv=samsung-pinctrl dt_clks=yes
expected_pinctrls = (
    ("peric0", "10430000.pinctrl"),
    ("peric1", "10730000.pinctrl"),
    ("hsi1", "11040000.pinctrl"),
)
pin_ok_cnt = 0
pin_details = []
for label, dev in expected_pinctrls:
    d = actual["devices"].get(dev)
    if d and not d.get("absent") and d.get("drv") == "samsung-pinctrl" and d.get("dt_clks") == "yes":
        pin_ok_cnt += 1
        pin_details.append(f"{label}({dev})=ok")
    elif not d or d.get("absent"):
        pin_details.append(f"{label}({dev})=<absent>")
    else:
        pin_details.append(f"{label}({dev})=(drv={d.get('drv','?')},dt_clks={d.get('dt_clks','?')})")
mark(
    pin_ok_cnt == len(expected_pinctrls),
    "pinctrl_clks",
    f"{pin_ok_cnt}/3 ({', '.join(pin_details)})",
    "3/3 (peric0, peric1, hsi1 drv=samsung-pinctrl dt_clks=yes)",
)

# 7. Per-CMU sorted list of hw=Y gates matches reference (allowing known post-v54 opt-in/BT/PERIC2/AUD consumer & protected gates)
allowed_extra_hw_y = {
    "cmu": {
        "gout_cmu_aud_bus",
        "gout_cmu_aud_cpu",
        "gout_cmu_peric1_ip0",
        "gout_cmu_peric2_bus",
        "gout_cmu_peric2_ip0",
        "gout_cmu_peric2_ip1",
    },
    "aud": {
        "gout_aud_cmu_pclk",
        "gout_aud_rstnsync_oscclk",
        "gout_aud_lhm_axi_p",
        "gout_aud_rstnsync_busp",
        "gout_aud_rstnsync_busd",
        "gout_aud_vts_dmic0",
        "gout_aud_vts_dmic1",
        "gout_aud_abox_aclk",
        "gout_aud_abox_aclk_irq",
        "gout_aud_abox_bclk_cnt",
        "gout_aud_abox_bclk_dsif",
        "gout_aud_abox_bclk_uaif0",
        "gout_aud_abox_bclk_uaif1",
        "gout_aud_abox_bclk_uaif2",
        "gout_aud_abox_bclk_uaif3",
        "gout_aud_abox_bclk_uaif4",
        "gout_aud_abox_bclk_uaif5",
        "gout_aud_abox_bclk_uaif6",
        "gout_aud_abox_cclk_asb",
        "gout_aud_abox_cclk_ca32",
        "gout_aud_abox_cclk_dap",
        "gout_aud_abox_sclk",
        "gout_aud_ad_apb_smmu_pclkm",
        "gout_aud_ad_apb_smmu_ns1_pclkm",
        "gout_aud_ad_apb_smmu_s_pclkm",
        "gout_aud_lhs_axi_d",
        "gout_aud_peri_axi_asb_aclkm",
        "gout_aud_peri_axi_asb_pclk",
        "gout_aud_ppmu_aclk",
        "gout_aud_ppmu_pclk",
        "gout_aud_rstnsync_cnt",
        "gout_aud_rstnsync_cpu0_sw_reset",
        "gout_aud_rstnsync_cpu1_sw_reset",
        "gout_aud_rstnsync_cpu_aclk",
        "gout_aud_rstnsync_cpu_clkin",
        "gout_aud_rstnsync_cpu_pclkdbg",
        "gout_aud_rstnsync_dsif",
        "gout_aud_rstnsync_sclk",
        "gout_aud_rstnsync_uaif0",
        "gout_aud_rstnsync_uaif1",
        "gout_aud_rstnsync_uaif2",
        "gout_aud_rstnsync_uaif3",
        "gout_aud_rstnsync_uaif4",
        "gout_aud_rstnsync_uaif5",
        "gout_aud_rstnsync_uaif6",
        "gout_aud_sysmmu_clk_s1",
        "gout_aud_sysmmu_clk_s2",
        "gout_aud_sysreg_pclk",
        "gout_aud_vgen_lite_clk",
        "gout_aud_wdt_pclk",
        "gout_aud_hsi0_bus",
        "gout_aud_hsi0_usb31drd",
        "gout_aud_abox_pcmc_clk",
        "gout_aud_abox_xclk",
        "gout_aud_axi_us_32to128_aclk",
        "gout_aud_baaw_d_audvts_pclk",
        "gout_aud_d_tzpc_pclk",
        "gout_aud_abox_c2a1_clk",
        "gout_aud_abox_c2a0_clk",
        "gout_aud_lhm_axi_d_hsi0aud",
        "gout_aud_lhs_axi_d_audhsi0",
        "gout_aud_lhs_axi_d_audvts",
        "gout_aud_mailbox0_pclk",
        "gout_aud_mailbox1_pclk",
        "gout_aud_mailbox2_pclk",
        "gout_aud_mailbox3_pclk",
        "gout_aud_rstnsync_pcmc",
        "gout_aud_trex_clk",
        "gout_aud_trex_pclk",
    },
    "g3d": {"gout_g3d_gpu_clk", "gout_g3d_gpu_clk_coregroup", "gout_g3d_gpu_clk_stacks"},
    "peric1": {
        "gout_peric1_rstnsync_uart_bt",
        "gout_peric1_uart_bt_ipclk",
        "gout_peric1_uart_bt_pclk",
    },
    "peric2": {
        "gout_peric2_cmu_pclk",
        "gout_peric2_rstnsync_oscclk",
        "gout_peric2_d_tzpc_pclk",
        "gout_peric2_gpio_pclk",
        "gout_peric2_lhm_axi_p",
        "gout_peric2_rstnsync_busp",
        "gout_peric2_rstnsync_usi_i2c",
        "gout_peric2_sysreg_pclk",
        "gout_peric2_usi09_i2c_ipclk",
        "gout_peric2_usi09_i2c_pclk",
    },
}
all_cmus = sorted(set(ref["cmu_hw_y"].keys()) | set(actual["cmu_hw_y"].keys()))
if not actual["clk_readable"] or not ref["clk_readable"] or not all_cmus:
    mark(
        False,
        "clk_summary_readable",
        f"actual_readable={actual['clk_readable']} ref_readable={ref['clk_readable']} cmus={len(all_cmus)}",
        "clk_summary readable in actual and ref with CMUs present",
    )
else:
    for cmu in all_cmus:
        act_list = actual["cmu_hw_y"].get(cmu, [])
        ref_list = ref["cmu_hw_y"].get(cmu, [])
        missing = sorted(set(ref_list) - set(act_list))
        extra = sorted(set(act_list) - set(ref_list))
        allowed = allowed_extra_hw_y.get(cmu, set())
        disallowed_extra = sorted(set(extra) - allowed)
        allowed_used = sorted(set(extra) & allowed)
        same = (not missing) and (not disallowed_extra)
        if same and not allowed_used:
            ist_val = f"{len(act_list)} gates {act_list}"
        elif same:
            ist_val = f"{len(act_list)} gates (ref+{len(allowed_used)} allowed_extra={allowed_used})"
        else:
            ist_val = f"{len(act_list)} gates missing={missing} extra={disallowed_extra}"
        mark(same, f"cmu_hw_y_gates_{cmu}", ist_val, f"{len(ref_list)} gates {ref_list}")

print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed} passed, {failed} failed)")
sys.exit(0 if failed == 0 else 1)
PYEOF
}

TMP_CAPTURE=$(mktemp)
trap 'rm -f "${TMP_CAPTURE}"' EXIT

run_collect > "${TMP_CAPTURE}"
rc=$?

if [ -n "${OUT_FILE}" ]; then
	cat "${TMP_CAPTURE}" > "${OUT_FILE}" || rc=$?
fi

if [ -n "${REPORT_FILE}" ]; then
	if ! write_report_file "${REPORT_FILE}" "${TMP_CAPTURE}"; then
		echo "failed to write report file: ${REPORT_FILE}" >&2
		rc=1
	fi
fi

if [ -n "${COMPARE_REF}" ]; then
	if [ "${rc}" -ne 0 ]; then
		echo "FAIL: collect | Ist=rc=${rc} | Soll=rc=0"
		echo "RESULT: FAIL (0 passed, 1 failed)"
		exit 1
	fi
	compare_with_ref "${TMP_CAPTURE}" "${COMPARE_REF}"
	exit $?
fi

cat "${TMP_CAPTURE}"
exit "${rc}"
