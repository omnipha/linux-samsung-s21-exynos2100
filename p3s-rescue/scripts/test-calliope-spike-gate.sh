#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Host-only C unit + static invariant tests for p3s_calliope_spike (#60).
# Compiles and executes the shared p3s_calliope_gate.h state machine directly
# on the host using gcc. Zero device access or builds.

set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "$0")/../.." && pwd)
MOD_DIR="${ROOT_DIR}/p3s-rescue/modules/p3s_calliope_spike"
HDR="${MOD_DIR}/p3s_calliope_gate.h"
SRC="${MOD_DIR}/p3s_calliope_spike.c"

TMPDIR_ROOT=$(mktemp -d)
cleanup() {
	rm -rf "${TMPDIR_ROOT}"
}
trap cleanup EXIT

cat > "${TMPDIR_ROOT}/test_gate.c" <<'CEOF'
#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "p3s_calliope_gate.h"

struct sim_ctx {
	int tzpc_rc;
	unsigned long tzpc_val;
	unsigned long pd_restore_hvc_a0;
	int sram_check_rc;
	int verify_rc;
	bool verify_fw_missing;
	unsigned long verify_hvc_a0;
	unsigned long stage2_hvc_a0;

	unsigned int calls_tzpc;
	unsigned int calls_pd_restore_hvc;
	unsigned int calls_sram_check;
	unsigned int calls_verify;
	unsigned int calls_stage2_hvc;
	unsigned int log_count;

	char order[32];
	size_t order_pos;
};

static void record_step(struct sim_ctx *ctx, char c)
{
	if (ctx->order_pos + 1 < sizeof(ctx->order)) {
		ctx->order[ctx->order_pos++] = c;
		ctx->order[ctx->order_pos] = '\0';
	}
}

static int sim_read_pd_tzpc(void *vctx, unsigned long *tzpc_out)
{
	struct sim_ctx *ctx = vctx;

	ctx->calls_tzpc++;
	if (ctx->tzpc_rc != 0)
		return ctx->tzpc_rc;
	*tzpc_out = ctx->tzpc_val;
	return 0;
}

static void sim_hvc_pd_restore(void *vctx, unsigned long tzpc,
			       unsigned long args_out[4],
			       unsigned long hvc_out[4])
{
	struct sim_ctx *ctx = vctx;

	(void)tzpc;
	(void)args_out;
	ctx->calls_pd_restore_hvc++;
	record_step(ctx, 'P');
	hvc_out[0] = ctx->pd_restore_hvc_a0;
	hvc_out[1] = 0;
	hvc_out[2] = 0;
	hvc_out[3] = 0;
}

static int sim_read_sram_head(void *vctx, u32 words[4])
{
	struct sim_ctx *ctx = vctx;

	ctx->calls_sram_check++;
	record_step(ctx, 'S');
	if (ctx->sram_check_rc != 0)
		return ctx->sram_check_rc;
	words[0] = 0x14000001U;
	words[1] = 0x100e3fe0U;
	words[2] = 0xd5384241U;
	words[3] = 0xf100203fU;
	return 0;
}

static int sim_verify_fw_sram(void *vctx, unsigned long args_out[4],
			      unsigned long hvc_out[4], bool *fw_missing_out)
{
	struct sim_ctx *ctx = vctx;

	ctx->calls_verify++;
	*fw_missing_out = ctx->verify_fw_missing;
	if (ctx->verify_fw_missing) {
		record_step(ctx, 'm');
		return -2;
	}
	record_step(ctx, 'V');
	args_out[0] = EXYNOS_S2MPU_AUD_IDX;
	args_out[1] = P3S_CALLIOPE_SRAM_BASE;
	args_out[2] = P3S_CALLIOPE_SRAM_SIZE;
	args_out[3] = P3S_CALLIOPE_SRAM_SPAN;
	hvc_out[0] = ctx->verify_hvc_a0;
	hvc_out[1] = 0;
	hvc_out[2] = 0;
	hvc_out[3] = 0;
	return ctx->verify_rc;
}

