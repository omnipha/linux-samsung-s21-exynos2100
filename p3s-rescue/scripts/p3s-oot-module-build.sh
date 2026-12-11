#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# p3s-oot-module-build.sh — Guarded out-of-tree kernel module build entry point (#137).
#
# Prevents infinite Makefile.build recursion caused by passing M == O,
# overlapping O/M directory trees, self-referential `source -> .` symlinks,
# or building/writing output files inside the kernel git working tree.
#
# Usage:
#   p3s-rescue/scripts/p3s-oot-module-build.sh [OPTIONS] <module-src-dir> [clean|modules ...]
#
# Options:
#   -M, --mod-out DIR       Module output/staging dir M (distinct from O, outside repo)
#   -O, --kbuild DIR        Kernel build output dir O (distinct from M, outside repo)
#       --mod-dir DIR       Alternative flag for <module-src-dir>
#       --ksrc DIR          Kernel source tree root (default: repo root)
#   -j, --jobs N            Parallel make jobs (default: 4)
#       --arch ARCH         Target ARCH (default: arm64)
#       --cross-compile P   CROSS_COMPILE prefix (default: aarch64-linux-gnu-)
#       --clean             Run 'clean' target
#       --modules           Run 'modules' target (default if no target given)
#       --dry-run           Verify guards & print exact make command without running make
#   -h, --help              Show this help
#
# Exit codes:
#   0 = build succeeded (or DRY_RUN_OK)
#   1 = guard violation (M==O, overlap, source self-link, repo-tree path) or make failure
#   2 = invalid CLI usage

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(cd -- "${SCRIPT_DIR}/../.." && pwd)

KSRC_DIR="${P3S_OOT_KSRC_DIR:-${REPO_DIR}}"
DEFAULT_O="/tmp/p3s-oot-kbuild"
if [ -d "/tmp/p3s-kbuild-v90" ]; then
	DEFAULT_O="/tmp/p3s-kbuild-v90"
fi
KBUILD_OUT="${P3S_OOT_KBUILD_DIR:-${DEFAULT_O}}"
MOD_SRC_DIR=""
MOD_OUT_DIR="${P3S_OOT_MOD_DIR:-}"
JOBS="${P3S_OOT_JOBS:-4}"
ARCH_VAL="${ARCH:-arm64}"
CROSS_VAL="${CROSS_COMPILE:-aarch64-linux-gnu-}"
MAKE_BIN="${P3S_OOT_MAKE_CMD:-make}"
DRY_RUN=0
TARGETS=()

usage() {
	sed -n '2,30p' "$0"
}

require_arg() {
	if [ "$1" -lt 2 ]; then
		echo "ERROR: missing value for $2" >&2
		exit 2
	fi
}

add_target() {
	local t="$1"
	case "${t}" in
	clean|modules)
		TARGETS+=("${t}")
		;;
	*)
		echo "ERROR: unsupported target '${t}' (allowed: clean, modules)" >&2
		exit 2
		;;
	esac
}

while [ $# -gt 0 ]; do
	case "$1" in
	-M|--mod-out)       require_arg $# "$1"; MOD_OUT_DIR="$2"; shift 2 ;;
	-O|--kbuild)        require_arg $# "$1"; KBUILD_OUT="$2"; shift 2 ;;
	--mod-dir|--module-dir)
		require_arg $# "$1"; MOD_SRC_DIR="$2"; shift 2 ;;
	--ksrc)             require_arg $# "$1"; KSRC_DIR="$2"; shift 2 ;;
	-j|--jobs)          require_arg $# "$1"; JOBS="$2"; shift 2 ;;
	--arch)             require_arg $# "$1"; ARCH_VAL="$2"; shift 2 ;;
	--cross-compile)    require_arg $# "$1"; CROSS_VAL="$2"; shift 2 ;;
	--clean)            add_target "clean"; shift ;;
	--modules)          add_target "modules"; shift ;;
	--dry-run)          DRY_RUN=1; shift ;;
	-h|--help)          usage; exit 0 ;;
	--)                 shift; break ;;
	-*)                 echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	*)
		if [ -z "${MOD_SRC_DIR}" ]; then
			MOD_SRC_DIR="$1"
		else
			add_target "$1"
		fi
		shift
		;;
	esac
