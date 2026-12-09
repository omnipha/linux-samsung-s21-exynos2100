#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only unit/integration tests for p3s-omnipha-sync.service,
# p3s-omnipha-sync.timer, p3s-omnipha-sync-service.sh, and
# install-omnipha-sync-timer.sh (uses fakes; no systemctl, no real ssh).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(cd -- "${SCRIPT_DIR}/../.." && pwd)
SVC_WRAPPER="${SCRIPT_DIR}/p3s-omnipha-sync-service.sh"
INSTALLER="${SCRIPT_DIR}/install-omnipha-sync-timer.sh"
UNIT_DIR="${REPO_ROOT}/p3s-rescue/systemd"
SERVICE_UNIT="${UNIT_DIR}/p3s-omnipha-sync.service"
TIMER_UNIT="${UNIT_DIR}/p3s-omnipha-sync.timer"

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "${TMP_ROOT}"' EXIT

PASS_COUNT=0
pass() {
	PASS_COUNT=$((PASS_COUNT + 1))
	echo "PASS: $1"
}
fail() {
	echo "FAIL: $1" >&2
	exit 1
}

# 1. Static checks: syntax, unit directives, header documentation
[ -x "${SVC_WRAPPER}" ] || fail "p3s-omnipha-sync-service.sh not executable"
[ -x "${INSTALLER}" ] || fail "install-omnipha-sync-timer.sh not executable"
bash -n "${SVC_WRAPPER}" "${INSTALLER}" "$0" || fail "bash -n failed"

grep -q '^Type=oneshot$' "${SERVICE_UNIT}" || fail "service unit missing Type=oneshot"
grep -q '^OnBootSec=5min$' "${TIMER_UNIT}" || fail "timer unit missing OnBootSec=5min"
grep -q '^OnUnitActiveSec=15min$' "${TIMER_UNIT}" || fail "timer unit missing OnUnitActiveSec=15min"
grep -q '^Persistent=true$' "${TIMER_UNIT}" || fail "timer unit missing Persistent=true"
grep -q '^RandomizedDelaySec=60$' "${TIMER_UNIT}" || fail "timer unit missing RandomizedDelaySec=60"
grep -q 'omnipha-sync\.enabled' "${INSTALLER}" || fail "installer header/code must document omnipha-sync.enabled"

if command -v systemd-analyze >/dev/null 2>&1; then
	systemd-analyze verify "${SERVICE_UNIT}" "${TIMER_UNIT}" >/dev/null 2>&1 || \
		fail "systemd-analyze verify failed"
fi
pass "static checks, bash -n, unit directives, and systemd-analyze verify pass"

TODAY_UTC=$(date -u +%Y%m%d)

# Shared fake helpers generator
make_env() {
	local name="$1"
	local env_dir="${TMP_ROOT}/${name}"
	mkdir -p "${env_dir}/bin" "${env_dir}/home" "${env_dir}/runtime" "${env_dir}/debs/omnipha-debs-v11"
	echo "${env_dir}"
}

# 2. Lock contention: second run exits 0 quietly without logging or calling sync
ENV2=$(make_env lock)
cat > "${ENV2}/bin/fake-sync" <<'SH'
#!/bin/bash
echo "$@" >> "${FAKE_SYNC_CALLS}"
echo "SHOULD_NOT_RUN"
exit 0
SH
chmod +x "${ENV2}/bin/fake-sync"

LOCK2="${ENV2}/runtime/p3s-omnipha-sync.lock"
FAKE_SYNC_CALLS="${ENV2}/sync.calls"
export FAKE_SYNC_CALLS

# Hold flock from background fd while running wrapper
(
	exec 8>"${LOCK2}"
	flock -n 8 || exit 1
	sleep 1.5
) &
HOLDER_PID=$!
sleep 0.2

rc=0
OUT2=$(HOME="${ENV2}/home" XDG_RUNTIME_DIR="${ENV2}/runtime" \
	P3S_OMNIPHA_SYNC_CMD="${ENV2}/bin/fake-sync" \
	P3S_SYNC_LOG_DIR="${ENV2}/logs" \
	"${SVC_WRAPPER}" 2>&1) || rc=$?
wait "${HOLDER_PID}" || true

[ "${rc}" -eq 0 ] || fail "lock contention expected exit 0, got ${rc}"
[ -z "${OUT2}" ] || fail "lock contention expected quiet exit, got output: ${OUT2}"
[ ! -e "${FAKE_SYNC_CALLS}" ] || fail "lock contention ran fake-sync unexpectedly"
[ ! -e "${ENV2}/logs/last-sync.json" ] || fail "lock contention created last-sync.json unexpectedly"
pass "lock contention via flock -n exits 0 quietly without calling sync or modifying status"