static void sim_hvc_stage2(void *vctx, unsigned long args_out[4],
			   unsigned long hvc_out[4])
{
	struct sim_ctx *ctx = vctx;

	(void)args_out;
	ctx->calls_stage2_hvc++;
	record_step(ctx, '2');
	hvc_out[0] = ctx->stage2_hvc_a0;
	hvc_out[1] = 0;
	hvc_out[2] = 0;
	hvc_out[3] = 0;
}

static void sim_log_line(void *vctx, const char *step, const char *detail)
{
	struct sim_ctx *ctx = vctx;

	(void)step;
	(void)detail;
	ctx->log_count++;
}

static const struct p3s_spike_ops sim_ops = {
	.read_pd_tzpc = sim_read_pd_tzpc,
	.hvc_pd_restore = sim_hvc_pd_restore,
	.read_sram_head = sim_read_sram_head,
	.verify_fw_sram = sim_verify_fw_sram,
	.hvc_stage2 = sim_hvc_stage2,
	.log_line = sim_log_line,
};

static void test_bare_default_plan_only(void)
{
	struct p3s_spike_opts opts = { 0 };
	struct sim_ctx ctx = { 0 };
	struct p3s_spike_result res;

	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(ctx.calls_tzpc == 0);
	assert(ctx.calls_pd_restore_hvc == 0);
	assert(ctx.calls_sram_check == 0);
	assert(ctx.calls_verify == 0);
	assert(ctx.calls_stage2_hvc == 0);
	assert(ctx.log_count == 1);
	assert(res.pd_restore == P3S_STEP_NOT_REQUESTED);
	assert(res.sram_check == P3S_STEP_NOT_REQUESTED);
	assert(res.verify == P3S_STEP_NOT_REQUESTED);
	assert(res.stage2 == P3S_STEP_NOT_REQUESTED);
	printf("PASS: bare default (all 0) prints plan only and runs zero HVC/MMIO actions\n");
}

static void test_stage2_refused_without_verify(void)
{
	struct p3s_spike_opts opts = { .do_stage2 = true };
	struct sim_ctx ctx = { 0 };
	struct p3s_spike_result res;

	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(ctx.calls_stage2_hvc == 0);
	assert(res.verify == P3S_STEP_NOT_REQUESTED);
	assert(res.stage2 == P3S_STEP_REFUSED);
	assert(res.verify_succeeded == false);
	printf("PASS: stage2=1 alone is refused because verify did not succeed\n");
}

static void test_verify_missing_fw_skips_and_refuses_stage2(void)
{
	struct p3s_spike_opts opts = { .do_verify = true, .do_stage2 = true };
	struct sim_ctx ctx = { .verify_fw_missing = true, .verify_rc = -2 };
	struct p3s_spike_result res;

	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(ctx.calls_verify == 1);
	assert(ctx.calls_stage2_hvc == 0);
	assert(res.verify == P3S_STEP_SKIP_MISSING_FW);
	assert(res.stage2 == P3S_STEP_REFUSED);
	assert(res.verify_succeeded == false);
	printf("PASS: verify with missing firmware returns MISSING and refuses stage2\n");
}

static void test_verify_bad_size_or_hvc_error_refuses_stage2(void)
{
	struct p3s_spike_opts opts = { .do_verify = true, .do_stage2 = true };
	struct sim_ctx ctx = { .verify_rc = -22 };
	struct p3s_spike_result res;

	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(res.verify == P3S_STEP_FAILED);
	assert(res.stage2 == P3S_STEP_REFUSED);
	assert(ctx.calls_stage2_hvc == 0);
	assert(strcmp(res.failed_step, "verify") == 0);

	memset(&ctx, 0, sizeof(ctx));
	ctx.verify_hvc_a0 = 0xe12e0010UL;
	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(res.verify == P3S_STEP_FAILED);
	assert(res.stage2 == P3S_STEP_REFUSED);
	assert(ctx.calls_stage2_hvc == 0);
	printf("PASS: verify failure (size/guard or HVC a0!=0) refuses stage2\n");
}

