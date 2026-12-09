#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only fake-builder/fake-deployer regression tests for
# p3s-rescue/scripts/p3s-omnipha-sync.sh (#70).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-omnipha-sync.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-omnipha-sync.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok()   { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Static checks & CLI / missing-binary exit 9 guards
[ -x "${TARGET}" ] || fail "p3s-omnipha-sync.sh is not executable"
bash -n "${TARGET}"
if "${TARGET}" --unknown-arg >/dev/null 2>&1; then
	fail "expected unknown flag to exit 2"
fi
set +e
P3S_BUILD_OMNIPHA_DEBS_CMD="${TMPDIR_ROOT}/missing-bin" "${TARGET}" >/dev/null 2>&1
MISS_RC=$?
set -e
[ "${MISS_RC}" -eq 9 ] || fail "expected missing builder to exit 9, got ${MISS_RC}"
ok "executable, bash -n, unknown-flag exit 2, and missing-builder exit 9 pass"

DEBS_ROOT="${TMPDIR_ROOT}/debs-root"
V10_DIR="${DEBS_ROOT}/omnipha-debs-v10"
V11_DIR="${DEBS_ROOT}/omnipha-debs-v11"
mkdir -p "${V10_DIR}"

CALLS_LOG="${TMPDIR_ROOT}/calls.log"
DEPLOY_ARGS_LOG="${TMPDIR_ROOT}/deploy-args.log"
FAKE_BUILD="${TMPDIR_ROOT}/fake-build"
FAKE_DEPLOY="${TMPDIR_ROOT}/fake-deploy"

cat > "${FAKE_BUILD}" <<EOF
#!/bin/bash
set -euo pipefail
printf 'BUILD|%s\n' "\$*" >> "${CALLS_LOG}"
mode="\${MOCK_BUILD_MODE:-up_to_date}"
if [ "\${1:-}" = "--check-only" ]; then
	case "\${mode}" in
	up_to_date)
		echo "UP_TO_DATE dir=${V10_DIR}"
		exit 0
		;;
	update)
		echo "UPDATE_NEEDED next=${V11_DIR}"
		exit 10
		;;
	bump)
		echo "NEEDS_REVISION_BUMP keel: origin/main (deadbeef) has un-bumped changes while debian/changelog remains at 0.59.0-1omnipha6"
		exit 10
		;;
	check_err)
		echo "ERROR: check failure" >&2
		exit 1
		;;
	esac
fi
if [ "\${mode}" = "bump" ]; then
	echo "NEEDS_REVISION_BUMP keel: origin/main needs changelog bump"
	exit 12
fi
mkdir -p "${V11_DIR}"
echo "BUILD_READY ${V11_DIR}"
exit 0
EOF

cat > "${FAKE_DEPLOY}" <<EOF
#!/bin/bash
set -euo pipefail
printf 'DEPLOY|%s\n' "\$*" >> "${CALLS_LOG}"
printf '%s\n' "\$*" > "${DEPLOY_ARGS_LOG}"
case "\${MOCK_DEPLOY_MODE:-pass}" in
pass)
	echo "VERIFY_OK keel=1 deck=2 rudder=3"
	echo "OMNIPHA_ACCEPT_PASS"
	echo "OMNIPHA_DEBS_DEPLOY_PASS"
	exit 0
	;;
deploy_fail)
	echo "ERROR: apt-get install failed; rolled back" >&2
	exit 1
	;;
accept_fail)
	echo "VERIFY_OK keel=1 deck=2 rudder=3"
	echo "ERROR: post-deploy acceptance FAILED (rc=1, out_dir=/tmp/x); keeping verified /usr Omnipha shell without automatic rollback" >&2
	exit 1
	;;
esac
EOF
chmod +x "${FAKE_BUILD}" "${FAKE_DEPLOY}"

run_sync() {
	: > "${CALLS_LOG}"
	: > "${DEPLOY_ARGS_LOG}"
	P3S_BUILD_OMNIPHA_DEBS_CMD="${FAKE_BUILD}" \
	P3S_DEPLOY_OMNIPHA_DEBS_CMD="${FAKE_DEPLOY}" \
	"${TARGET}" --debs-root "${DEBS_ROOT}" --target 10.0.0.2 "$@"
}

# 2. UP_TO_DATE -> SKIP_DEPLOY <dir>, exit 0, deployer not called
OUT_UP=$(MOCK_BUILD_MODE=up_to_date run_sync)
grep -qxF "SKIP_DEPLOY ${V10_DIR}" <<< "${OUT_UP}" || fail "expected SKIP_DEPLOY ${V10_DIR}: ${OUT_UP}"
! grep -q '^DEPLOY|' "${CALLS_LOG}" || fail "deployer must not run when UP_TO_DATE"
ok "UP_TO_DATE prints SKIP_DEPLOY and exits 0 without deploying"

