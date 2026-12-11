#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-oot-module-build.sh (#137).
# Verifies M == O rejection, `source -> .` self-link rejection, repo-path
# rejection, and dry-run/build behavior using a fake make binary so every guard
# fails loudly if removed.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(cd -- "${SCRIPT_DIR}/../.." && pwd)
TARGET="${SCRIPT_DIR}/p3s-oot-module-build.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-oot-build.XXXXXX)
cleanup() {
	rm -rf "${TMPDIR_ROOT}"
}
trap cleanup EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & CLI usage guards.
[ -x "${TARGET}" ] || fail "p3s-oot-module-build.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" >/dev/null 2>&1; then
	fail "expected missing <module-src-dir> to exit non-zero"
fi
if "${TARGET}" --unknown-flag /tmp/x >/dev/null 2>&1; then
	fail "expected unknown flag to exit non-zero"
fi
if "${TARGET}" --jobs 0 "${REPO_DIR}/p3s-rescue/modules/p3s_calliope_spike" >/dev/null 2>&1; then
	fail "expected --jobs 0 to exit non-zero"
fi
if "${TARGET}" "${REPO_DIR}/p3s-rescue/modules/p3s_calliope_spike" install >/dev/null 2>&1; then
	fail "expected unsupported target 'install' to exit non-zero"
fi
ok "executable, bash -n, and CLI argument guards pass"

# Prepare fake make + isolated fake ksrc/kbuild/module trees.
FAKE_KSRC="${TMPDIR_ROOT}/ksrc"
FAKE_O="${TMPDIR_ROOT}/kbuild-out"
FAKE_M="${TMPDIR_ROOT}/mod-out"
FAKE_MOD_SRC="${TMPDIR_ROOT}/mod-src"
mkdir -p "${FAKE_KSRC}" "${FAKE_O}" "${FAKE_MOD_SRC}"
printf 'all:\n\t@true\n' > "${FAKE_KSRC}/Makefile"
printf 'obj-m += dummy_probe.o\n' > "${FAKE_MOD_SRC}/Makefile"
printf 'int dummy_probe_val(void) { return 0; }\n' > "${FAKE_MOD_SRC}/dummy_probe.c"
printf '#define DUMMY_PROBE 1\n' > "${FAKE_MOD_SRC}/dummy_probe.h"

MAKE_CALLED="${TMPDIR_ROOT}/make_called"
MAKE_LOG="${TMPDIR_ROOT}/make_args.log"
FAKE_MAKE="${TMPDIR_ROOT}/fake-make"
cat > "${FAKE_MAKE}" <<EOF
#!/bin/bash
touch "${MAKE_CALLED}"
printf '%s\n' "\$*" > "${MAKE_LOG}"
exit 0
EOF
chmod +x "${FAKE_MAKE}"

expect_guard_rejects() {
	local name="$1"
	local pat="$2"
	shift 2
	local out rc
	rm -f "${MAKE_CALLED}"
	set +e
	out=$(P3S_OOT_MAKE_CMD="${FAKE_MAKE}" "${TARGET}" --ksrc "${FAKE_KSRC}" "$@" 2>&1)
	rc=$?
	set -e
	if [ "${rc}" -eq 0 ]; then
		fail "${name}: expected non-zero exit when guard fires, got rc=0 (${out})"
	fi
	if [ -e "${MAKE_CALLED}" ]; then
		fail "${name}: guard did not stop execution before spawning make"
	fi
	if ! grep -qiE "${pat}" <<< "${out}"; then
		fail "${name}: unexpected error output: ${out}"
	fi
	ok "${name}"
}

# 2. M == O rejection (both direct equality, symlink alias, and nested overlap).
expect_guard_rejects "M == O exact match rejected before make" \
	"must not equal or overlap" \
	-O "${FAKE_O}" -M "${FAKE_O}" "${FAKE_MOD_SRC}" modules

ln -s "${FAKE_O}" "${TMPDIR_ROOT}/alias-o"
expect_guard_rejects "M == O via symlink alias rejected before make" \
	"must not equal or overlap" \
	-O "${FAKE_O}" -M "${TMPDIR_ROOT}/alias-o" "${FAKE_MOD_SRC}" clean modules

expect_guard_rejects "M nested inside O rejected before make" \
	"must not equal or overlap" \
	-O "${FAKE_O}" -M "${FAKE_O}/submod" "${FAKE_MOD_SRC}"

# 3. `source -> .` self-referential symlink rejection (in M and in module-src).
POISON_M="${TMPDIR_ROOT}/poison-m"
mkdir -p "${POISON_M}"
ln -s . "${POISON_M}/source"
expect_guard_rejects "self-link source -> . in M rejected before make" \
	"self-referential symlink" \
	-O "${FAKE_O}" -M "${POISON_M}" "${FAKE_MOD_SRC}"