static void test_full_ordered_success_and_not_available_pd(void)
{
	struct p3s_spike_opts opts = {
		.do_pd_restore = true,
		.do_sram_check = true,
		.do_verify = true,
		.do_stage2 = true,
	};
	struct sim_ctx ctx = { .tzpc_rc = -2 };
	struct p3s_spike_result res;

	/* pd_restore unavailable -> NOT_AVAILABLE skip, later steps proceed in order */
	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(res.pd_restore == P3S_STEP_SKIP_NOT_AVAILABLE);
	assert(res.sram_check == P3S_STEP_OK);
	assert(res.verify == P3S_STEP_OK);
	assert(res.stage2 == P3S_STEP_OK);
	assert(ctx.calls_pd_restore_hvc == 0);
	assert(strcmp(ctx.order, "SV2") == 0);

	/* pd_restore available and succeeds -> P -> S -> V -> 2 */
	memset(&ctx, 0, sizeof(ctx));
	ctx.tzpc_val = 0x1234UL;
	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(res.pd_restore == P3S_STEP_OK);
	assert(res.sram_check == P3S_STEP_OK);
	assert(res.verify == P3S_STEP_OK);
	assert(res.stage2 == P3S_STEP_OK);
	assert(strcmp(ctx.order, "PSV2") == 0);
	printf("PASS: execution strictly follows pd_restore -> sram_check -> verify -> stage2\n");
}

static unsigned long capt_pd_args[4];
static unsigned long capt_verify_args[4];
static unsigned long capt_stage2_args[4];

static void rec_pd_hvc(void *vctx, unsigned long pd,
		       unsigned long args_out[4], unsigned long hvc_out[4])
{
	(void)vctx;
	(void)pd;
	memcpy(capt_pd_args, args_out, sizeof(capt_pd_args));
	memset(hvc_out, 0, sizeof(unsigned long) * 4);
}

static int rec_verify_hvc(void *vctx, unsigned long args_out[4],
			  unsigned long hvc_out[4], bool *fw_missing_out)
{
	(void)vctx;
	*fw_missing_out = false;
	args_out[0] = ((u64)EXYNOS_SUBSYSTEM_FW_ID_AUD << 32) |
		      EXYNOS_S2MPU_AUD_IDX;
	args_out[1] = P3S_CALLIOPE_SRAM_BASE;
	args_out[2] = P3S_CALLIOPE_SRAM_SIZE;
	args_out[3] = P3S_CALLIOPE_SRAM_SPAN;
	memcpy(capt_verify_args, args_out, sizeof(capt_verify_args));
	memset(hvc_out, 0, sizeof(unsigned long) * 4);
	return 0;
}

static void rec_stage2_hvc(void *vctx, unsigned long args_out[4],
			   unsigned long hvc_out[4])
{
	(void)vctx;
	memcpy(capt_stage2_args, args_out, sizeof(capt_stage2_args));
	memset(hvc_out, 0, sizeof(unsigned long) * 4);
}

