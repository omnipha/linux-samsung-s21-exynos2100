#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only fake-repo and fake-builder regression tests for
# p3s-rescue/scripts/build-omnipha-debs.sh (#70).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/build-omnipha-debs.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-build-debs.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok()   { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & CLI guards
[ -x "${TARGET}" ] || fail "build-omnipha-debs.sh is not executable"
bash -n "${TARGET}"
grep -q 'omnipha-chroot' "${TARGET}" || fail "missing chroot build recipe documentation"
grep -q 'pkg.keel.embedwlroots' "${TARGET}" || fail "missing keel build profiles in header/recipe"
grep -q 'pkg.deck.unlocked' "${TARGET}" || fail "missing deck build profiles in header/recipe"
grep -q 'pkg.rudder.nouim' "${TARGET}" || fail "missing rudder build profiles in header/recipe"
if "${TARGET}" --unknown-arg >/dev/null 2>&1; then
	fail "expected unknown flag to exit non-zero"
fi
ok "executable, bash -n, header documentation, and CLI guards pass"

# Helper script to build real minimal valid .deb archives via dpkg-deb (with 0755 DEBIAN perms)
cat > "${TMPDIR_ROOT}/make_fake_deb.py" <<'PYEOF'
import os, pathlib, subprocess, sys, tempfile
comp, ver, out_dir = sys.argv[1], sys.argv[2], sys.argv[3]
specs = {
    "deck": [("deck", "arm64"), ("deck-common", "all"), ("deck-mobile-tweaks", "all"), ("deck-plugins", "arm64")],
    "keel": [("keel", "arm64")],
    "rudder": [("rudder", "arm64"), ("rudder-common", "all")],
}[comp]
for pkg, arch in specs:
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        os.chmod(root, 0o755)
        deb_meta = root / "DEBIAN"
        deb_meta.mkdir(mode=0o755)
        os.chmod(deb_meta, 0o755)
        doc_dir = root / "usr/share/doc" / pkg
        doc_dir.mkdir(parents=True, mode=0o755)
        (doc_dir / "README").write_text(f"{pkg} {ver}\n")
        (deb_meta / "control").write_text(
            f"Package: {pkg}\nVersion: {ver}\nArchitecture: {arch}\nMaintainer: Test <test@omnipha.invalid>\nDescription: Fake {pkg} test package\n"
        )
        subprocess.run(["dpkg-deb", "--build", "--root-owner-group", str(root), f"{out_dir}/{pkg}_{ver}_{arch}.deb"],
                       check=True, stdout=subprocess.DEVNULL)
PYEOF

make_pkg_debs() {
	python3 "${TMPDIR_ROOT}/make_fake_deb.py" "$1" "$2" "$3"
}

# Setup 3 fake bare origin repos + working clones with initial changelog bumps
REPOS_ROOT="${TMPDIR_ROOT}/repos"
DEBS_ROOT="${TMPDIR_ROOT}/debs-root"
mkdir -p "${REPOS_ROOT}" "${DEBS_ROOT}/omnipha-debs-v10"

init_repo() {
	local comp="$1" ver="$2"
	local bare="${REPOS_ROOT}/${comp}.git"
	local clone="${REPOS_ROOT}/${comp}"
	local work="${TMPDIR_ROOT}/seed-${comp}"
	git init --bare -q -b main "${bare}"
	git clone -q "${bare}" "${work}"
	git -C "${work}" config user.name "Test"
	git -C "${work}" config user.email "test@omnipha.invalid"
	mkdir -p "${work}/debian" "${work}/src"
	echo "/* ${comp} */" > "${work}/src/main.c"
	cat > "${work}/debian/changelog" <<EOF
${comp} (${ver}) trixie; urgency=medium

  * Initial ${ver}

 -- Test <test@omnipha.invalid>  Wed, 09 Dec 2026 18:00:00 +0100
EOF
	if [ "${comp}" = "deck" ]; then
		python3 - "${work}/debian/changelog" <<'PYEOF'
import sys
p = sys.argv[1]
extra = []
for i in range(1500):
    extra.append(f"\nphosh (0.40.{i}) experimental; urgency=medium\n\n  * Historical entry padding pipe buffer check {i:04d} abcdefghijklmnopqrstuvwxyz\n\n -- Maint <m@example.org>  Mon, 01 Jan 2024 00:00:00 +0000\n")
with open(p, "a") as f:
    f.writelines(extra)
PYEOF
	fi
	git -C "${work}" add .
	git -C "${work}" commit -q -m "initial ${ver}"
	git -C "${work}" push -q -u origin main
	git clone -q "${bare}" "${clone}"
	make_pkg_debs "${comp}" "${ver}" "${DEBS_ROOT}/omnipha-debs-v10"
}

