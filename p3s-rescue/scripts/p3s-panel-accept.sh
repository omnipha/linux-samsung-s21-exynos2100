#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-panel-accept.sh — Read-only host-driven acceptance check for v83 panel
# geometry and simpledrm DRM bring-up on Samsung Galaxy S21 Ultra 5G (#79).
#
# Usage:
#   p3s-rescue/scripts/p3s-panel-accept.sh [OPTIONS] [USER@]HOST
#   p3s-rescue/scripts/p3s-panel-accept.sh --fixture PATH
#
# Options:
#   --host [USER@]HOST   Target SSH host (can also be passed positionally)
#   --user USER          SSH user if TARGET omits USER@ (default: rescue)
#   --port PORT          SSH port (default: 22)
#   --identity KEY       SSH private key path
#   --known-hosts PATH   Custom known_hosts file for SSH verification
#   --fixture PATH       Read-only evaluation against local fixture dir or log file
#   --min-uptime SECS    Minimum required uptime in seconds (default: 180)
#   --out FILE           Save collected raw payload to FILE
#   -h, --help           Show this help
#
# Checks:
#   1. uptime >= 180s
#   2. /dev/dri/card* present
#   3. No "deferred probe pending" for chosen:framebuffer in dmesg
#   4. /sys/firmware/devicetree/base/panel/width-mm = 71 and height-mm = 158
#   5. wlr-randr reports 71x158 mm
#   6. keel (/usr/bin/keel), deck (/usr/libexec/deck), rudder (/usr/bin/rudder) running from /usr
#
# Exit codes:
#   0 = all 6 checks passed (PANEL_ACCEPT_PASS)
#   1 = one or more checks failed or capture error (PANEL_ACCEPT_FAIL)
#   2 = invalid CLI usage

set -euo pipefail

TARGET_ARG=""
SSH_USER="${P3S_SSH_USER:-rescue}"
SSH_PORT="${P3S_SSH_PORT:-22}"
SSH_IDENTITY="${P3S_SSH_KEY:-}"
KNOWN_HOSTS="${P3S_SSH_KNOWN_HOSTS:-}"
FIXTURE_PATH=""
MIN_UPTIME="${P3S_PANEL_MIN_UPTIME:-180}"
OUT_FILE=""
SSH_CMD="${P3S_SSH_CMD:-ssh}"

usage() {
	sed -n '2,32p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
	--host)        require_arg $# "$1"; TARGET_ARG="$2"; shift 2 ;;
	--user)        require_arg $# "$1"; SSH_USER="$2"; shift 2 ;;
	--port)        require_arg $# "$1"; SSH_PORT="$2"; shift 2 ;;
	--identity)    require_arg $# "$1"; SSH_IDENTITY="$2"; shift 2 ;;
	--known-hosts) require_arg $# "$1"; KNOWN_HOSTS="$2"; shift 2 ;;
	--fixture)     require_arg $# "$1"; FIXTURE_PATH="$2"; shift 2 ;;
	--min-uptime)  require_arg $# "$1"; MIN_UPTIME="$2"; shift 2 ;;
	--out)         require_arg $# "$1"; OUT_FILE="$2"; shift 2 ;;
	-h|--help)     usage; exit 0 ;;
	--)            shift; break ;;
	-*)            echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	*)
		if [ -n "${TARGET_ARG}" ]; then
			echo "ERROR: unexpected extra positional argument: $1" >&2
			exit 2
		fi
		TARGET_ARG="$1"
		shift
		;;
	esac
done

if [ $# -gt 0 ]; then
	if [ -n "${TARGET_ARG}" ] || [ $# -gt 1 ]; then
		echo "ERROR: unexpected extra positional arguments: $*" >&2
		exit 2
	fi
	TARGET_ARG="$1"
fi

case "${MIN_UPTIME}" in
	''|*[!0-9]*) echo "ERROR: invalid --min-uptime='${MIN_UPTIME}'" >&2; exit 2 ;;
esac
case "${SSH_PORT}" in
	''|*[!0-9]*) echo "ERROR: invalid --port='${SSH_PORT}'" >&2; exit 2 ;;
esac

if [ -n "${FIXTURE_PATH}" ] && [ -n "${TARGET_ARG}" ]; then
	echo "ERROR: pass either SSH target or --fixture PATH, not both" >&2
	exit 2
fi
if [ -z "${FIXTURE_PATH}" ] && [ -z "${TARGET_ARG}" ]; then
	usage >&2
	exit 2
fi