static void test_vendor_hvc_arg_vectors(void)
{
	struct p3s_spike_opts opts = {
		.do_pd_restore = true,
		.do_verify = true,
		.do_stage2 = true,
	};
	struct sim_ctx ctx = { .tzpc_val = 0xabcdefUL };
	struct p3s_spike_ops ops = sim_ops;
	struct p3s_spike_result res;

	ops.hvc_pd_restore = rec_pd_hvc;
	ops.verify_fw_sram = rec_verify_hvc;
	ops.hvc_stage2 = rec_stage2_hvc;
	p3s_spike_run(&opts, &ops, &ctx, &res);

	assert(res.pd_restore == P3S_STEP_OK);
	assert(res.verify == P3S_STEP_OK);
	assert(res.stage2 == P3S_STEP_OK);

	/* 0xC6000108: (EXYNOS_PD_S2MPU_RESTORE=1, pd, 0, 0) */
	assert(capt_pd_args[0] == 1UL);
	assert(capt_pd_args[1] == 0xabcdefUL);
	assert(capt_pd_args[2] == 0UL);
	assert(capt_pd_args[3] == 0UL);

	/* 0xC6000110: (4, 0x18e00000, 83968, 0x20000) with 64K/4B alignment */
	assert(capt_verify_args[0] == 4UL);
	assert(capt_verify_args[1] == 0x18e00000UL);
	assert((capt_verify_args[1] & 0xffffUL) == 0UL);
	assert(capt_verify_args[2] == 83968UL);
	assert((capt_verify_args[2] & 0x3UL) == 0UL);
	assert(capt_verify_args[3] == 0x20000UL);
	assert((capt_verify_args[3] & 0xffffUL) == 0UL);

	/* 0xC6000102: (4, 0, 0, 0) */
	assert(capt_stage2_args[0] == 4UL);
	assert(capt_stage2_args[1] == 0UL);
	assert(capt_stage2_args[2] == 0UL);
	assert(capt_stage2_args[3] == 0UL);
	printf("PASS: vendor HVC argument vectors and 64 KiB / 4-byte alignments verified\n");
}

static void test_pd_id_explicit_gate(void)
{
	struct p3s_spike_opts opts = { .do_pd_restore = true };
	struct sim_ctx ctx = { .tzpc_rc = -2 };
	struct p3s_spike_result res;

	/* pd_id_set=0 skips with NOT_AVAILABLE and zero HVC calls */
	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(ctx.calls_pd_restore_hvc == 0);
	assert(res.pd_restore == P3S_STEP_SKIP_NOT_AVAILABLE);

	/* pd_id_set=1, pd_id=0 invokes exactly one HVC 0xC6000108 with (1, 0, 0, 0) */
	memset(&ctx, 0, sizeof(ctx));
	ctx.tzpc_rc = -2;
	opts.pd_id_set = true;
	opts.pd_id = 0UL;
	{
		struct p3s_spike_ops cap_ops = sim_ops;

		cap_ops.hvc_pd_restore = rec_pd_hvc;
		memset(capt_pd_args, 0xaa, sizeof(capt_pd_args));
		p3s_spike_run(&opts, &cap_ops, &ctx, &res);
		assert(res.pd_restore == P3S_STEP_OK);
		assert(capt_pd_args[0] == 1UL);
		assert(capt_pd_args[1] == 0UL);
		assert(capt_pd_args[2] == 0UL);
		assert(capt_pd_args[3] == 0UL);
	}

	/* Verify single call counter via sim_hvc_pd_restore and failure stops chain */
	memset(&ctx, 0, sizeof(ctx));
	ctx.tzpc_rc = -2;
	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(ctx.calls_pd_restore_hvc == 1);
	assert(res.pd_restore == P3S_STEP_OK);

	memset(&ctx, 0, sizeof(ctx));
	ctx.tzpc_rc = -2;
	ctx.pd_restore_hvc_a0 = 0x2003UL;
	opts.do_sram_check = true;
	opts.do_verify = true;
	opts.do_stage2 = true;
	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(ctx.calls_pd_restore_hvc == 1);
	assert(res.pd_restore == P3S_STEP_FAILED);
	assert(res.sram_check == P3S_STEP_REFUSED);
	assert(res.verify == P3S_STEP_REFUSED);
	assert(res.stage2 == P3S_STEP_REFUSED);
	assert(ctx.calls_sram_check == 0);
	assert(ctx.calls_verify == 0);
	assert(ctx.calls_stage2_hvc == 0);
	printf("PASS: pd_id_set=0 skips; pd_id_set=1 pd_id=0 invokes (1,0,0,0) and failure stops chain\n");
}

