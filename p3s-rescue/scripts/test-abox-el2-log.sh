#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only C regression test suite exercising the shared HARX EL2 log
# parsing and no-progress state machine in
# p3s-rescue/modules/p3s_abox_probe/p3s_el2_log.h (#60).
#
# Compiles a host userspace test binary directly against p3s_el2_log.h
# (using -Wall -Wextra -Werror) so tests execute the identical parsing and
# decision code used by p3s_abox_probe.ko.
#
# Usage:
#   p3s-rescue/scripts/test-abox-el2-log.sh

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
MOD_DIR=$(cd -- "${SCRIPT_DIR}/../modules/p3s_abox_probe" && pwd)
HDR="${MOD_DIR}/p3s_el2_log.h"
SRC="${MOD_DIR}/p3s_abox_probe.c"

TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-el2-log.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

[ -f "${HDR}" ] || { echo "FAIL: missing ${HDR}" >&2; exit 1; }
command -v gcc >/dev/null 2>&1 || { echo "FAIL: gcc not found" >&2; exit 1; }

cat > "${TMPDIR_ROOT}/test_el2_log.c" <<'CEOF'
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "p3s_el2_log.h"

#define MAX_FIXTURE_PAGES 128

struct test_ctx {
	unsigned int num_pages;
	const char *pages[MAX_FIXTURE_PAGES];
	char owned[MAX_FIXTURE_PAGES][4096];
	unsigned long a0_vals[MAX_FIXTURE_PAGES];
	int rc_vals[MAX_FIXTURE_PAGES];
	unsigned int calls;
	unsigned int emitted_count;
	char first_lines[16][EXYNOS_EL2_LOG_LINE_BUF_LEN];
	char last_line[EXYNOS_EL2_LOG_LINE_BUF_LEN];
};

static int test_read_page(void *vctx, unsigned int page_idx, void *buf,
			  size_t page_size, unsigned long *a0_out)
{
	struct test_ctx *ctx = vctx;

	ctx->calls++;
	if (page_idx >= ctx->num_pages) {
		*a0_out = 0;
		return 0;
	}
	*a0_out = ctx->a0_vals[page_idx];
	if (ctx->pages[page_idx]) {
		size_t n = strlen(ctx->pages[page_idx]);

		if (n >= page_size)
			n = page_size - 1;
		memcpy(buf, ctx->pages[page_idx], n);
	}
	return ctx->rc_vals[page_idx];
}

static void test_emit_line(void *vctx, unsigned int line_idx, const char *line)
{
	struct test_ctx *ctx = vctx;

	if (line_idx < 16)
		snprintf(ctx->first_lines[line_idx], EXYNOS_EL2_LOG_LINE_BUF_LEN,
			 "%s", line);
	snprintf(ctx->last_line, sizeof(ctx->last_line), "%s", line);
	ctx->emitted_count++;
}

static void run_case(const struct p3s_el2_log_opts *opts, struct test_ctx *ctx,
		     struct p3s_el2_log_result *res)
{
	static char cur[4096];
	static char prev[4096];

	p3s_el2_collect_logs(opts, test_read_page, test_emit_line, ctx, cur,
			     opts->full_mode ? prev : NULL, res);
}

static void test_classifier_cases(void)
{
	assert(p3s_el2_line_is_self_notice(
		"[ 40409.211016 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called"));
	assert(p3s_el2_line_is_self_notice(
		"[ 40409.211082 : 1] NOTICE: exynos_get_el2_log called"));
	assert(p3s_el2_line_is_self_notice(
		"NOTICE:   exynos_set_el2_log: exynos_get_el2_log called  "));
	assert(p3s_el2_line_is_self_notice(
		"[   0.000001 : 0] exynos_get_el2_log called"));

	assert(!p3s_el2_line_is_self_notice(
		"[     2.246605 : 0] NOTICE:  [Plug-in] TEXT section - start : 0xc1401000"));
	assert(!p3s_el2_line_is_self_notice(
		"[ 40409.211200 : 1] ERROR:  exynos_set_el2_log: exynos_get_el2_log called err=1"));
	assert(!p3s_el2_line_is_self_notice(
		"[] NOTICE: exynos_set_el2_log: exynos_get_el2_log called"));
	assert(!p3s_el2_line_is_self_notice(
		"[ 40409.211200 : 1] NOTICE:  pd_desc: S2MPU PD bitmap - 18e1c00079ed5"));
	printf("PASS: self-notice classifier handles timestamps, variants, and non-notice payloads\n");
}

