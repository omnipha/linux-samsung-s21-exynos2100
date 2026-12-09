#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for p3s-rescue/scripts/p3s-apps-setup.sh.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
TARGET="${SCRIPT_DIR}/p3s-apps-setup.sh"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-apps.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

PASS=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Syntax check and --dry-run
bash -n "${TARGET}"
DRY_OUT=$("${TARGET}" --dry-run --screenshot "${TMPDIR_ROOT}/grid.png")
grep -q 'DRY-RUN packages:.*gnome-console.*nautilus.*epiphany-browser' <<< "${DRY_OUT}" || fail "dry-run missing packages"
grep -q 'DRY-RUN screenshot=' <<< "${DRY_OUT}" || fail "dry-run missing screenshot"
ok "dry-run lists expected packages and screenshot"

# 2. Low-disk abort test
MOCK_LOW="${TMPDIR_ROOT}/ssh-low"
cat > "${MOCK_LOW}" <<'EOF'
#!/bin/bash
set -euo pipefail
cmd="${@: -1}"
case "${cmd}" in
    *"df -Pm /"*) echo "900" ;;
    *) echo "UNEXPECTED_SSH: ${cmd}" >&2; exit 9 ;;
esac
EOF
chmod +x "${MOCK_LOW}"

if LOW_OUT=$(P3S_SSH_CMD="${MOCK_LOW}" "${TARGET}" --host 10.0.0.2 2>&1); then
    fail "expected failure when free disk < 1500 MiB"
fi
grep -q 'insufficient free space' <<< "${LOW_OUT}" || fail "missing low-disk error: ${LOW_OUT}"
ok "low-disk check aborts before apt-get"

# 3. Full mocked install + screenshot + app launch flow
MOCK_OK="${TMPDIR_ROOT}/ssh-ok"
LOG_SSH="${TMPDIR_ROOT}/ssh.log"
cat > "${MOCK_OK}" <<EOF
#!/bin/bash
set -euo pipefail
cmd="\${@: -1}"
echo "\${cmd}" >> "${LOG_SSH}"
case "\${cmd}" in
    *"df -Pm /"*) echo "3800" ;;
    *"apt-get install"*) echo "apt-ok" ;;
    *"bash -s"*)
        cat >/dev/null
        echo "DESKTOP_OK /usr/share/applications/org.gnome.Console.desktop"
        echo "LAUNCH_OK org.gnome.Console.desktop bin=/usr/bin/kgx pid=1234"
        ;;
    *"cat '/tmp/p3s-apps-grid-"*)
        printf '\x89PNG\r\n\x1a\nMOCK'
        ;;
    *"rm -f '/tmp/p3s-apps-grid-"*)
        exit 0
        ;;
    *)
        echo "UNEXPECTED: \${cmd}" >&2
        exit 9
        ;;
esac
EOF
chmod +x "${MOCK_OK}"

OUT_OK=$(P3S_SSH_CMD="${MOCK_OK}" "${TARGET}" --host 10.0.0.2 --screenshot "${TMPDIR_ROOT}/out.png")
grep -q 'APPS_SETUP_PASS' <<< "${OUT_OK}" || fail "expected APPS_SETUP_PASS"
[ -s "${TMPDIR_ROOT}/out.png" ] || fail "expected local screenshot file"
grep -q -- '--no-install-recommends gnome-console nautilus epiphany-browser phosh-mobile-settings gnome-control-center gnome-text-editor gnome-calculator gnome-clocks' "${LOG_SSH}" \
    || fail "apt-get call missing expected package list"
ok "mocked install, grim copy, and launch flow passed"

echo "ALL_TESTS_PASSED (${PASS})"