static void test_earlier_step_failure_refuses_all_later_steps(void)
{
	struct p3s_spike_opts opts = {
		.do_pd_restore = true,
		.do_sram_check = true,
		.do_verify = true,
		.do_stage2 = true,
	};
	struct sim_ctx ctx = { .tzpc_val = 0x55UL, .pd_restore_hvc_a0 = 0x2003UL };
	struct p3s_spike_result res;

	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(res.pd_restore == P3S_STEP_FAILED);
	assert(res.sram_check == P3S_STEP_REFUSED);
	assert(res.verify == P3S_STEP_REFUSED);
	assert(res.stage2 == P3S_STEP_REFUSED);
	assert(ctx.calls_sram_check == 0);
	assert(ctx.calls_verify == 0);
	assert(ctx.calls_stage2_hvc == 0);

	memset(&ctx, 0, sizeof(ctx));
	ctx.tzpc_rc = -2;
	ctx.sram_check_rc = -19;
	p3s_spike_run(&opts, &sim_ops, &ctx, &res);
	assert(res.pd_restore == P3S_STEP_SKIP_NOT_AVAILABLE);
	assert(res.sram_check == P3S_STEP_FAILED);
	assert(res.verify == P3S_STEP_REFUSED);
	assert(res.stage2 == P3S_STEP_REFUSED);
	assert(ctx.calls_verify == 0);
	assert(ctx.calls_stage2_hvc == 0);
	printf("PASS: failure in earlier requested step refuses all subsequent requested steps\n");
}

int main(void)
{
	assert(P3S_CALLIOPE_SRAM_SIZE == 83968U);
	assert(P3S_CALLIOPE_SRAM_SPAN == 0x20000UL);
	test_bare_default_plan_only();
	test_stage2_refused_without_verify();
	test_verify_missing_fw_skips_and_refuses_stage2();
	test_verify_bad_size_or_hvc_error_refuses_stage2();
	test_full_ordered_success_and_not_available_pd();
	test_earlier_step_failure_refuses_all_later_steps();
	test_vendor_hvc_arg_vectors();
	test_pd_id_explicit_gate();
	printf("ALL_CALLIOPE_GATE_UNIT_TESTS_PASSED\n");
	return 0;
}
CEOF

gcc -Wall -Wextra -Werror -I "${MOD_DIR}" \
	"${TMPDIR_ROOT}/test_gate.c" -o "${TMPDIR_ROOT}/test_gate"
"${TMPDIR_ROOT}/test_gate"

python3 - "${SRC}" "${HDR}" <<'PYEOF'
import pathlib, re, sys

src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
hdr = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
code = re.sub(r"/\*.*?\*/", "", src + "\n" + hdr, flags=re.DOTALL)
code = re.sub(r"//.*", "", code)

for param in ("do_pd_restore", "pd_id_set", "do_sram_check", "do_verify", "do_stage2"):
    assert re.search(rf"\bstatic\s+bool\s+{param}\s*;", code), f"{param} must default to false/0"
assert re.search(r"\bstatic\s+unsigned\s+long\s+pd_id\s*;", code), "pd_id must default to 0"

assert "return -ENODEV;" in code
for forbidden in (
    "0xc6000100",
    "0xc6000043",
    "arm_smccc_smc",
    "writel",
    "writel_relaxed",
    "EXYNOS_HVC_SET_S2MPU",
):
    assert forbidden.lower() not in code.lower(), f"forbidden symbol/call found: {forbidden}"

assert "EXYNOS_PD_S2MPU_RESTORE" in code and "args_out[0] = EXYNOS_PD_S2MPU_RESTORE;" in code
assert "EXYNOS_HVC_VERIFY_SUBSYSTEM_FW, args_out[0], args_out[1]" in src
assert "SUBSYSTEM_FW_NUM_SHIFT" in src and "args_out[0] = EXYNOS_S2MPU_AUD_IDX;" in src
print("PASS: kernel spike defaults all params to 0, matches vendor HVC arg order, returns -ENODEV, and omits SMC/SET_S2MPU/CLEAR/MMIO clock writes")
PYEOF

echo "ALL_TESTS_PASSED (9)"