static void test_timestamp_varying_self_notices(void)
{
	struct test_ctx ctx;
	struct p3s_el2_log_opts opts = {
		.full_mode = true,
		.max_pages = EXYNOS_EL2_LOG_FULL_MAX_PAGES,
		.max_lines = EXYNOS_EL2_LOG_FULL_MAX_LINES,
		.max_dmesg_bytes = EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT,
		.page_size = 4096,
	};
	struct p3s_el2_log_result res;
	unsigned int i;

	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 64;
	for (i = 0; i < 64; i++) {
		snprintf(ctx.owned[i], sizeof(ctx.owned[i]),
			 "[ 40409.%06u : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n",
			 211016 + i * 42);
		ctx.pages[i] = ctx.owned[i];
	}

	run_case(&opts, &ctx, &res);
	assert(ctx.calls == 2);
	assert(res.hvc_calls == 2);
	assert(res.pages_read == 1);
	assert(res.lines_emitted == 1);
	assert(res.meaningful_lines == 0);
	assert(res.self_notice_lines == 1);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_self_notice_loop") == 0);
	printf("PASS: timestamp-varying self-notices stop on 2nd consecutive noise page (%u HVC calls)\n",
	       res.hvc_calls);
}

static void test_mixed_meaningful_lines_not_suppressed(void)
{
	struct test_ctx ctx;
	struct p3s_el2_log_opts opts = {
		.full_mode = true,
		.max_pages = EXYNOS_EL2_LOG_FULL_MAX_PAGES,
		.max_lines = EXYNOS_EL2_LOG_FULL_MAX_LINES,
		.max_dmesg_bytes = EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT,
		.page_size = 4096,
	};
	struct p3s_el2_log_result res;

	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 5;
	ctx.pages[0] = "[ 100.000001 : 0] NOTICE: real event one\n"
		       "[ 100.000050 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n";
	ctx.pages[1] = "[ 101.000001 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n";
	ctx.pages[2] = "[ 102.000001 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n"
		       "[ 102.000020 : 0] ERROR: S2MPU fault at 0x90e050000\n";
	ctx.pages[3] = "[ 103.000001 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n";
	ctx.pages[4] = "[ 104.000001 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n";

	run_case(&opts, &ctx, &res);
	assert(ctx.calls == 5);
	assert(res.pages_read == 4);
	assert(res.meaningful_lines == 2);
	assert(res.self_notice_lines == 4);
	assert(res.lines_emitted == 6);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_self_notice_loop") == 0);
	assert(strstr(ctx.first_lines[0], "real event one") != NULL);
	assert(strstr(ctx.first_lines[4], "S2MPU fault at 0x90e050000") != NULL);
	printf("PASS: mixed pages preserve all meaningful records across transient noise before stopping\n");
}

static void test_mixed_repeated_no_progress(void)
{
	struct test_ctx ctx;
	struct p3s_el2_log_opts opts = {
		.full_mode = true,
		.max_pages = EXYNOS_EL2_LOG_FULL_MAX_PAGES,
		.max_lines = EXYNOS_EL2_LOG_FULL_MAX_LINES,
		.max_dmesg_bytes = EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT,
		.page_size = 4096,
	};
	struct p3s_el2_log_result res;

	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 3;
	ctx.pages[0] = "[ 2.000000 : 0] NOTICE: H-Arx Start\n"
		       "[ 10.000001 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n";
	ctx.pages[1] = "[ 2.000000 : 0] NOTICE: H-Arx Start\n"
		       "[ 10.000099 : 1] NOTICE:  exynos_set_el2_log: exynos_get_el2_log called\n";
	ctx.pages[2] = "[ 2.000000 : 0] NOTICE: NEW\n";

	run_case(&opts, &ctx, &res);
	assert(res.hvc_calls == 2);
	assert(res.pages_read == 1);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_no_progress") == 0);
	printf("PASS: fixed meaningful head with varying self-notice timestamp stops as incomplete_no_progress\n");
}