init_repo deck 0.59.0-1omnipha3
init_repo keel 0.59.0-1omnipha6
init_repo rudder 0.59.0-1omnipha2
(cd "${DEBS_ROOT}/omnipha-debs-v10" && sha256sum *.deb > SHA256SUMS)

push_change() {
	local comp="$1" rel_file="$2" content="$3" msg="$4"
	local work="${TMPDIR_ROOT}/seed-${comp}"
	printf '%s\n' "${content}" > "${work}/${rel_file}"
	git -C "${work}" add "${rel_file}"
	git -C "${work}" commit -q -m "${msg}"
	git -C "${work}" push -q origin main
}

FAKE_BUILDER="${TMPDIR_ROOT}/fake-build-comp"
BUILD_CALLS_LOG="${TMPDIR_ROOT}/build-calls.log"
cat > "${FAKE_BUILDER}" <<EOF
#!/bin/bash
set -euo pipefail
comp="\$1" ver="\$2" repo="\$3" dst_out="\$4" next_n="\$5"
echo "\${comp}|\${ver}|\${next_n}" >> "${BUILD_CALLS_LOG}"
python3 "${TMPDIR_ROOT}/make_fake_deb.py" "\${comp}" "\${ver}" "\${dst_out}"
EOF
chmod +x "${FAKE_BUILDER}"

run_script() {
	P3S_DECK_REPO="${REPOS_ROOT}/deck" \
	P3S_KEEL_REPO="${REPOS_ROOT}/keel" \
	P3S_RUDDER_REPO="${REPOS_ROOT}/rudder" \
	P3S_BUILD_COMPONENT_CMD="${FAKE_BUILDER}" \
	"${TARGET}" --debs-root "${DEBS_ROOT}" "$@"
}

# 2. Legacy v10 without SOURCES.txt matching all 3 repos -> UP_TO_DATE (exit 0 in both modes)
: > "${BUILD_CALLS_LOG}"
CHK_UP=$(run_script --check-only)
grep -q '^UP_TO_DATE ' <<< "${CHK_UP}" || fail "expected UP_TO_DATE in check-only: ${CHK_UP}"
BUILD_UP=$(run_script)
grep -q '^UP_TO_DATE ' <<< "${BUILD_UP}" || fail "expected UP_TO_DATE in build mode: ${BUILD_UP}"
[ ! -s "${BUILD_CALLS_LOG}" ] || fail "unexpected builder call when UP_TO_DATE"
[ ! -e "${DEBS_ROOT}/omnipha-debs-v11" ] || fail "unexpected v11 dir created when UP_TO_DATE"
ok "up-to-date legacy v10 (no SOURCES.txt) prints UP_TO_DATE and exits 0 without building"

# 3. Un-bumped commit on keel origin/main -> --check-only exits 10 + NEEDS_REVISION_BUMP; normal mode exits non-zero + refuses changelog/push
push_change keel src/main.c "/* PR #16 change without changelog bump */" "fix: unbumped output tweak"
KEEL_OLD_CL=$(cat "${REPOS_ROOT}/keel/debian/changelog")
set +e
CHK_BUMP=$(run_script --check-only 2>&1)
CHK_RC=$?
set -e
[ "${CHK_RC}" -eq 10 ] || fail "expected exit 10 on --check-only NEEDS_REVISION_BUMP, got ${CHK_RC}: ${CHK_BUMP}"
grep -q 'NEEDS_REVISION_BUMP keel:' <<< "${CHK_BUMP}" || fail "missing NEEDS_REVISION_BUMP in --check-only: ${CHK_BUMP}"

set +e
BUILD_BUMP=$(run_script 2>&1)
BUILD_BUMP_RC=$?
set -e
[ "${BUILD_BUMP_RC}" -ne 0 ] || fail "expected non-zero exit when NEEDS_REVISION_BUMP in build mode"
grep -q 'NEEDS_REVISION_BUMP keel:' <<< "${BUILD_BUMP}" || fail "missing NEEDS_REVISION_BUMP in build mode: ${BUILD_BUMP}"
[ ! -e "${DEBS_ROOT}/omnipha-debs-v11" ] || fail "must not create v11 without changelog bump"
[ "$(cat "${REPOS_ROOT}/keel/debian/changelog")" = "${KEEL_OLD_CL}" ] || fail "script must not modify debian/changelog"
ok "un-bumped origin/main prints NEEDS_REVISION_BUMP cleanly (check-only=10, build=non-zero, repos untouched)"