build_dir_payload() {
	local dir="$1"
	local out="$2"
	{
		echo "===UPTIME==="
		if [ -r "${dir}/uptime_sec" ]; then
			cat "${dir}/uptime_sec"
		elif [ -r "${dir}/uptime" ]; then
			cat "${dir}/uptime"
		elif [ -r "${dir}/proc_uptime" ]; then
			cat "${dir}/proc_uptime"
		fi
		echo "===DT==="
		local w="" h=""
		if [ -r "${dir}/dt_width_mm" ]; then
			w=$(tr -d '\r\n ' < "${dir}/dt_width_mm")
		elif [ -r "${dir}/dt/width-mm" ]; then
			w=$(python3 -c 'import struct,sys; d=open(sys.argv[1],"rb").read(); print(struct.unpack(">I", d[:4])[0] if len(d)>=4 else "")' "${dir}/dt/width-mm")
		fi
		if [ -r "${dir}/dt_height_mm" ]; then
			h=$(tr -d '\r\n ' < "${dir}/dt_height_mm")
		elif [ -r "${dir}/dt/height-mm" ]; then
			h=$(python3 -c 'import struct,sys; d=open(sys.argv[1],"rb").read(); print(struct.unpack(">I", d[:4])[0] if len(d)>=4 else "")' "${dir}/dt/height-mm")
		fi
		if [ -n "${w}" ] || [ -n "${h}" ]; then
			printf '%s %s\n' "${w}" "${h}"
		fi
		echo "===DRI==="
		if [ -r "${dir}/dri" ]; then
			cat "${dir}/dri"
		elif [ -r "${dir}/dri_cards" ]; then
			cat "${dir}/dri_cards"
		fi
		echo "===DRM-DMESG==="
		if [ -r "${dir}/dmesg" ]; then
			cat "${dir}/dmesg"
		fi
		echo "===WLR-RANDR==="
		if [ -r "${dir}/wlr_randr" ]; then
			cat "${dir}/wlr_randr"
		fi
		echo "===PROC-EXES==="
		if [ -r "${dir}/proc_exes" ]; then
			cat "${dir}/proc_exes"
		elif [ -d "${dir}/proc" ]; then
			for exe in "${dir}"/proc/[0-9]*/exe; do
				[ -L "${exe}" ] || [ -e "${exe}" ] || continue
				readlink -f "${exe}" 2>/dev/null || true
			done
		fi
	} > "${out}"
}

collect_ssh_payload() {
	local target="$1"
	local out="$2"
	local ssh_target="${target}"
	if [[ "${target}" != *@* ]]; then
		ssh_target="${SSH_USER}@${target}"
	fi

	local -a ssh_opts=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes -p "${SSH_PORT}")
	if [ -n "${SSH_IDENTITY}" ]; then
		ssh_opts+=(-i "${SSH_IDENTITY}")
	fi
	if [ -n "${KNOWN_HOSTS}" ]; then
		ssh_opts+=(-o UserKnownHostsFile="${KNOWN_HOSTS}")
	fi

	if ! "${SSH_CMD}" "${ssh_opts[@]}" "${ssh_target}" "bash -s" > "${out}" <<'REMOTE_EOF'
set -u

echo "===UPTIME==="
if [ -r /proc/uptime ]; then
	awk '{print int($1)}' /proc/uptime
else
	uptime 2>/dev/null || true
fi

echo "===DT==="
dt_dir="/sys/firmware/devicetree/base/panel"
if [ -r "${dt_dir}/width-mm" ] && [ -r "${dt_dir}/height-mm" ]; then
	if command -v od >/dev/null 2>&1; then
		w_hex=$(od -An -tx1 -N4 "${dt_dir}/width-mm" 2>/dev/null | tr -d ' \t\n')
		h_hex=$(od -An -tx1 -N4 "${dt_dir}/height-mm" 2>/dev/null | tr -d ' \t\n')
		if [ "${#w_hex}" -eq 8 ] && [ "${#h_hex}" -eq 8 ]; then
			printf '%d %d\n' "$((16#${w_hex}))" "$((16#${h_hex}))"
		fi
	elif command -v python3 >/dev/null 2>&1; then
		python3 - "${dt_dir}/width-mm" "${dt_dir}/height-mm" <<'PY' 2>/dev/null || true
import struct, sys
w = struct.unpack(">I", open(sys.argv[1], "rb").read(4))[0]
h = struct.unpack(">I", open(sys.argv[2], "rb").read(4))[0]
print(f"{w} {h}")
PY
	fi
fi

echo "===DRI==="
found_dri=0
for node in /dev/dri/card*; do
	if [ -e "${node}" ]; then
		printf '%s\n' "${node}"
		found_dri=1
	fi
done
if [ "${found_dri}" -eq 0 ]; then
	echo "DRI_NONE"
fi

