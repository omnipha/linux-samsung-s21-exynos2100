# Owner Verification Runbook: 10 Short Off/On Wakes on `v91` (`#139`)

Target: `mb011` (`p3s`) running `v91` (`7.3.0-p3s-rescue`, commit `a9b9a8adc2`, `boot.img` SHA-256 `92deba12435f84fa81e78be57574f4d404d9967c00fc1fc09431a4ed3f639065`, `off_mode=3`, `wake_reinit=Y`, `wake_diag_retry=Y`).
Harness: `p3s-rescue/scripts/p3s-blank-cycles.sh` (existing harness; no new kernel hooks, no partition access).

## 1. Pre-Check

Verify `v91` is booted on `mb011`:

```bash
uname -a && cat /proc/sys/kernel/random/boot_id
```

Expected: `7.3.0-p3s-rescue #1 SMP PREEMPT 1796984434 aarch64`.

## 2. One-Command 10-Wake Procedure (on `mb011`)

Run from the repository root on `mb011` while watching the phone screen:

```bash
./p3s-rescue/scripts/p3s-blank-cycles.sh --run --cycles 10 --blank-secs 2 rescue@localhost
```

Notes:
- If running from a workstation over SSH instead of locally on `mb011`, replace `rescue@localhost` with `rescue@192.168.178.155`.
- To also test synthetic `KEY_POWER` wake (closer to physical power-button wake), add `--wake-power-key`.
- If `rescue@localhost` returns `Permission denied (publickey)` when run locally as `user`, authorize your local `~/.ssh/id_ed25519.pub` for `rescue` or set `P3S_SSH_CMD` to a wrapper running `sudo -u rescue bash -s`.

## 3. What to Observe Visually

Watch all `10` consecutive wakes (`C1..C10`, alternating odd/even):
1. **Screen wakes cleanly on every cycle:** panel lights up (`Enabled: yes`, `dpms=On`, `bl_power=0`, `actual_brightness > 0`), and the script ends with `BLANK_CYCLES_RESULT=PASS`.
2. **No yellow tint on every wake (`10/10` neutral):** white status-bar/navigation-bar elements and neutral UI surfaces look crisp white/neutral on both odd and even wakes (no warm/yellow shift on every 2nd wake).

## 4. How to Record the Result

Reply in GitHub issue `https://github.com/omnipha/linux-samsung-s21-exynos2100/issues/139` with:
- Visual verdict (`10/10 neutral wakes confirmed on v91`, or note any cycle number that showed yellow tint or failed to wake)
- `boot_id` and the `BLANK_CYCLES_RESULT=...` summary line / log path printed at the end of the run

**Important:** Issue `#139` remains **OPEN** and closes **only after the owner confirms 10 neutral wakes on `v91`**.

## Appendix: Dry-Run Plan Verification

Verified host-side syntax/plan with no device state change:

```text
$ p3s-rescue/scripts/p3s-blank-cycles.sh --dry-run rescue@localhost
PLAN: ssh rescue@localhost blank/wake cycle acceptance (#129)
PLAN: 20 blank/wake cycles (3s each)
PLAN: wake_mode=wlr-randr wake_threshold_ms=3000 wake_poll_ms=6000
PLAN: per-cycle checks: dpms/bl_power/actual_brightness, wake latencies, keel+deck liveness, s6sy761/s2mps23-pwrkey IRQ counters, new exynos-dsim-backlight messages
PLAN: post-check: boot_id unchanged, pstore delta=0, zero new keel/deck coredumps, display restored awake
PLAN: stream durable log to /home/user/phone-second-life-data/mb011/build/display129-logs/blank-cycles-20261211T125702Z.log (plus remote /var/tmp backup)
DRY_RUN_OK target=rescue@localhost cycles=20 blank_secs=3 first_blank_secs=0 wake_mode=wlr-randr wake_threshold_ms=3000
```

10-cycle runbook invocation dry-run:

```text
$ p3s-rescue/scripts/p3s-blank-cycles.sh --dry-run --cycles 10 --blank-secs 2 rescue@localhost
PLAN: ssh rescue@localhost blank/wake cycle acceptance (#129)
PLAN: 10 blank/wake cycles (2s each)
PLAN: wake_mode=wlr-randr wake_threshold_ms=3000 wake_poll_ms=6000
PLAN: per-cycle checks: dpms/bl_power/actual_brightness, wake latencies, keel+deck liveness, s6sy761/s2mps23-pwrkey IRQ counters, new exynos-dsim-backlight messages
PLAN: post-check: boot_id unchanged, pstore delta=0, zero new keel/deck coredumps, display restored awake
PLAN: stream durable log to /home/user/phone-second-life-data/mb011/build/display129-logs/blank-cycles-20261211T125702Z.log (plus remote /var/tmp backup)
DRY_RUN_OK target=rescue@localhost cycles=10 blank_secs=2 first_blank_secs=0 wake_mode=wlr-randr wake_threshold_ms=3000
```