done

while [ $# -gt 0 ]; do
	if [ -z "${MOD_SRC_DIR}" ]; then
		MOD_SRC_DIR="$1"
	else
		add_target "$1"
	fi
	shift
done

if [ -z "${MOD_SRC_DIR}" ]; then
	echo "ERROR: missing <module-src-dir>" >&2
	exit 2
fi

case "${JOBS}" in
''|*[!0-9]*|0)
	echo "ERROR: invalid --jobs value: ${JOBS}" >&2
	exit 2
	;;
esac

if [ "${#TARGETS[@]}" -eq 0 ]; then
	TARGETS=("modules")
fi

# Resolve canonical paths without requiring target output directories to exist yet.
REPO_REAL=$(realpath -m "${REPO_DIR}")
KSRC_REAL=$(realpath -m "${KSRC_DIR}")
MOD_SRC_REAL=$(realpath -m "${MOD_SRC_DIR}")
O_REAL=$(realpath -m "${KBUILD_OUT}")

if [ -z "${MOD_OUT_DIR}" ]; then
	MOD_BASENAME=$(basename -- "${MOD_SRC_REAL}")
	MOD_OUT_DIR="/tmp/p3s-oot-mod-${MOD_BASENAME}"
fi
M_REAL=$(realpath -m "${MOD_OUT_DIR}")

is_same_or_subpath() {
	local cand="$1"
	local base="$2"
	[ "${cand}" = "${base}" ] || [[ "${cand}" == "${base}/"* ]]
}

check_no_source_selflink() {
	local dir="$1"
	local label="$2"
	local link_path="${dir}/source"
	local raw_target resolved_target

	if [ -L "${link_path}" ]; then
		raw_target=$(readlink "${link_path}" || true)
		resolved_target=$(realpath -m "${link_path}" || true)
		if [ "${raw_target}" = "." ] || [ "${raw_target}" = "./" ] || [ "${resolved_target}" = "${dir}" ]; then
			echo "ERROR: self-referential symlink '${link_path} -> ${raw_target}' in ${label} causes infinite Kbuild recursion" >&2
			exit 1
		fi
		if [ "${label}" = "module-output" ] || [ "${label}" = "module-source" ]; then
			echo "ERROR: unexpected 'source -> ${raw_target}' symlink inside ${label} dir '${dir}'" >&2
			exit 1
		fi
	elif [ -e "${link_path}" ] && { [ "${label}" = "module-output" ] || [ "${label}" = "module-source" ]; }; then
		echo "ERROR: unexpected 'source' entry inside ${label} dir '${dir}'" >&2
		exit 1
	fi
}

check_no_generated_kbuild_makefile() {
	local dir="$1"
	local label="$2"
	if [ -f "${dir}/Makefile" ] && grep -qE '^[[:space:]]*export[[:space:]]+KBUILD_(OUTPUT|EXTMOD_OUTPUT)[[:space:]]*=' "${dir}/Makefile"; then
		echo "ERROR: ${label} '${dir}/Makefile' is a Kbuild-generated wrapper (KBUILD_OUTPUT/KBUILD_EXTMOD_OUTPUT), not an external module Makefile" >&2
		exit 1
	fi
}

# 1. Validate kernel source tree and module source dir exist.
if [ ! -d "${KSRC_REAL}" ] || [ ! -f "${KSRC_REAL}/Makefile" ]; then
	echo "ERROR: kernel source tree invalid or missing Makefile: ${KSRC_REAL}" >&2
	exit 1
fi
if [ ! -d "${MOD_SRC_REAL}" ]; then
	echo "ERROR: module source dir does not exist: ${MOD_SRC_REAL}" >&2
	exit 1