echo "===DRM-DMESG==="
if dmesg_out=$(dmesg 2>/dev/null || sudo -n dmesg 2>/dev/null || journalctl -k -b --no-pager 2>/dev/null || sudo -n journalctl -k -b --no-pager 2>/dev/null); then
	printf '%s\n' "${dmesg_out}"
else
	echo "DMESG_UNREADABLE"
fi

echo "===WLR-RANDR==="
uid_num=$(id -u 2>/dev/null || echo 1000)
rt_dir="/run/user/${uid_num}"
wl_sock=$(find "${rt_dir}" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
if [ -z "${wl_sock}" ]; then
	wl_sock=$(find /run/user -maxdepth 2 -name 'wayland-*' ! -name '*.lock' -print 2>/dev/null | head -n1 || true)
	if [ -n "${wl_sock}" ]; then
		rt_dir=$(dirname "${wl_sock}")
	fi
fi
if [ -n "${wl_sock}" ] && command -v wlr-randr >/dev/null 2>&1; then
	XDG_RUNTIME_DIR="${rt_dir}" WAYLAND_DISPLAY="$(basename "${wl_sock}")" \
		wlr-randr 2>&1 || true
else
	echo "WLR_RANDR_UNAVAILABLE rt_dir=${rt_dir} wl_sock=${wl_sock:-none}"
fi

echo "===PROC-EXES==="
for exe in /proc/[0-9]*/exe; do
	[ -L "${exe}" ] || continue
	target_exe=$(readlink -f "${exe}" 2>/dev/null || sudo -n readlink -f "${exe}" 2>/dev/null || true)
	[ -n "${target_exe}" ] && printf '%s\n' "${target_exe}"
done | sort -u
REMOTE_EOF
	then
		echo "ERROR: read-only SSH probe failed for ${ssh_target}" >&2
		return 1
	fi
}

TMP_PAYLOAD=$(mktemp /tmp/p3s-panel-accept.XXXXXX)
trap 'rm -f "${TMP_PAYLOAD}"' EXIT

if [ -n "${FIXTURE_PATH}" ]; then
	if [ -d "${FIXTURE_PATH}" ]; then
		build_dir_payload "${FIXTURE_PATH}" "${TMP_PAYLOAD}"
	elif [ -r "${FIXTURE_PATH}" ]; then
		cp -f "${FIXTURE_PATH}" "${TMP_PAYLOAD}"
	else
		echo "ERROR: unreadable --fixture path: ${FIXTURE_PATH}" >&2
		exit 1
	fi
else
	if ! collect_ssh_payload "${TARGET_ARG}" "${TMP_PAYLOAD}"; then
		echo "PANEL_ACCEPT_FAIL: ssh capture failed"
		exit 1
	fi
fi

if [ -n "${OUT_FILE}" ]; then
	mkdir -p "$(dirname "${OUT_FILE}")"
	cp -f "${TMP_PAYLOAD}" "${OUT_FILE}"
fi

python3 - "${TMP_PAYLOAD}" "${MIN_UPTIME}" <<'PYEOF'
import re
import sys

payload_path = sys.argv[1]
min_uptime = int(sys.argv[2])
text = open(payload_path, errors="replace").read()

lines = text.splitlines()
sections = {}
cur = "_HEADER"
sections[cur] = []
sec_re = re.compile(r"^===([A-Z0-9_-]+)===$")
for ln in lines:
    m = sec_re.match(ln.strip())
    if m:
        cur = m.group(1)
        sections.setdefault(cur, [])
    else:
        sections.setdefault(cur, []).append(ln)

passes = []
fails = []

def ok(name, detail):
    passes.append((name, detail))
    print(f"PASS: [{name}] {detail}")

def fail(name, detail):
    fails.append((name, detail))
    print(f"FAIL: [{name}] {detail}")

# 1. uptime >= min_uptime
def parse_uptime_secs():
    up_lines = [l.strip() for l in sections.get("UPTIME", []) if l.strip()]
    if not up_lines:
        up_lines = [l.strip() for l in sections.get("_HEADER", []) if "up " in l or re.match(r"^\d+(\.\d+)?(\s+\d+(\.\d+)?)?$", l.strip())]
    for ln in up_lines:
        if re.match(r"^\d+(\.\d+)?(\s+\d+(\.\d+)?)?$", ln):
            return int(float(ln.split()[0]))
        m = re.search(r"\bup\s+(.*)", ln)
        if m:
            rest = re.sub(r",\s*\d+\s+users?.*$", "", m.group(1))
            total = 0
            d_m = re.search(r"(\d+)\s+day", rest)
            if d_m:
                total += int(d_m.group(1)) * 86400
            hm_m = re.search(r"(\d+):(\d+)", rest)
            min_m = re.search(r"(\d+)\s+min", rest)
            if hm_m:
                total += int(hm_m.group(1)) * 3600 + int(hm_m.group(2)) * 60
            elif min_m:
                total += int(min_m.group(1)) * 60
            elif d_m:
                pass
            else:
                continue
            return total
    return None