# 4. Bump debian/changelog on keel (0.59.0-1omnipha7) -> check-only=10; build creates v11, reuses deck/rudder, writes SOURCES.txt + Packages.gz + SHA256SUMS
TMP_CL="${TMPDIR_ROOT}/keel-new-changelog"
{
	cat <<'EOF'
keel (0.59.0-1omnipha7) trixie; urgency=medium

  * Rebuild with PR #16 change

 -- Test <test@omnipha.invalid>  Wed, 09 Dec 2026 19:40:00 +0100

EOF
	cat "${TMPDIR_ROOT}/seed-keel/debian/changelog"
} > "${TMP_CL}"
push_change keel debian/changelog "$(cat "${TMP_CL}")" "debian: bump to 0.59.0-1omnipha7"

set +e
CHK_UPD=$(run_script --check-only 2>&1)
CHK_UPD_RC=$?
set -e
[ "${CHK_UPD_RC}" -eq 10 ] || fail "expected exit 10 on check-only UPDATE_NEEDED, got ${CHK_UPD_RC}: ${CHK_UPD}"
grep -q 'UPDATE_NEEDED next=.*omnipha-debs-v11' <<< "${CHK_UPD}" || fail "missing UPDATE_NEEDED: ${CHK_UPD}"
[ ! -e "${DEBS_ROOT}/omnipha-debs-v11" ] || fail "--check-only must not build"

: > "${BUILD_CALLS_LOG}"
BUILD_V11=$(run_script)
grep -q "^BUILD_READY ${DEBS_ROOT}/omnipha-debs-v11$" <<< "${BUILD_V11}" || fail "missing BUILD_READY v11: ${BUILD_V11}"
[ "$(wc -l < "${BUILD_CALLS_LOG}")" -eq 1 ] || fail "expected only keel rebuilt, got: $(cat "${BUILD_CALLS_LOG}")"
grep -qxF "keel|0.59.0-1omnipha7|11" "${BUILD_CALLS_LOG}" || fail "unexpected builder call: $(cat "${BUILD_CALLS_LOG}")"
[ -s "${DEBS_ROOT}/omnipha-debs-v11/SHA256SUMS" ] && [ -s "${DEBS_ROOT}/omnipha-debs-v11/Packages.gz" ] && [ -s "${DEBS_ROOT}/omnipha-debs-v11/SOURCES.txt" ] \
	|| fail "missing SHA256SUMS/Packages.gz/SOURCES.txt in v11"
(cd "${DEBS_ROOT}/omnipha-debs-v11" && sha256sum -c SHA256SUMS >/dev/null) || fail "v11 SHA256SUMS failed"
# Confirm the 6 unchanged deck/rudder packages stayed byte-identical to v10
grep -v '^[^ ]*  keel_' "${DEBS_ROOT}/omnipha-debs-v10/SHA256SUMS" | (cd "${DEBS_ROOT}/omnipha-debs-v11" && sha256sum -c - >/dev/null) \
	|| fail "unchanged deck/rudder packages in v11 differ from v10"
KEEL_NEW_SHA=$(git -C "${REPOS_ROOT}/keel" rev-parse origin/main)
grep -qxF "keel_sha=${KEEL_NEW_SHA}" "${DEBS_ROOT}/omnipha-debs-v11/SOURCES.txt" || fail "SOURCES.txt missing keel_sha"
grep -qxF "keel_version=0.59.0-1omnipha7" "${DEBS_ROOT}/omnipha-debs-v11/SOURCES.txt" || fail "SOURCES.txt missing keel_version"
ok "changelog-bumped keel builds v11, reuses unchanged deck/rudder, and writes SOURCES.txt + SHA256SUMS + Packages.gz"

# 5. Re-run with v11/SOURCES.txt present -> UP_TO_DATE; then un-bumped deck commit triggers NEEDS_REVISION_BUMP via SHA mismatch
: > "${BUILD_CALLS_LOG}"
AFTER_UP=$(run_script)
grep -q '^UP_TO_DATE dir=.*omnipha-debs-v11$' <<< "${AFTER_UP}" || fail "expected UP_TO_DATE on v11: ${AFTER_UP}"
[ ! -s "${BUILD_CALLS_LOG}" ] || fail "unexpected build after v11 UP_TO_DATE"

push_change deck src/main.c "/* deck un-bumped change */" "fix: unbumped deck change"
set +e
DECK_BUMP=$(run_script --check-only 2>&1)
DECK_RC=$?
set -e
[ "${DECK_RC}" -eq 10 ] || fail "expected exit 10 on unbumped deck after SOURCES.txt, got ${DECK_RC}: ${DECK_BUMP}"
grep -q 'NEEDS_REVISION_BUMP deck:' <<< "${DECK_BUMP}" || fail "missing NEEDS_REVISION_BUMP deck: ${DECK_BUMP}"
ok "v11 SOURCES.txt detects UP_TO_DATE and subsequent un-bumped origin/main SHA change"