# 3. Check failure -> exit 9
set +e
MOCK_BUILD_MODE=check_err run_sync >/dev/null 2>&1
RC_CHK=$?
set -e
[ "${RC_CHK}" -eq 9 ] || fail "expected exit 9 on check failure, got ${RC_CHK}"
! grep -q '^DEPLOY|' "${CALLS_LOG}" || fail "deployer must not run on check failure"
ok "check failure exits 9 cleanly"

# 4. NEEDS_REVISION_BUMP -> passed through unchanged, exit 10
set +e
OUT_BUMP=$(MOCK_BUILD_MODE=bump run_sync 2>&1)
RC_BUMP=$?
set -e
[ "${RC_BUMP}" -eq 10 ] || fail "expected exit 10 on NEEDS_REVISION_BUMP, got ${RC_BUMP}"
grep -q '^NEEDS_REVISION_BUMP keel:' <<< "${OUT_BUMP}" || fail "missing NEEDS_REVISION_BUMP passthrough: ${OUT_BUMP}"
! grep -q '^DEPLOY|' "${CALLS_LOG}" || fail "deployer must not run on NEEDS_REVISION_BUMP"
ok "NEEDS_REVISION_BUMP passes through unchanged and exits 10"

# 5. Update needed + --dry-run -> plan printed, exit 0, no build or deploy
OUT_DRY=$(MOCK_BUILD_MODE=update run_sync --dry-run)
grep -q "DRY-RUN plan:.*--debs-root ${DEBS_ROOT}" <<< "${OUT_DRY}" || fail "missing dry-run build plan: ${OUT_DRY}"
grep -q "DRY-RUN plan:.*--debs-dir ${V11_DIR} --host 10.0.0.2" <<< "${OUT_DRY}" || fail "missing dry-run deploy plan: ${OUT_DRY}"
[ "$(wc -l < "${CALLS_LOG}")" -eq 1 ] || fail "dry-run should only run --check-only: $(cat "${CALLS_LOG}")"
ok "--dry-run prints plan and exits 0 without build or deploy"

# 6. Update needed + bumped -> builds v11, deploys, exits 0 with SYNC_DONE <dir>
OUT_DONE=$(MOCK_BUILD_MODE=update MOCK_DEPLOY_MODE=pass run_sync)
grep -qxF "SYNC_DONE ${V11_DIR}" <<< "${OUT_DONE}" || fail "missing SYNC_DONE ${V11_DIR}: ${OUT_DONE}"
grep -qF -- "--debs-dir ${V11_DIR} --host 10.0.0.2" "${DEPLOY_ARGS_LOG}" || fail "unexpected deploy args: $(cat "${DEPLOY_ARGS_LOG}")"
! grep -qF -- '--no-accept' "${DEPLOY_ARGS_LOG}" || fail "unexpected --no-accept without --skip-accept"
ok "update -> build -> deploy -> accept succeeds with SYNC_DONE and exit 0"

# 7. --skip-accept passes --no-accept
OUT_SKIP=$(MOCK_BUILD_MODE=update MOCK_DEPLOY_MODE=pass run_sync --skip-accept)
grep -qxF "SYNC_DONE ${V11_DIR}" <<< "${OUT_SKIP}" || fail "missing SYNC_DONE with --skip-accept: ${OUT_SKIP}"
grep -qF -- '--no-accept' "${DEPLOY_ARGS_LOG}" || fail "--skip-accept did not forward --no-accept: $(cat "${DEPLOY_ARGS_LOG}")"
ok "--skip-accept forwards --no-accept to deploy-omnipha-debs.sh"

# 8. Deploy fails -> exit 12 (no SYNC_DONE)
set +e
OUT_DFAIL=$(MOCK_BUILD_MODE=update MOCK_DEPLOY_MODE=deploy_fail run_sync 2>&1)
RC_DFAIL=$?
set -e
[ "${RC_DFAIL}" -eq 12 ] || fail "expected exit 12 on deploy failure, got ${RC_DFAIL}: ${OUT_DFAIL}"
! grep -q 'SYNC_DONE' <<< "${OUT_DFAIL}" || fail "deploy failure must not print SYNC_DONE"
ok "deploy failure exits 12 without SYNC_DONE"

# 9. Accept fails -> exit 13 (no SYNC_DONE)
set +e
OUT_AFAIL=$(MOCK_BUILD_MODE=update MOCK_DEPLOY_MODE=accept_fail run_sync 2>&1)
RC_AFAIL=$?
set -e
[ "${RC_AFAIL}" -eq 13 ] || fail "expected exit 13 on accept failure, got ${RC_AFAIL}: ${OUT_AFAIL}"
! grep -q 'SYNC_DONE' <<< "${OUT_AFAIL}" || fail "accept failure must not print SYNC_DONE"
ok "post-deploy acceptance failure exits 13 without SYNC_DONE"

echo "ALL_TESTS_PASSED (${PASS})"
