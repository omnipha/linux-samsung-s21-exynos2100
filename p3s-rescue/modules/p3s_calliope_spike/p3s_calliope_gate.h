/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Shared opt-in step sequencing and fail-closed gating logic for
 * p3s_calliope_spike (#60). Compiled directly in both the ephemeral kernel
 * module and host-only C regression tests.
 */

#ifndef P3S_CALLIOPE_GATE_H
#define P3S_CALLIOPE_GATE_H

#ifdef __KERNEL__
#include <linux/kernel.h>
#include <linux/types.h>
#else
#include <stdbool.h>
#include <stddef.h>
typedef unsigned int u32;
typedef unsigned long long u64;
#endif

#define EXYNOS_HVC_REQUEST_FW_STAGE2_AP		0xc6000102UL
#define EXYNOS_HVC_BACKUP_RESTORE_S2MPU		0xc6000108UL
#define EXYNOS_HVC_VERIFY_SUBSYSTEM_FW		0xc6000110UL

#define EXYNOS_PD_S2MPU_RESTORE			1UL
#define EXYNOS_S2MPU_AUD_IDX			4UL
#define EXYNOS_SUBSYSTEM_FW_ID_AUD		0UL

#define P3S_CALLIOPE_SRAM_BASE			0x18e00000UL
#define P3S_CALLIOPE_SRAM_SIZE			83968U
#define P3S_CALLIOPE_SRAM_SPAN			0x20000UL

enum p3s_spike_step_status {
	P3S_STEP_NOT_REQUESTED = 0,
	P3S_STEP_OK,
	P3S_STEP_SKIP_NOT_AVAILABLE,
	P3S_STEP_SKIP_MISSING_FW,
	P3S_STEP_FAILED,
	P3S_STEP_REFUSED,
};

struct p3s_spike_opts {
	bool do_pd_restore;
	bool pd_id_set;
	unsigned long pd_id;
	bool do_sram_check;
	bool do_verify;
	bool do_stage2;
};

struct p3s_spike_result {
	enum p3s_spike_step_status pd_restore;
	enum p3s_spike_step_status sram_check;
	enum p3s_spike_step_status verify;
	enum p3s_spike_step_status stage2;
	bool earlier_failed;
	bool verify_succeeded;
	const char *failed_step;
};

struct p3s_spike_ops {
	int (*read_pd_tzpc)(void *ctx, unsigned long *tzpc_out);
	void (*hvc_pd_restore)(void *ctx, unsigned long tzpc,
			       unsigned long args_out[4],
			       unsigned long hvc_out[4]);
	int (*read_sram_head)(void *ctx, u32 words[4]);
	int (*verify_fw_sram)(void *ctx, unsigned long args_out[4],
			      unsigned long hvc_out[4],
			      bool *fw_missing_out);
	void (*hvc_stage2)(void *ctx, unsigned long args_out[4],
			   unsigned long hvc_out[4]);
	void (*log_line)(void *ctx, const char *step, const char *detail);
};

static inline const char *p3s_spike_status_str(enum p3s_spike_step_status st)
{
	switch (st) {
	case P3S_STEP_NOT_REQUESTED:
		return "not_requested";
	case P3S_STEP_OK:
		return "ok";
	case P3S_STEP_SKIP_NOT_AVAILABLE:
		return "NOT_AVAILABLE";
	case P3S_STEP_SKIP_MISSING_FW:
		return "MISSING";
	case P3S_STEP_FAILED:
		return "failed";
	case P3S_STEP_REFUSED:
		return "refused";
	default:
		return "unknown";
	}
}

static inline void p3s_spike_run(const struct p3s_spike_opts *opts,
				 const struct p3s_spike_ops *ops,
				 void *ctx, struct p3s_spike_result *res)
{
	unsigned long args[4];
	unsigned long hres[4];

	res->pd_restore = P3S_STEP_NOT_REQUESTED;
	res->sram_check = P3S_STEP_NOT_REQUESTED;
	res->verify = P3S_STEP_NOT_REQUESTED;
	res->stage2 = P3S_STEP_NOT_REQUESTED;
	res->earlier_failed = false;
	res->verify_succeeded = false;
	res->failed_step = "none";

	if (!opts->do_pd_restore && !opts->do_sram_check &&
	    !opts->do_verify && !opts->do_stage2) {
		if (ops->log_line)
			ops->log_line(ctx, "plan", "plan-only mode: no opt-in steps enabled");
		return;
	}

	if (opts->do_pd_restore) {
		unsigned long tzpc = 0;
		int pd_rc = -1;

		if (opts->pd_id_set) {
			tzpc = opts->pd_id;
			pd_rc = 0;
		} else if (ops->read_pd_tzpc) {
			pd_rc = ops->read_pd_tzpc(ctx, &tzpc);
		}

		if (pd_rc != 0) {
			res->pd_restore = P3S_STEP_SKIP_NOT_AVAILABLE;
			if (ops->log_line)
				ops->log_line(ctx, "pd_restore",
					      "NOT_AVAILABLE (pd_id_set=0 and no readable pd_aud post-SMC pd; skip HVC 0xC6000108, no SMC)");
		} else {
			args[0] = EXYNOS_PD_S2MPU_RESTORE;
			args[1] = tzpc;
			args[2] = 0;
			args[3] = 0;
			hres[0] = 0;
			hres[1] = 0;
			hres[2] = 0;
			hres[3] = 0;
			ops->hvc_pd_restore(ctx, tzpc, args, hres);
			if (hres[0] != 0) {
				res->pd_restore = P3S_STEP_FAILED;
				res->earlier_failed = true;
				res->failed_step = "pd_restore";
			} else {
				res->pd_restore = P3S_STEP_OK;
			}
		}
	}

	if (opts->do_sram_check) {
		if (res->earlier_failed) {
			res->sram_check = P3S_STEP_REFUSED;
			if (ops->log_line)
				ops->log_line(ctx, "sram_check",
					      "REFUSED (prior requested step failed)");
		} else {
			u32 words[4] = { 0, 0, 0, 0 };

			if (!ops->read_sram_head ||
			    ops->read_sram_head(ctx, words) != 0) {
				res->sram_check = P3S_STEP_FAILED;
				res->earlier_failed = true;
				res->failed_step = "sram_check";
			} else {
				res->sram_check = P3S_STEP_OK;
			}
		}
	}

	if (opts->do_verify) {
		if (res->earlier_failed) {
			res->verify = P3S_STEP_REFUSED;
			if (ops->log_line)
				ops->log_line(ctx, "verify",
					      "REFUSED (prior requested step failed)");
		} else {
			bool fw_missing = false;
			int rc;

			args[0] = 0;
			args[1] = 0;
			args[2] = 0;
			args[3] = 0;
			hres[0] = 0;
			hres[1] = 0;
			hres[2] = 0;
			hres[3] = 0;
			rc = ops->verify_fw_sram ?
			     ops->verify_fw_sram(ctx, args, hres, &fw_missing) :
			     -1;
			if (fw_missing) {
				res->verify = P3S_STEP_SKIP_MISSING_FW;
			} else if (rc != 0 || hres[0] != 0) {
				res->verify = P3S_STEP_FAILED;
				res->earlier_failed = true;
				res->failed_step = "verify";
			} else {
				res->verify = P3S_STEP_OK;
				res->verify_succeeded = true;
			}
		}
	}

	if (opts->do_stage2) {
		if (res->earlier_failed) {
			res->stage2 = P3S_STEP_REFUSED;
			if (ops->log_line)
				ops->log_line(ctx, "stage2",
					      "REFUSED (prior requested step failed)");
		} else if (!res->verify_succeeded) {
			res->stage2 = P3S_STEP_REFUSED;
			if (ops->log_line)
				ops->log_line(ctx, "stage2",
					      "REFUSED (verify did not succeed in this insmod)");
		} else {
			args[0] = EXYNOS_S2MPU_AUD_IDX;
			args[1] = 0;
			args[2] = 0;
			args[3] = 0;
			hres[0] = 0;
			hres[1] = 0;
			hres[2] = 0;
			hres[3] = 0;
			ops->hvc_stage2(ctx, args, hres);
			if (hres[0] != 0) {
				res->stage2 = P3S_STEP_FAILED;
				res->earlier_failed = true;
				res->failed_step = "stage2";
			} else {
				res->stage2 = P3S_STEP_OK;
			}
		}
	}
}

#endif /* P3S_CALLIOPE_GATE_H */