# 3. Flag absent -> dry-run only (logs timestamped UP_TO_DATE / SKIP_DEPLOY and writes last-sync.json)
ENV3=$(make_env dryrun)
cat > "${ENV3}/bin/fake-sync" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_SYNC_ARGS}"
echo "UP_TO_DATE dir=${DEBS_V11}"
echo "SKIP_DEPLOY ${DEBS_V11}"
exit 0
SH
chmod +x "${ENV3}/bin/fake-sync"
cat > "${ENV3}/bin/fake-ssh" <<'SH'
#!/bin/bash
echo "SSH_MUST_NOT_RUN" >> "${FAKE_SSH_CALLS}"
exit 255
SH
chmod +x "${ENV3}/bin/fake-ssh"

rc=0
HOME="${ENV3}/home" XDG_RUNTIME_DIR="${ENV3}/runtime" \
	FAKE_SYNC_ARGS="${ENV3}/sync.args" FAKE_SSH_CALLS="${ENV3}/ssh.calls" DEBS_V11="${ENV3}/debs/omnipha-debs-v11" \
	P3S_OMNIPHA_SYNC_CMD="${ENV3}/bin/fake-sync" \
	P3S_SSH_CMD="${ENV3}/bin/fake-ssh" \
	P3S_DEBS_ROOT="${ENV3}/debs" \
	"${SVC_WRAPPER}" >/dev/null 2>&1 || rc=$?

