#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s_check_sound_tree() in p3s-rescue/scripts/verify.sh (#60).
# Uses isolated temporary git repositories; never modifies the main worktree.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
VERIFY_SCRIPT="${SCRIPT_DIR}/verify.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-verify-sound.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -x "${VERIFY_SCRIPT}" ] || fail "verify.sh is not executable"
bash -n "${VERIFY_SCRIPT}"

P3S_VERIFY_SOURCE_ONLY=1 source "${VERIFY_SCRIPT}"
declare -F p3s_check_sound_tree >/dev/null || fail "p3s_check_sound_tree not exported by verify.sh"

make_fixture_repo() {
	local name="$1"
	local repo="${TMPDIR_ROOT}/${name}"
	mkdir -p "${repo}/sound/soc/samsung" "${repo}/docs"
	printf 'menu "Samsung"\nendmenu\n' > "${repo}/sound/soc/samsung/Kconfig"
	printf 'obj-y += p3s_cs35l40.o\n' > "${repo}/sound/soc/samsung/Makefile"
	printf '/* p3s_cs35l40 */\n' > "${repo}/sound/soc/samsung/p3s_cs35l40.c"
	printf 'docs\n' > "${repo}/docs/note.md"

	git -C "${repo}" init -q -b main
	git -C "${repo}" config user.name "Test"
	git -C "${repo}" config user.email "test@example.invalid"
	git -C "${repo}" add .
	git -C "${repo}" commit -q -m "approved baseline"
	echo "${repo}"
}

# 1. Exact approved source passes
R_OK=$(make_fixture_repo "exact-approved")
REF_COMMIT=$(git -C "${R_OK}" rev-parse HEAD)
REF_TREE=$(git -C "${R_OK}" rev-parse "${REF_COMMIT}:sound")
p3s_check_sound_tree "${R_OK}" "${REF_COMMIT}" "${REF_TREE}"
ok "exact approved sound/ tree passes guard"

# 2. Unrelated changes outside sound/ (unstaged, staged, untracked) do not fail
printf 'updated doc\n' >> "${R_OK}/docs/note.md"
git -C "${R_OK}" add docs/note.md
printf 'more doc\n' >> "${R_OK}/docs/note.md"
printf 'untracked outside sound\n' > "${R_OK}/docs/extra.txt"
p3s_check_sound_tree "${R_OK}" "${REF_COMMIT}" "${REF_TREE}"
ok "unrelated unstaged/staged/untracked changes outside sound/ do not cause failure"

# 3. Unexpected unstaged change to an existing sound/ file fails
R_UNSTAGED=$(make_fixture_repo "unstaged-edit")
REF_U=$(git -C "${R_UNSTAGED}" rev-parse HEAD)
TREE_U=$(git -C "${R_UNSTAGED}" rev-parse "${REF_U}:sound")
printf '/* unauthorized edit */\n' >> "${R_UNSTAGED}/sound/soc/samsung/p3s_cs35l40.c"
if p3s_check_sound_tree "${R_UNSTAGED}" "${REF_U}" "${TREE_U}" 2>/dev/null; then
	fail "expected unstaged sound/ edit to fail"
fi
ok "unexpected unstaged edit in sound/ fails closed"

# 4. Staged change in sound/ fails (even when working tree file is reverted back!)
R_STAGED=$(make_fixture_repo "staged-edit")
REF_S=$(git -C "${R_STAGED}" rev-parse HEAD)
TREE_S=$(git -C "${R_STAGED}" rev-parse "${REF_S}:sound")
cp "${R_STAGED}/sound/soc/samsung/Makefile" "${TMPDIR_ROOT}/orig-makefile"
printf 'obj-y += evil.o\n' >> "${R_STAGED}/sound/soc/samsung/Makefile"
git -C "${R_STAGED}" add sound/soc/samsung/Makefile
cp "${TMPDIR_ROOT}/orig-makefile" "${R_STAGED}/sound/soc/samsung/Makefile"
if p3s_check_sound_tree "${R_STAGED}" "${REF_S}" "${TREE_S}" 2>/dev/null; then
	fail "expected staged sound/ change (index-only delta) to fail"
fi
ok "staged change in sound/ fails closed even when working tree matches baseline"

# 5. New untracked file under sound/ fails
R_UNTRACKED=$(make_fixture_repo "untracked-file")
REF_T=$(git -C "${R_UNTRACKED}" rev-parse HEAD)
TREE_T=$(git -C "${R_UNTRACKED}" rev-parse "${REF_T}:sound")
printf '/* unapproved file */\n' > "${R_UNTRACKED}/sound/soc/samsung/unapproved.c"
if p3s_check_sound_tree "${R_UNTRACKED}" "${REF_T}" "${TREE_T}" 2>/dev/null; then
	fail "expected untracked file under sound/ to fail"
fi
ok "new untracked file under sound/ fails closed"

# 6. Unavailable reference commit and mismatched tree hash fail
if p3s_check_sound_tree "${R_OK}" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "${REF_TREE}" 2>/dev/null; then
	fail "expected missing reference commit to fail"
fi
if p3s_check_sound_tree "${R_OK}" "${REF_COMMIT}" "0000000000000000000000000000000000000000" 2>/dev/null; then
	fail "expected mismatched expected tree hash to fail"
fi
if p3s_check_sound_tree "${TMPDIR_ROOT}/nonexistent-dir" "${REF_COMMIT}" "${REF_TREE}" 2>/dev/null; then
	fail "expected nonexistent repo dir to fail"
fi
ok "unavailable reference commit, tree mismatch, and invalid repo fail closed"

echo "ALL_TESTS_PASSED (${PASS})"