uptime_sec = parse_uptime_secs()
if uptime_sec is not None and uptime_sec >= min_uptime:
    ok("uptime", f"uptime={uptime_sec}s (>= {min_uptime}s)")
else:
    fail("uptime", f"uptime={uptime_sec}s (required >= {min_uptime}s)")

# 2. /dev/dri/card* present
dri_lines = [l.strip() for l in sections.get("DRI", []) if l.strip()]
cards = [
    l for l in dri_lines
    if re.search(r"(^|\s)/dev/dri/card[0-9]+\b", l)
    and "cannot access" not in l
    and "No such file" not in l
]
if cards:
    ok("dri_card", f"found {', '.join(cards)}")
else:
    sample = dri_lines[0] if dri_lines else "missing"
    fail("dri_card", f"no /dev/dri/card* device ({sample})")

# 3. No "deferred probe pending" for chosen:framebuffer in dmesg
dmesg_sec = None
for key in ("DRM-DMESG", "DMESG"):
    if key in sections:
        dmesg_sec = sections[key]
        break
if dmesg_sec is None or any(l.strip() == "DMESG_UNREADABLE" for l in dmesg_sec):
    fail("chosen_framebuffer_deferred", "dmesg section missing or unreadable")
else:
    deferred = [
        l.strip() for l in dmesg_sec
        if "chosen:framebuffer" in l and "deferred probe pending" in l
    ]
    if deferred:
        fail("chosen_framebuffer_deferred", deferred[0])
    elif not [l for l in dmesg_sec if l.strip()]:
        fail("chosen_framebuffer_deferred", "dmesg section is empty")
    else:
        ok("chosen_framebuffer_deferred", "no deferred probe pending for chosen:framebuffer")

# 4. /sys/firmware/devicetree/base/panel/width-mm = 71 and height-mm = 158
dt_lines = [l.strip() for l in sections.get("DT", []) if l.strip()]
dt_nums = []
for ln in dt_lines:
    nums = re.findall(r"\b\d+\b", ln)
    if len(nums) >= 2:
        dt_nums = [int(nums[0]), int(nums[1])]
        break
if dt_nums == [71, 158]:
    ok("dt_panel_mm", "width-mm=71, height-mm=158")
else:
    fail("dt_panel_mm", f"expected width-mm=71 height-mm=158, got {dt_nums or dt_lines or 'missing'}")

# 5. wlr-randr reports 71x158 mm
wlr_lines = sections.get("WLR-RANDR", [])
wlr_matches = [
    l.strip() for l in wlr_lines
    if re.search(r"physical size:\s*71\s*x\s*158\s*mm\b", l, re.IGNORECASE)
] or [
    l.strip() for l in wlr_lines
    if re.search(r"^\s*71\s*x\s*158\s*mm\s*$", l, re.IGNORECASE)
]
if wlr_matches:
    ok("wlr_randr_mm", wlr_matches[0])
else:
    other_phys = [l.strip() for l in wlr_lines if "Physical size" in l]
    sample = other_phys[0] if other_phys else (wlr_lines[0].strip() if wlr_lines else "missing WLR-RANDR section")
    fail("wlr_randr_mm", f"expected Physical size 71x158 mm, got {sample}")

# 6. keel/deck/rudder running from /usr
proc_lines = [l.strip() for l in sections.get("PROC-EXES", []) if l.strip()]
expected_exes = {
    "keel": "/usr/bin/keel",
    "deck": "/usr/libexec/deck",
    "rudder": "/usr/bin/rudder",
}
proc_set = set(proc_lines)
missing_exes = [f"{k}!={v}" for k, v in expected_exes.items() if v not in proc_set]
if not missing_exes:
    ok("omnipha_usr_procs", "running /usr/bin/keel, /usr/libexec/deck, /usr/bin/rudder")
else:
    non_usr = [l for l in proc_lines if any(b in l for b in ("keel", "deck", "rudder"))]
    detail = f"missing {', '.join(missing_exes)}"
    if non_usr:
        detail += f" (seen: {', '.join(sorted(set(non_usr)))})"
    fail("omnipha_usr_procs", detail)

print(f"Summary: {len(passes)} passed, {len(fails)} failed")
if fails:
    print("PANEL_ACCEPT_FAIL")
    sys.exit(1)
print("PANEL_ACCEPT_PASS")
PYEOF