[ "${rc}" -eq 0 ] || fail "dry-run wrapper expected exit 0, got ${rc}"
grep -q -- '--dry-run' "${ENV3}/sync.args" || fail "flag absent did not pass --dry-run to p3s-omnipha-sync.sh"
[ ! -e "${ENV3}/ssh.calls" ] || fail "flag absent should not invoke ssh probe"
LOG3="${ENV3}/home/phone-second-life-data/mb011/build/omnipha-sync-logs/sync-${TODAY_UTC}.log"
STATUS3="${ENV3}/home/phone-second-life-data/mb011/build/omnipha-sync-logs/last-sync.json"
[ -f "${LOG3}" ] || fail "missing timestamped daily log: ${LOG3}"
grep -qE '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] UP_TO_DATE dir=' "${LOG3}" || fail "log missing timestamped UP_TO_DATE line"
python3 - "${STATUS3}" "${ENV3}/debs/omnipha-debs-v11" <<'PY' || fail "invalid last-sync.json for dry-run"
import json, re, sys
data = json.load(open(sys.argv[1]))
assert data["exit_code"] == 0, data
assert data["dir"] == sys.argv[2], data
assert data["mode"] == "dry-run", data
assert re.match(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", data["utc_time"]), data
PY
pass "flag absent runs --dry-run, writes timestamped log to default dir and valid last-sync.json"

# 4. Flag present + device offline -> ssh probe fails -> SKIP_DEVICE_OFFLINE, exit 0, sync not called
ENV4=$(make_env offline)
mkdir -p "${ENV4}/home/.config/sprintcx"
: > "${ENV4}/home/.config/sprintcx/omnipha-sync.enabled"
cat > "${ENV4}/bin/fake-ssh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" > "${FAKE_SSH_ARGS}"
exit 255
SH
chmod +x "${ENV4}/bin/fake-ssh"
cat > "${ENV4}/bin/fake-sync" <<'SH'
#!/bin/bash
echo "SHOULD_NOT_CALL_SYNC" > "${FAKE_SYNC_RAN}"
exit 12
SH
chmod +x "${ENV4}/bin/fake-sync"

rc=0
HOME="${ENV4}/home" XDG_RUNTIME_DIR="${ENV4}/runtime" \
	FAKE_SSH_ARGS="${ENV4}/ssh.args" FAKE_SYNC_RAN="${ENV4}/sync.ran" \
	P3S_OMNIPHA_SYNC_CMD="${ENV4}/bin/fake-sync" \
	P3S_SSH_CMD="${ENV4}/bin/fake-ssh" \
	P3S_DEBS_ROOT="${ENV4}/debs" \
	"${SVC_WRAPPER}" >/dev/null 2>&1 || rc=$?

[ "${rc}" -eq 0 ] || fail "offline skip expected exit 0, got ${rc}"
[ ! -e "${ENV4}/sync.ran" ] || fail "offline skip must not run p3s-omnipha-sync.sh"
grep -q -- 'ConnectTimeout=8' "${ENV4}/ssh.args" || fail "ssh probe missing ConnectTimeout=8"
grep -q -- 'BatchMode=yes' "${ENV4}/ssh.args" || fail "ssh probe missing BatchMode=yes"
LOG4="${ENV4}/home/phone-second-life-data/mb011/build/omnipha-sync-logs/sync-${TODAY_UTC}.log"
STATUS4="${ENV4}/home/phone-second-life-data/mb011/build/omnipha-sync-logs/last-sync.json"
grep -q 'SKIP_DEVICE_OFFLINE' "${LOG4}" || fail "log missing SKIP_DEVICE_OFFLINE"
python3 - "${STATUS4}" <<'PY' || fail "invalid last-sync.json for offline skip"
import json, re, sys
data = json.load(open(sys.argv[1]))
assert data["exit_code"] == 0, data
assert data["outcome"] == "SKIP_DEVICE_OFFLINE", data
assert data["mode"] == "auto-deploy", data
assert re.match(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", data["utc_time"]), data
PY
pass "flag present + unreachable device logs SKIP_DEVICE_OFFLINE and exits 0 cleanly"

# 5. Flag present + device online -> real call without --dry-run, SYNC_DONE recorded
ENV5=$(make_env online)
mkdir -p "${ENV5}/home/.config/sprintcx"
: > "${ENV5}/home/.config/sprintcx/omnipha-sync.enabled"
cat > "${ENV5}/bin/fake-ssh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" > "${FAKE_SSH_ARGS}"
exit 0
SH
chmod +x "${ENV5}/bin/fake-ssh"
cat > "${ENV5}/bin/fake-sync" <<'SH'
#!/bin/bash
printf '%s\n' "$*" > "${FAKE_SYNC_ARGS}"
echo "SYNC_DONE ${DEBS_V11}"
exit 0
SH
chmod +x "${ENV5}/bin/fake-sync"

rc=0
HOME="${ENV5}/home" XDG_RUNTIME_DIR="${ENV5}/runtime" \
	FAKE_SSH_ARGS="${ENV5}/ssh.args" FAKE_SYNC_ARGS="${ENV5}/sync.args" DEBS_V11="${ENV5}/debs/omnipha-debs-v11" \
	P3S_OMNIPHA_SYNC_CMD="${ENV5}/bin/fake-sync" \
	P3S_SSH_CMD="${ENV5}/bin/fake-ssh" \
	P3S_DEBS_ROOT="${ENV5}/debs" \
	"${SVC_WRAPPER}" >/dev/null 2>&1 || rc=$?

[ "${rc}" -eq 0 ] || fail "online sync expected exit 0, got ${rc}"
if grep -q -- '--dry-run' "${ENV5}/sync.args"; then
	fail "flag present must not pass --dry-run"
fi
STATUS5="${ENV5}/home/phone-second-life-data/mb011/build/omnipha-sync-logs/last-sync.json"
python3 - "${STATUS5}" "${ENV5}/debs/omnipha-debs-v11" <<'PY' || fail "invalid last-sync.json for online SYNC_DONE"
import json, sys
data = json.load(open(sys.argv[1]))
assert data["exit_code"] == 0, data
assert data["dir"] == sys.argv[2], data
assert data["mode"] == "auto-deploy", data
assert data["outcome"] == "SYNC_DONE", data
PY
pass "flag present + online device invokes p3s-omnipha-sync.sh without --dry-run and writes SYNC_DONE status"

# 6. Non-zero sync exit code preserved in exit code and last-sync.json
ENV6=$(make_env failrc)
mkdir -p "${ENV6}/home/.config/sprintcx"
: > "${ENV6}/home/.config/sprintcx/omnipha-sync.enabled"
cat > "${ENV6}/bin/fake-ssh" <<'SH'
#!/bin/bash
exit 0
SH
chmod +x "${ENV6}/bin/fake-ssh"
cat > "${ENV6}/bin/fake-sync" <<'SH'
#!/bin/bash
echo "ERROR: deploy failed (rc=1, dir=${DEBS_V11})" >&2
exit 12
SH
chmod +x "${ENV6}/bin/fake-sync"

rc=0
HOME="${ENV6}/home" XDG_RUNTIME_DIR="${ENV6}/runtime" \
	DEBS_V11="${ENV6}/debs/omnipha-debs-v11" \
	P3S_OMNIPHA_SYNC_CMD="${ENV6}/bin/fake-sync" \
	P3S_SSH_CMD="${ENV6}/bin/fake-ssh" \
	P3S_DEBS_ROOT="${ENV6}/debs" \
	"${SVC_WRAPPER}" >/dev/null 2>&1 || rc=$?

[ "${rc}" -eq 12 ] || fail "expected exit 12 propagation, got ${rc}"
STATUS6="${ENV6}/home/phone-second-life-data/mb011/build/omnipha-sync-logs/last-sync.json"
python3 - "${STATUS6}" "${ENV6}/debs/omnipha-debs-v11" <<'PY' || fail "invalid last-sync.json on exit 12"
import json, sys
data = json.load(open(sys.argv[1]))
assert data["exit_code"] == 12, data
assert data["dir"] == sys.argv[2], data
PY
pass "non-zero sync exit code (12) is propagated and persisted in last-sync.json"

# 7. Installer --dry-run makes no changes and reports dry-run mode
ENV7=$(make_env installer)
cat > "${ENV7}/bin/fake-systemctl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_SYSCTL_LOG}"
exit 0
SH
chmod +x "${ENV7}/bin/fake-systemctl"

DRY_OUT=$(HOME="${ENV7}/home" FAKE_SYSCTL_LOG="${ENV7}/systemctl.log" \
	P3S_SYSTEMCTL_CMD="${ENV7}/bin/fake-systemctl" \
	"${INSTALLER}" --dry-run)

echo "${DRY_OUT}" | grep -q 'DRY-RUN:.*daemon-reload' || fail "installer --dry-run missing daemon-reload"
echo "${DRY_OUT}" | grep -q 'DRY-RUN:.*enable --now p3s-omnipha-sync.timer' || fail "installer --dry-run missing enable --now"
echo "${DRY_OUT}" | grep -q 'MODE: dry-run only' || fail "installer --dry-run missing default dry-run notice"
[ ! -e "${ENV7}/systemctl.log" ] || fail "installer --dry-run called systemctl"
[ ! -e "${ENV7}/home/.config/systemd/user/p3s-omnipha-sync.timer" ] || fail "installer --dry-run created timer unit"
pass "installer --dry-run prints plan + mode without touching filesystem or calling systemctl"

# 8. Installer install (twice = idempotent) + --uninstall (twice = idempotent) with fake systemctl
for pass_num in 1 2; do
	INST_OUT=$(HOME="${ENV7}/home" FAKE_SYSCTL_LOG="${ENV7}/systemctl.log" \
		P3S_SYSTEMCTL_CMD="${ENV7}/bin/fake-systemctl" \
		"${INSTALLER}")
	echo "${INST_OUT}" | grep -q 'INSTALLED p3s-omnipha-sync.timer' || fail "install pass ${pass_num} missing INSTALLED banner"
	echo "${INST_OUT}" | grep -q 'MODE: dry-run only' || fail "install pass ${pass_num} should default to dry-run mode"
done

[ -f "${ENV7}/home/.config/systemd/user/p3s-omnipha-sync.service" ] || fail "service unit not installed"
[ -f "${ENV7}/home/.config/systemd/user/p3s-omnipha-sync.timer" ] || fail "timer unit not installed"
[ ! -e "${ENV7}/home/.config/sprintcx/omnipha-sync.enabled" ] || fail "installer must NOT auto-create omnipha-sync.enabled"
grep -q -- '--user daemon-reload' "${ENV7}/systemctl.log" || fail "systemctl daemon-reload missing"
grep -q -- '--user enable --now p3s-omnipha-sync.timer' "${ENV7}/systemctl.log" || fail "systemctl enable --now missing"

: > "${ENV7}/systemctl.log"
for pass_num in 1 2; do
	UN_OUT=$(HOME="${ENV7}/home" FAKE_SYSCTL_LOG="${ENV7}/systemctl.log" \
		P3S_SYSTEMCTL_CMD="${ENV7}/bin/fake-systemctl" \
		"${INSTALLER}" --uninstall)
	echo "${UN_OUT}" | grep -q 'UNINSTALLED p3s-omnipha-sync.timer' || fail "uninstall pass ${pass_num} missing banner"
done
[ ! -e "${ENV7}/home/.config/systemd/user/p3s-omnipha-sync.service" ] || fail "service unit not removed on uninstall"
[ ! -e "${ENV7}/home/.config/systemd/user/p3s-omnipha-sync.timer" ] || fail "timer unit not removed on uninstall"
grep -q -- '--user disable --now p3s-omnipha-sync.timer' "${ENV7}/systemctl.log" || fail "systemctl disable --now missing"
pass "installer install and --uninstall are idempotent with fake systemctl and never enable auto-deploy flag"

echo "ALL_TESTS_PASSED (${PASS_COUNT})"