fi
if [ ! -f "${MOD_SRC_REAL}/Makefile" ] && [ ! -f "${MOD_SRC_REAL}/Kbuild" ]; then
	echo "ERROR: module source dir lacks Makefile or Kbuild: ${MOD_SRC_REAL}" >&2
	exit 1
fi

# 2. Reject O or M inside the git repository working tree (or kernel source tree).
if is_same_or_subpath "${O_REAL}" "${REPO_REAL}"; then
	echo "ERROR: kernel output dir O (${O_REAL}) must be outside repository working tree (${REPO_REAL})" >&2
	exit 1
fi
if is_same_or_subpath "${M_REAL}" "${REPO_REAL}"; then
	echo "ERROR: module output dir M (${M_REAL}) must be outside repository working tree (${REPO_REAL})" >&2
	exit 1
fi
if is_same_or_subpath "${O_REAL}" "${KSRC_REAL}" || is_same_or_subpath "${M_REAL}" "${KSRC_REAL}"; then
	echo "ERROR: output dirs O (${O_REAL}) and M (${M_REAL}) must be outside kernel source tree (${KSRC_REAL})" >&2
	exit 1
fi

# 3. Reject M == O or overlapping O / M trees before touching directories or spawning make.
if is_same_or_subpath "${M_REAL}" "${O_REAL}" || is_same_or_subpath "${O_REAL}" "${M_REAL}"; then
	echo "ERROR: module output dir M (${M_REAL}) must not equal or overlap kernel output dir O (${O_REAL})" >&2
	exit 1
fi

# 4. Reject self-referential `source -> .` symlinks and poisoned generated Makefiles.
check_no_source_selflink "${MOD_SRC_REAL}" "module-source"
check_no_source_selflink "${M_REAL}" "module-output"
check_no_source_selflink "${O_REAL}" "kernel-output"
check_no_generated_kbuild_makefile "${MOD_SRC_REAL}" "module-source"
check_no_generated_kbuild_makefile "${M_REAL}" "module-output"

MAKE_CMD=(
	"${MAKE_BIN}"
	-C "${KSRC_REAL}"
	"ARCH=${ARCH_VAL}"
	"CROSS_COMPILE=${CROSS_VAL}"
	"O=${O_REAL}"
	"M=${M_REAL}"
	"-j${JOBS}"
	"${TARGETS[@]}"
)

stage_module_sources() {
	local src="$1"
	local dst="$2"
	local rel dst_path

	mkdir -p "${dst}"
	if [ "${src}" = "${dst}" ]; then
		return 0
	fi

	while IFS= read -r -d '' rel; do
		rel="${rel#./}"
		[ "${rel}" != "source" ] || continue
		dst_path="${dst}/${rel}"
		mkdir -p "$(dirname -- "${dst_path}")"
		cp -f -- "${src}/${rel}" "${dst_path}"
	done < <(
		cd "${src}" &&
		find . -maxdepth 3 -type f \( -name '*.c' -o -name '*.h' -o -name '*.S' -o -name 'Makefile' -o -name 'Kbuild' \) -print0
	)

	# Post-stage invariant: M must never acquire a `source` symlink.
	if [ -e "${dst}/source" ] || [ -L "${dst}/source" ]; then
		echo "ERROR: unexpected 'source' entry appeared in staged module dir ${dst}" >&2
		exit 1
	fi
}

printf 'OOT_MAKE_CMD:'
printf ' %q' "${MAKE_CMD[@]}"
printf '\n'

if [ "${DRY_RUN}" -eq 1 ]; then
	echo "DRY_RUN_OK ksrc=${KSRC_REAL} mod_src=${MOD_SRC_REAL} O=${O_REAL} M=${M_REAL} targets=${TARGETS[*]}"
	exit 0
fi

stage_module_sources "${MOD_SRC_REAL}" "${M_REAL}"
echo "OOT_BUILD_START O=${O_REAL} M=${M_REAL} targets=${TARGETS[*]}"
"${MAKE_CMD[@]}"
echo "OOT_BUILD_OK O=${O_REAL} M=${M_REAL} targets=${TARGETS[*]}"
