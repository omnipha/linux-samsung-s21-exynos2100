#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only unit tests for p3s-rescue/scripts/p3s-data-root.sh (#138).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
HELPER="${SCRIPT_DIR}/p3s-data-root.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-data-root.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f "${HELPER}" ] || fail "missing ${HELPER}"
bash -n "${HELPER}"
ok "p3s-data-root.sh passes bash -n"

# 1. Explicit P3S_DATA_ROOT wins even if legacy dir exists.
LEGACY_SIM="${TMPDIR_ROOT}/legacy/phone-second-life-data"
mkdir -p "${LEGACY_SIM}"
GOT=$(P3S_DATA_ROOT="${TMPDIR_ROOT}/override/" P3S_LEGACY_DATA_ROOT="${LEGACY_SIM}" bash -c '. "$1"; p3s_mb011_path "build/omnipha-debs"' _ "${HELPER}")
[ "${GOT}" = "${TMPDIR_ROOT}/override/mb011/build/omnipha-debs" ] || fail "P3S_DATA_ROOT override failed: ${GOT}"
ok "P3S_DATA_ROOT override wins over legacy root"

# 2. Unset P3S_DATA_ROOT prefers existing legacy /home/gregor/... dir for backward compat.
GOT=$(env -u P3S_DATA_ROOT P3S_LEGACY_DATA_ROOT="${LEGACY_SIM}" bash -c '. "$1"; p3s_resolve_data_root' _ "${HELPER}")
[ "${GOT}" = "${LEGACY_SIM}" ] || fail "legacy compat fallback failed: ${GOT}"
ok "unset P3S_DATA_ROOT prefers existing legacy dir"

# 3. Unset P3S_DATA_ROOT with absent legacy dir resolves to /home/user/phone-second-life-data.
GOT=$(env -u P3S_DATA_ROOT P3S_LEGACY_DATA_ROOT="${TMPDIR_ROOT}/absent" bash -c '. "$1"; p3s_mb011_path "images"' _ "${HELPER}")
[ "${GOT}" = "/home/user/phone-second-life-data/mb011/images" ] || fail "default data root mismatch: ${GOT}"
ok "unset P3S_DATA_ROOT defaults to /home/user/phone-second-life-data"

# 4. No script outside p3s-data-root.sh/test-data-root.sh hardcodes /home/gregor/phone-second-life-data.
LEFTOVER=$(grep -rl "/home/gregor/phone-second-life-data" "${SCRIPT_DIR}" | grep -vE '/(p3s-data-root|test-data-root)\.sh$' || true)
[ -z "${LEFTOVER}" ] || fail "remaining hardcoded /home/gregor/phone-second-life-data refs: ${LEFTOVER}"
ok "zero hardcoded /home/gregor/phone-second-life-data defaults remain in p3s-rescue/scripts"

echo "ALL_TESTS_PASSED (${PASS})"