static void test_empty_and_identical_pages(void)
{
	struct test_ctx ctx;
	struct p3s_el2_log_opts opts = {
		.full_mode = true,
		.max_pages = EXYNOS_EL2_LOG_FULL_MAX_PAGES,
		.max_lines = EXYNOS_EL2_LOG_FULL_MAX_LINES,
		.max_dmesg_bytes = EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT,
		.page_size = 4096,
	};
	struct p3s_el2_log_result res;

	/* Empty after 1st page */
	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 2;
	ctx.pages[0] = "[ 2.0 : 0] NOTICE: boot line\n";
	ctx.pages[1] = "   \n\t\n";
	run_case(&opts, &ctx, &res);
	assert(res.hvc_calls == 2);
	assert(res.pages_read == 1);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_empty_page") == 0);

	/* Byte-identical 2nd page */
	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 2;
	ctx.pages[0] = "[ 2.0 : 0] NOTICE: static line\n";
	ctx.pages[1] = "[ 2.0 : 0] NOTICE: static line\n";
	run_case(&opts, &ctx, &res);
	assert(res.hvc_calls == 2);
	assert(res.pages_read == 1);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_identical_page") == 0);
	printf("PASS: empty and identical consecutive pages stop with distinct incomplete reasons\n");
}

static void test_caps_and_errors(void)
{
	struct test_ctx ctx;
	struct p3s_el2_log_opts opts = {
		.full_mode = true,
		.max_pages = EXYNOS_EL2_LOG_FULL_MAX_PAGES,
		.max_lines = EXYNOS_EL2_LOG_FULL_MAX_LINES,
		.max_dmesg_bytes = EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT,
		.page_size = 4096,
	};
	struct p3s_el2_log_result res;
	unsigned int i;

	/* 1. Page/byte cap (64 pages) */
	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 64;
	for (i = 0; i < 64; i++) {
		snprintf(ctx.owned[i], sizeof(ctx.owned[i]),
			 "[ %u.0 : 0] NOTICE: unique_%u\n", i, i);
		ctx.pages[i] = ctx.owned[i];
	}
	run_case(&opts, &ctx, &res);
	assert(res.pages_read == 64);
	assert(res.bytes_copied == 64U * 4096U);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_byte_cap") == 0);

	/* 2. Dmesg budget cap before ring wrap */
	opts.max_dmesg_bytes = 512;
	run_case(&opts, &ctx, &res);
	assert(res.page_truncated == true);
	assert(res.complete == false);
	assert(res.dmesg_bytes_emitted <= 512);
	assert(strcmp(res.stop_reason, "incomplete_dmesg_budget_cap") == 0);

	/* 3. Line cap (4096 lines) */
	opts.max_dmesg_bytes = 0; /* test line cap explicitly without byte budget */
	opts.max_pages = 128;
	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 80;
	for (i = 0; i < 80; i++) {
		size_t off = 0;
		unsigned int j;

		for (j = 0; j < 60; j++) {
			off += snprintf(ctx.owned[i] + off,
					sizeof(ctx.owned[i]) - off,
					"[ %u.0 : 0] NOTICE: row_%u_%u\n",
					i, i, j);
		}
		ctx.pages[i] = ctx.owned[i];
	}
	run_case(&opts, &ctx, &res);
	assert(res.lines_emitted == EXYNOS_EL2_LOG_FULL_MAX_LINES);
	assert(res.page_truncated == true);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_line_cap") == 0);

	/* 4. HVC error */
	opts.max_pages = EXYNOS_EL2_LOG_FULL_MAX_PAGES;
	opts.max_dmesg_bytes = EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT;
	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 2;
	ctx.pages[0] = "[ 2.0 : 0] NOTICE: ok\n";
	ctx.a0_vals[0] = 0;
	ctx.pages[1] = "[ 2.1 : 0] NOTICE: ignored\n";
	ctx.a0_vals[1] = 0xe12e0010UL;
	run_case(&opts, &ctx, &res);
	assert(res.hvc_calls == 2);
	assert(res.pages_read == 1);
	assert(res.last_a0 == 0xe12e0010UL);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_hvc_error") == 0);
	printf("PASS: byte cap, dmesg budget cap, line cap (4096), and HVC errors stop cleanly\n");
}