# 6. Cached wrap diff_files refresh resets stale patches and applies new wrap patches cleanly
WRAP_SUB="${TMPDIR_ROOT}/wrap-subprojects"
mkdir -p "${WRAP_SUB}/packagefiles/wlroots" "${WRAP_SUB}/wlroots-test"
git -C "${WRAP_SUB}/wlroots-test" init -q
git -C "${WRAP_SUB}/wlroots-test" config user.name "Test"
git -C "${WRAP_SUB}/wlroots-test" config user.email "test@omnipha.invalid"
printf 'line1\n' > "${WRAP_SUB}/wlroots-test/file.c"
git -C "${WRAP_SUB}/wlroots-test" add file.c
git -C "${WRAP_SUB}/wlroots-test" commit -q -m "base"
# Simulate stale cached working tree carrying an old patch + wrap hash
printf 'stale_line\n' > "${WRAP_SUB}/wlroots-test/file.c"
printf 'deadbeef\n' > "${WRAP_SUB}/wlroots-test/.meson-subproject-wrap-hash.txt"
cat > "${WRAP_SUB}/packagefiles/wlroots/0001-new.patch" <<'EOF'
--- a/file.c
+++ b/file.c
@@ -1 +1,2 @@
 line1
+patched_line
EOF
cat > "${WRAP_SUB}/wlroots.wrap" <<'EOF'
[wrap-git]
directory=wlroots-test
url=https://example.invalid/wlroots.git
revision=0.20.2
diff_files = wlroots/0001-new.patch
EOF
"${TARGET}" --refresh-wraps "${WRAP_SUB}"
[ ! -e "${WRAP_SUB}/wlroots-test/.meson-subproject-wrap-hash.txt" ] || fail "expected stale wrap hash removed"
grep -qxF 'patched_line' "${WRAP_SUB}/wlroots-test/file.c" || fail "expected updated wrap patch applied"
! grep -qxF 'stale_line' "${WRAP_SUB}/wlroots-test/file.c" || fail "stale patch line remained"
ok "--refresh-wraps resets stale cached subproject and applies current diff_files cleanly"

# 7. --headless-e2e stays off by default, runs before BUILD_READY when enabled, and blocks BUILD_READY on failure
E2E_LOG="${TMPDIR_ROOT}/headless-e2e-calls.log"
FAKE_E2E="${TMPDIR_ROOT}/fake-headless-e2e"
cat > "${FAKE_E2E}" <<EOF
#!/bin/bash
set -euo pipefail
echo "called:\$*" >> "${E2E_LOG}"
[ "\${FAKE_E2E_FAIL:-0}" -eq 0 ]
EOF
chmod +x "${FAKE_E2E}"

TMP_CL2="${TMPDIR_ROOT}/deck-new-changelog"
{
	cat <<'EOF'
deck (0.59.0-1omnipha4) trixie; urgency=medium

  * Bump deck for --headless-e2e gate test

 -- Test <test@omnipha.invalid>  Thu, 10 Dec 2026 01:00:00 +0100

EOF
	cat "${TMPDIR_ROOT}/seed-deck/debian/changelog"
} > "${TMP_CL2}"
push_change deck debian/changelog "$(cat "${TMP_CL2}")" "debian: bump deck to 0.59.0-1omnipha4"

: > "${E2E_LOG}"
set +e
FAIL_E2E_OUT=$(P3S_HEADLESS_E2E_CMD="${FAKE_E2E}" FAKE_E2E_FAIL=1 run_script --headless-e2e 2>&1)
FAIL_E2E_RC=$?
set -e
[ "${FAIL_E2E_RC}" -ne 0 ] || fail "expected non-zero exit when --headless-e2e fails"
grep -q 'called:--debs-dir ' <<< "$(cat "${E2E_LOG}")" || fail "expected fake headless harness invoked on --headless-e2e"
! grep -q 'BUILD_READY' <<< "${FAIL_E2E_OUT}" || fail "BUILD_READY must not be printed when --headless-e2e fails"
[ ! -e "${DEBS_ROOT}/omnipha-debs-v12" ] || fail "omnipha-debs-v12 must not exist when --headless-e2e fails"

: > "${E2E_LOG}"
PASS_E2E_OUT=$(P3S_HEADLESS_E2E_CMD="${FAKE_E2E}" FAKE_E2E_FAIL=0 run_script --headless-e2e 2>&1)
grep -q "^BUILD_READY ${DEBS_ROOT}/omnipha-debs-v12$" <<< "${PASS_E2E_OUT}" || fail "missing BUILD_READY v12 when --headless-e2e passes: ${PASS_E2E_OUT}"
[ "$(wc -l < "${E2E_LOG}")" -eq 1 ] || fail "expected exactly one headless harness call when --headless-e2e enabled"
ok "--headless-e2e runs before BUILD_READY and blocks staging on failure (while staying off by default)"

echo "ALL_TESTS_PASSED (${PASS})"