POISON_SRC="${TMPDIR_ROOT}/poison-src"
mkdir -p "${POISON_SRC}"
cp "${FAKE_MOD_SRC}/Makefile" "${FAKE_MOD_SRC}/dummy_probe.c" "${POISON_SRC}/"
ln -s . "${POISON_SRC}/source"
expect_guard_rejects "self-link source -> . in module-src rejected before make" \
	"self-referential symlink" \
	-O "${FAKE_O}" -M "${FAKE_M}" "${POISON_SRC}"

# Poisoned Kbuild-generated wrapper Makefile in M must also be rejected.
GENMK_M="${TMPDIR_ROOT}/genmk-m"
mkdir -p "${GENMK_M}"
printf 'export KBUILD_OUTPUT = %s\nexport KBUILD_EXTMOD_OUTPUT = %s\n' "${FAKE_O}" "${GENMK_M}" > "${GENMK_M}/Makefile"
expect_guard_rejects "generated Kbuild wrapper Makefile in M rejected before make" \
	"Kbuild-generated wrapper" \
	-O "${FAKE_O}" -M "${GENMK_M}" "${FAKE_MOD_SRC}"

# 4. Repo-working-tree path rejection (for both M and O, using real repo tree).
expect_guard_rejects "M inside repo working tree rejected before make" \
	"outside repository working tree" \
	-O "${FAKE_O}" -M "${REPO_DIR}/p3s-rescue/modules/p3s_calliope_spike" \
	"${REPO_DIR}/p3s-rescue/modules/p3s_calliope_spike"

expect_guard_rejects "O inside repo working tree rejected before make" \
	"outside repository working tree" \
	-O "${REPO_DIR}/tmp-bad-kbuild" -M "${FAKE_M}" "${FAKE_MOD_SRC}"

expect_guard_rejects "M equal to external --ksrc rejected before make" \
	"outside kernel source tree" \
	-O "${FAKE_O}" -M "${FAKE_KSRC}" "${FAKE_MOD_SRC}"

# 5. Dry-run correctness: runs guards, does not spawn make or create M, prints exact make command.
rm -f "${MAKE_CALLED}"
DRY_M="${TMPDIR_ROOT}/dry-m"
DRY_OUT=$(P3S_OOT_MAKE_CMD="${FAKE_MAKE}" "${TARGET}" --dry-run --ksrc "${FAKE_KSRC}" \
	-O "${FAKE_O}" -M "${DRY_M}" -j 4 "${REPO_DIR}/p3s-rescue/modules/p3s_calliope_spike" clean modules)
[ ! -e "${MAKE_CALLED}" ] || fail "dry-run unexpectedly spawned make"
[ ! -e "${DRY_M}" ] || fail "dry-run unexpectedly created M dir"
grep -q '^OOT_MAKE_CMD: ' <<< "${DRY_OUT}" || fail "missing OOT_MAKE_CMD line: ${DRY_OUT}"
grep -q "O=${FAKE_O}" <<< "${DRY_OUT}" || fail "dry-run output missing O=: ${DRY_OUT}"
grep -q "M=${DRY_M}" <<< "${DRY_OUT}" || fail "dry-run output missing M=: ${DRY_OUT}"
grep -q -- "-C ${FAKE_KSRC} ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-" <<< "${DRY_OUT}" || fail "dry-run missing arch/cross/ksrc: ${DRY_OUT}"
grep -q -- "-j4 clean modules" <<< "${DRY_OUT}" || fail "dry-run missing targets '-j4 clean modules': ${DRY_OUT}"
grep -q '^DRY_RUN_OK ' <<< "${DRY_OUT}" || fail "missing DRY_RUN_OK line: ${DRY_OUT}"
ok "dry-run prints exact make command without side effects"

# 6. Normal build flow stages sources without `source` symlink and spawns make with distinct O and M.
rm -f "${MAKE_CALLED}" "${MAKE_LOG}"
STAGE_M="${TMPDIR_ROOT}/stage-m"
BUILD_OUT=$(P3S_OOT_MAKE_CMD="${FAKE_MAKE}" "${TARGET}" --ksrc "${FAKE_KSRC}" \
	-O "${FAKE_O}" -M "${STAGE_M}" "${REPO_DIR}/p3s-rescue/modules/p3s_calliope_spike" clean modules)
[ -e "${MAKE_CALLED}" ] || fail "expected build to invoke make"
[ -f "${STAGE_M}/Makefile" ] || fail "staged Makefile missing"
[ -f "${STAGE_M}/p3s_calliope_spike.c" ] || fail "staged C source missing"
[ -f "${STAGE_M}/p3s_calliope_gate.h" ] || fail "staged header missing"
[ ! -e "${STAGE_M}/source" ] && [ ! -L "${STAGE_M}/source" ] || fail "staged M unexpectedly contains source entry"
grep -q "O=${FAKE_O}" "${MAKE_LOG}" || fail "invoked make missing O="
grep -q "M=${STAGE_M}" "${MAKE_LOG}" || fail "invoked make missing M="
grep -q '^OOT_BUILD_OK ' <<< "${BUILD_OUT}" || fail "missing OOT_BUILD_OK: ${BUILD_OUT}"
ok "guarded staging and make invocation succeed without source symlink"
echo "ALL_TESTS_PASSED (${PASS})"