static void test_single_page_mode_unchanged(void)
{
	struct test_ctx ctx;
	struct p3s_el2_log_opts opts = {
		.full_mode = false,
		.max_pages = 1,
		.max_lines = EXYNOS_EL2_LOG_SINGLE_MAX_LINES,
		.max_dmesg_bytes = 0,
		.page_size = 4096,
	};
	struct p3s_el2_log_result res;
	size_t off = 0;
	unsigned int j;

	/* 30 lines on single page -> truncated at 24 lines, strictly 1 HVC call */
	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 2;
	for (j = 0; j < 30; j++) {
		off += snprintf(ctx.owned[0] + off, sizeof(ctx.owned[0]) - off,
				"[ 2.%06u : 0] NOTICE: boot_line_%u\n", j, j);
	}
	ctx.pages[0] = ctx.owned[0];
	ctx.pages[1] = "[ 3.0 : 0] NOTICE: must_not_be_read\n";

	run_case(&opts, &ctx, &res);
	assert(ctx.calls == 1);
	assert(res.pages_read == 1);
	assert(res.lines_emitted == 24);
	assert(res.page_truncated == true);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_single_page_line_cap") == 0);

	/* <=24 lines on single page -> still complete=false */
	memset(&ctx, 0, sizeof(ctx));
	ctx.num_pages = 1;
	ctx.pages[0] = "[ 2.0 : 0] NOTICE: short_line\n";
	run_case(&opts, &ctx, &res);
	assert(ctx.calls == 1);
	assert(res.pages_read == 1);
	assert(res.lines_emitted == 1);
	assert(res.page_truncated == false);
	assert(res.complete == false);
	assert(strcmp(res.stop_reason, "incomplete_single_page_limit") == 0);
	printf("PASS: single-page mode stays bounded to 1 HVC call, <=24 lines, and never claims complete\n");
}

int main(void)
{
	test_classifier_cases();
	test_timestamp_varying_self_notices();
	test_mixed_meaningful_lines_not_suppressed();
	test_mixed_repeated_no_progress();
	test_empty_and_identical_pages();
	test_caps_and_errors();
	test_single_page_mode_unchanged();
	printf("ALL_EL2_LOG_UNIT_TESTS_PASSED\n");
	return 0;
}
CEOF

gcc -Wall -Wextra -Werror -I "${MOD_DIR}" \
	"${TMPDIR_ROOT}/test_el2_log.c" -o "${TMPDIR_ROOT}/test_el2_log"
"${TMPDIR_ROOT}/test_el2_log"

# Verify kernel module caller invariants: arg2=0 (never CLEAR=1), defaults 0, no grant HVC calls.
python3 - "${SRC}" <<'PYEOF'
import pathlib, re, sys

src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
code = re.sub(r"/\*.*?\*/", "", src, flags=re.DOTALL)
code = re.sub(r"//.*", "", code)
m = re.search(
    r"arm_smccc_hvc\s*\(\s*EXYNOS_HVC_GET_EL2_LOG_BUF\s*,([^;]+);",
    code,
    re.DOTALL,
)
assert m, "EXYNOS_HVC_GET_EL2_LOG_BUF call not found"
args = [a.strip() for a in m.group(1).split(",")]
assert len(args) >= 3 and args[1] == "0", f"expected arg2=0, got {args!r}"
assert "EL2_LOG_BUFFER_CLEAR" not in code
for forb in ("0xc6000102", "0xc6000110", "0xc6000108", "REQUEST_FW_STAGE2_AP", "VERIFY_SUBSYSTEM_FW"):
    assert forb.lower() not in code.lower(), f"unexpected call {forb}"
print("PASS: kernel caller uses arg2=0 (never CLEAR) and avoids forbidden state-changing HVCs")
PYEOF

echo "ALL_TESTS_PASSED (8)"
