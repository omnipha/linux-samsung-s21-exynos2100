// SPDX-License-Identifier: GPL-2.0-only
/*
 * Ephemeral, read-only / reversible diagnostic probe for Exynos 2100 (p3s)
 * ABOX/UAIF2/S2MPU state on running v83+ kernels (#60).
 *
 * Never built into boot.img. Returns -ENODEV at the end of init so nothing
 * remains loaded in the kernel. Never force-enables power domains or clocks
 * (see #65/#66/#67 and v63-v66/v69/v75-v77 hang/bootloop history).
 */

#define pr_fmt(fmt) "p3s_abox_probe: " fmt

#include <linux/arm-smccc.h>
#include <linux/device.h>
#include <linux/gfp.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/pm_runtime.h>
#include <linux/sizes.h>
#include <linux/string.h>

#include "p3s_el2_log.h"

#define EXYNOS_HVC_GET_HARX_INFO		0xc6000020UL
#define EXYNOS_HVC_GET_EL2_LOG_BUF		0xc6000043UL
#define EXYNOS_HVC_SET_S2MPU			0xc6000100UL
#define EXYNOS_HVC_GET_S2MPU_PD_BITMAP		0xc6000109UL
#define EXYNOS_HVC_CHECK_STAGE2_ENABLE		0xc6000120UL
#define EXYNOS_HVC_CHECK_S2MPU_ENABLE		0xc6000121UL
#define EXYNOS_HARX_INFO_VERSION		0UL
#define EXYNOS_HARX_INFO_BASE			1UL
#define EXYNOS_HARX_INFO_SIZE			2UL
#define EXYNOS_HARX_INFO_RAM_LOG_BASE		3UL
#define EXYNOS_HARX_INFO_RAM_LOG_SIZE		4UL
#define EXYNOS_S2MPU_AUD_IDX			4UL

#ifdef CONFIG_LOG_BUF_SHIFT
#define P3S_EL2_DMESG_BUDGET ((size_t)1U << (CONFIG_LOG_BUF_SHIFT - 1))
#else
#define P3S_EL2_DMESG_BUDGET EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT
#endif
#define EXYNOS_S2MPU_NO_ACCESS		0UL
#define EXYNOS_S2MPU_READ_WRITE		3UL
#define EXYNOS_S2MPU_GRANULE		SZ_32K
#define EXYNOS_S2MPU_AUD_INST_BIT	26

#define PD_AUD_PMU_BASE			0x15861880UL
#define PD_AUD_PMU_SIZE			0x10UL
#define PD_AUD_CFG_OFF			0x00UL
#define PD_AUD_STS_OFF			0x04UL
#define PD_AUD_PWR_ON_BIT		BIT(0)

#define CMU_AUD_BASE			0x18c00000UL
#define CMU_AUD_SIZE			0x4000UL
#define CMU_AUD_CTRL_OPT		0x0800UL
#define CMU_AUD_MUX_UAIF2		0x1014UL
#define CMU_AUD_DIV_UAIF2		0x1834UL
#define CMU_AUD_GAT_ABOX_ACLK		0x2010UL
#define CMU_AUD_GAT_ABOX_ACLK_IRQ	0x2014UL
#define CMU_AUD_GAT_ABOX_BCLK_UAIF2	0x2028UL
#define CMU_AUD_GAT_LHM_AXI_P		0x2058UL
#define CMU_AUD_GAT_RSTNSYNC_UAIF2	0x20a0UL
#define CMU_AUD_GAT_ABOX_XCLK		0x20d4UL
#define CMU_AUD_QCH_ABOX_ACLK		0x301cUL
#define CMU_AUD_QCH_ABOX_BCLK2		0x3028UL
#define CMU_AUD_GATE_ENABLE_BIT		BIT(21)

#define SYSREG_AUD_BASE			0x18c10000UL
#define SYSREG_AUD_SIZE			0x200UL
#define SYSREG_AUD_BUS_DRCG_EN		0x0104UL
#define SYSREG_AUD_MEMCLK		0x0108UL

#define ABOX_SFR_BASE			0x18c50000UL
#define ABOX_SFR_PAGE_SIZE		0x1000UL
#define ABOX_UAIF2_OFF			0x0c20UL

static bool probe_write;
module_param(probe_write, bool, 0444);
MODULE_PARM_DESC(probe_write,
		 "Allow compiled single-register test write (default 0 = read-only)");

static bool probe_s2mpu_rw;
module_param(probe_s2mpu_rw, bool, 0444);
MODULE_PARM_DESC(probe_s2mpu_rw,
		 "Run reversible RW + NO_ACCESS grant check if NO_ACCESS succeeds (default 0)");

static bool probe_el2_log;
module_param(probe_el2_log, bool, 0444);
MODULE_PARM_DESC(probe_el2_log,
		 "Bounded single-page HVC 0xC6000043 (arg2=0) EL2 log read (max 24 lines; may affect EL2 log/cursor; default 0)");

static bool probe_el2_log_full;
module_param(probe_el2_log_full, bool, 0444);
MODULE_PARM_DESC(probe_el2_log_full,
		 "Bounded best-effort HVC 0xC6000043 (arg2=0) EL2 log snapshot up to caps; may affect EL2 log/cursor; incomplete (default 0)");

struct p3s_el2_kern_ctx {
	phys_addr_t pa;
	bool first_logged;
};

static bool p3s_pa_in_dram_zone(phys_addr_t pa, size_t size)
{
	return (pa >= 0x80000000ULL && pa + size <= 0x100000000ULL) ||
	       (pa >= 0x880000000ULL && pa + size <= 0xc00000000ULL);
}

static int p3s_el2_kern_read_page(void *vctx, unsigned int page_idx,
				  void *buf, size_t page_size,
				  unsigned long *a0_out)
{
	struct p3s_el2_kern_ctx *ctx = vctx;
	struct arm_smccc_res res = {};

	(void)page_idx;
	(void)buf;
	(void)page_size;

	/* Ensure zero-fill in page buffer is visible before EL2 writes via pa */
	wmb();
	arm_smccc_hvc(EXYNOS_HVC_GET_EL2_LOG_BUF, (unsigned long)ctx->pa,
		      0, 0, 0, 0, 0, 0, &res);
	*a0_out = res.a0;

	if (!ctx->first_logged) {
		pr_info("hvc get_el2_log(0x%lx, pa=%pa): a0=0x%lx\n",
			EXYNOS_HVC_GET_EL2_LOG_BUF, &ctx->pa, res.a0);
		ctx->first_logged = true;
	}

	return 0;
}

static void p3s_el2_kern_emit_line(void *vctx, unsigned int line_idx,
				   const char *line)
{
	(void)vctx;
	pr_info("harx_log[%u]: %s\n", line_idx, line);
}

static void p3s_probe_harx_info(void)
{
	struct arm_smccc_res ver = {}, base = {}, sz = {}, lbase = {}, lsz = {};
	struct page *log_page, *prev_page = NULL;
	struct p3s_el2_log_opts opts = {};
	struct p3s_el2_log_result lres = {};
	struct p3s_el2_kern_ctx rctx = {};
	char *buf, *prev_buf = NULL;
	phys_addr_t pa;

	arm_smccc_hvc(EXYNOS_HVC_GET_HARX_INFO, EXYNOS_HARX_INFO_VERSION,
		      0, 0, 0, 0, 0, 0, &ver);
	arm_smccc_hvc(EXYNOS_HVC_GET_HARX_INFO, EXYNOS_HARX_INFO_BASE,
		      0, 0, 0, 0, 0, 0, &base);
	arm_smccc_hvc(EXYNOS_HVC_GET_HARX_INFO, EXYNOS_HARX_INFO_SIZE,
		      0, 0, 0, 0, 0, 0, &sz);
	arm_smccc_hvc(EXYNOS_HVC_GET_HARX_INFO, EXYNOS_HARX_INFO_RAM_LOG_BASE,
		      0, 0, 0, 0, 0, 0, &lbase);
	arm_smccc_hvc(EXYNOS_HVC_GET_HARX_INFO, EXYNOS_HARX_INFO_RAM_LOG_SIZE,
		      0, 0, 0, 0, 0, 0, &lsz);

	pr_info("hvc harx_info(0x%lx): ver=0x%lx base=0x%lx sz=0x%lx log_base=0x%lx log_sz=0x%lx\n",
		EXYNOS_HVC_GET_HARX_INFO,
		ver.a0, base.a0, sz.a0, lbase.a0, lsz.a0);

	if (!probe_el2_log && !probe_el2_log_full)
		return;

	log_page = alloc_page(GFP_KERNEL | __GFP_ZERO);
	if (!log_page) {
		pr_info("hvc get_el2_log: alloc_page failed, skipped\n");
		return;
	}

	pa = page_to_phys(log_page);
	if (!p3s_pa_in_dram_zone(pa, PAGE_SIZE)) {
		pr_info("hvc get_el2_log: pa=%pa outside DRAM zone, skipped\n",
			&pa);
		__free_page(log_page);
		return;
	}

	if (probe_el2_log_full) {
		prev_page = alloc_page(GFP_KERNEL | __GFP_ZERO);
		if (!prev_page) {
			pr_info("hvc get_el2_log_full: prev alloc_page failed, skipped\n");
			__free_page(log_page);
			return;
		}
		prev_buf = page_address(prev_page);
		opts.full_mode = true;
		opts.max_pages = EXYNOS_EL2_LOG_FULL_MAX_PAGES;
		opts.max_lines = EXYNOS_EL2_LOG_FULL_MAX_LINES;
		opts.max_dmesg_bytes = P3S_EL2_DMESG_BUDGET;
	} else {
		opts.full_mode = false;
		opts.max_pages = 1;
		opts.max_lines = EXYNOS_EL2_LOG_SINGLE_MAX_LINES;
		opts.max_dmesg_bytes = 0;
	}
	opts.page_size = PAGE_SIZE;

	rctx.pa = pa;
	buf = page_address(log_page);
	p3s_el2_collect_logs(&opts, p3s_el2_kern_read_page,
			     p3s_el2_kern_emit_line, &rctx, buf, prev_buf,
			     &lres);

	if (!lres.lines_emitted && lres.last_a0 == 0)
		pr_info("harx_log: empty\n");
	if (probe_el2_log_full) {
		pr_info("hvc get_el2_log_full: summary complete=%u pages=%u hvc_calls=%u lines=%u meaningful=%u self_notices=%u bytes=%zu dmesg_est=%zu truncated=%u last_a0=0x%lx stop=%s\n",
			lres.complete, lres.pages_read, lres.hvc_calls,
			lres.lines_emitted, lres.meaningful_lines,
			lres.self_notice_lines, lres.bytes_copied,
			lres.dmesg_bytes_emitted, lres.page_truncated,
			lres.last_a0, lres.stop_reason);
	} else {
		pr_info("hvc get_el2_log_single: summary complete=%u pages=%u hvc_calls=%u lines=%u meaningful=%u self_notices=%u truncated=%u last_a0=0x%lx stop=%s\n",
			lres.complete, lres.pages_read, lres.hvc_calls,
			lres.lines_emitted, lres.meaningful_lines,
			lres.self_notice_lines, lres.page_truncated,
			lres.last_a0, lres.stop_reason);
	}

	if (prev_page)
		__free_page(prev_page);
	__free_page(log_page);
}

static void p3s_probe_hvc_queries(void)
{
	struct arm_smccc_res res = {};
	struct page *scratch;
	unsigned int order;
	phys_addr_t pa = 0;

	p3s_probe_harx_info();

	arm_smccc_hvc(EXYNOS_HVC_CHECK_STAGE2_ENABLE,
		      0, 0, 0, 0, 0, 0, 0, &res);
	pr_info("hvc stage2_enable(0x%lx): a0=0x%lx\n",
		EXYNOS_HVC_CHECK_STAGE2_ENABLE, res.a0);

	arm_smccc_hvc(EXYNOS_HVC_CHECK_S2MPU_ENABLE,
		      0, 0, 0, 0, 0, 0, 0, &res);
	pr_info("hvc s2mpu_enable(0x%lx): a0=0x%lx aud_bit26=%u\n",
		EXYNOS_HVC_CHECK_S2MPU_ENABLE, res.a0,
		!!(res.a0 & BIT_ULL(EXYNOS_S2MPU_AUD_INST_BIT)));

	arm_smccc_hvc(EXYNOS_HVC_GET_S2MPU_PD_BITMAP,
		      0, 0, 0, 0, 0, 0, 0, &res);
	pr_info("hvc pd_bitmap(0x%lx): a0=0x%lx\n",
		EXYNOS_HVC_GET_S2MPU_PD_BITMAP, res.a0);

	/* Query SET_S2MPU(idx=4 "AUD") without granting DMA or calling 0xC6000110/102 */
	arm_smccc_hvc(EXYNOS_HVC_SET_S2MPU, EXYNOS_S2MPU_AUD_IDX,
		      0, 0, EXYNOS_S2MPU_NO_ACCESS, 0, 0, 0, &res);
	pr_info("hvc set_s2mpu_zero(0x%lx, idx=%lu): a0=0x%lx a1=0x%lx a2=0x%lx a3=0x%lx\n",
		EXYNOS_HVC_SET_S2MPU, EXYNOS_S2MPU_AUD_IDX,
		res.a0, res.a1, res.a2, res.a3);

	order = get_order(EXYNOS_S2MPU_GRANULE);
	scratch = alloc_pages(GFP_KERNEL | __GFP_ZERO, order);
	if (!scratch) {
		pr_info("hvc set_s2mpu_noaccess: alloc_pages failed, skipped\n");
		return;
	}

	pa = page_to_phys(scratch);
	if (!IS_ALIGNED(pa, EXYNOS_S2MPU_GRANULE) ||
	    !p3s_pa_in_dram_zone(pa, EXYNOS_S2MPU_GRANULE)) {
		pr_info("hvc set_s2mpu_noaccess: scratch pa=%pa outside S2MPU range, skipped\n",
			&pa);
		__free_pages(scratch, order);
		return;
	}

	arm_smccc_hvc(EXYNOS_HVC_SET_S2MPU, EXYNOS_S2MPU_AUD_IDX,
		      (unsigned long)pa, EXYNOS_S2MPU_GRANULE,
		      EXYNOS_S2MPU_NO_ACCESS, 0, 0, 0, &res);
	pr_info("hvc set_s2mpu_noaccess(idx=%lu, pa=%pa, sz=0x%x): a0=0x%lx a1=0x%lx\n",
		EXYNOS_S2MPU_AUD_IDX, &pa, EXYNOS_S2MPU_GRANULE,
		res.a0, res.a1);

	if (probe_s2mpu_rw && res.a0 == 0) {
		struct arm_smccc_res rev = {};

		arm_smccc_hvc(EXYNOS_HVC_SET_S2MPU, EXYNOS_S2MPU_AUD_IDX,
			      (unsigned long)pa, EXYNOS_S2MPU_GRANULE,
			      EXYNOS_S2MPU_READ_WRITE, 0, 0, 0, &res);
		arm_smccc_hvc(EXYNOS_HVC_SET_S2MPU, EXYNOS_S2MPU_AUD_IDX,
			      (unsigned long)pa, EXYNOS_S2MPU_GRANULE,
			      EXYNOS_S2MPU_NO_ACCESS, 0, 0, 0, &rev);
		pr_info("hvc set_s2mpu_rw_revert(idx=%lu): grant_a0=0x%lx revert_a0=0x%lx\n",
			EXYNOS_S2MPU_AUD_IDX, res.a0, rev.a0);
	}

	__free_pages(scratch, order);
}

static bool p3s_check_aud_power_guards(u32 *cfg_out, u32 *sts_out)
{
	struct device *pd_dev;
	struct device *cmu_dev;
	void __iomem *pmu_base;
	u32 cfg, sts;

	pd_dev = bus_find_device_by_name(&platform_bus_type, NULL,
					 "15861880.power-domain");
	if (!pd_dev) {
		pr_info("guard skip: 15861880.power-domain not found\n");
		return false;
	}
	if (!pm_runtime_active(pd_dev)) {
		pr_info("guard skip: 15861880.power-domain runtime PM inactive\n");
		put_device(pd_dev);
		return false;
	}
	put_device(pd_dev);

	cmu_dev = bus_find_device_by_name(&platform_bus_type, NULL,
					  "18c00000.clock-controller");
	if (!cmu_dev) {
		pr_info("guard skip: 18c00000.clock-controller not found\n");
		return false;
	}
	if (!pm_runtime_active(cmu_dev)) {
		pr_info("guard skip: 18c00000.clock-controller runtime PM inactive\n");
		put_device(cmu_dev);
		return false;
	}
	put_device(cmu_dev);

	pmu_base = ioremap(PD_AUD_PMU_BASE, PD_AUD_PMU_SIZE);
	if (!pmu_base) {
		pr_info("guard skip: ioremap(0x%lx) failed\n", PD_AUD_PMU_BASE);
		return false;
	}
	cfg = readl_relaxed(pmu_base + PD_AUD_CFG_OFF);
	sts = readl_relaxed(pmu_base + PD_AUD_STS_OFF);
	iounmap(pmu_base);

	*cfg_out = cfg;
	*sts_out = sts;

	if ((cfg & PD_AUD_PWR_ON_BIT) != PD_AUD_PWR_ON_BIT ||
	    (sts & PD_AUD_PWR_ON_BIT) != PD_AUD_PWR_ON_BIT) {
		pr_info("guard skip: pd_aud PMU off (cfg=0x%08x sts=0x%08x)\n",
			cfg, sts);
		return false;
	}

	pr_info("guard ok: pd_aud on (cfg=0x%08x sts=0x%08x)\n", cfg, sts);
	return true;
}

static void p3s_probe_mmio(void)
{
	void __iomem *cmu_base;
	void __iomem *sysreg_base;
	void __iomem *abox_base;
	u32 cfg = 0, sts = 0;
	u32 gat_aclk, gat_aclk_irq, gat_bclk_uaif2, gat_lhm_axi_p;
	u32 gat_rst_uaif2, gat_xclk, mux_uaif2, div_uaif2, opt;
	u32 qch_aclk, qch_bclk2;
	u32 drcg = 0, memclk = 0;
	bool abox_bus_on, uaif2_clk_on;
	unsigned int i;

	if (!p3s_check_aud_power_guards(&cfg, &sts))
		return;

	cmu_base = ioremap(CMU_AUD_BASE, CMU_AUD_SIZE);
	if (!cmu_base) {
		pr_info("cmu_aud ioremap failed\n");
		return;
	}

	opt = readl_relaxed(cmu_base + CMU_AUD_CTRL_OPT);
	mux_uaif2 = readl_relaxed(cmu_base + CMU_AUD_MUX_UAIF2);
	div_uaif2 = readl_relaxed(cmu_base + CMU_AUD_DIV_UAIF2);
	gat_aclk = readl_relaxed(cmu_base + CMU_AUD_GAT_ABOX_ACLK);
	gat_aclk_irq = readl_relaxed(cmu_base + CMU_AUD_GAT_ABOX_ACLK_IRQ);
	gat_bclk_uaif2 = readl_relaxed(cmu_base + CMU_AUD_GAT_ABOX_BCLK_UAIF2);
	gat_lhm_axi_p = readl_relaxed(cmu_base + CMU_AUD_GAT_LHM_AXI_P);
	gat_rst_uaif2 = readl_relaxed(cmu_base + CMU_AUD_GAT_RSTNSYNC_UAIF2);
	gat_xclk = readl_relaxed(cmu_base + CMU_AUD_GAT_ABOX_XCLK);
	qch_aclk = readl_relaxed(cmu_base + CMU_AUD_QCH_ABOX_ACLK);
	qch_bclk2 = readl_relaxed(cmu_base + CMU_AUD_QCH_ABOX_BCLK2);
	iounmap(cmu_base);

	pr_info("cmu_aud: opt=0x%08x mux_uaif2=0x%08x div_uaif2=0x%08x\n",
		opt, mux_uaif2, div_uaif2);
	pr_info("cmu_aud gates: aclk=0x%08x irq=0x%08x lhm_axi_p=0x%08x xclk=0x%08x\n",
		gat_aclk, gat_aclk_irq, gat_lhm_axi_p, gat_xclk);
	pr_info("cmu_aud uaif2: bclk=0x%08x rstnsync=0x%08x qch_aclk=0x%08x qch_bclk2=0x%08x\n",
		gat_bclk_uaif2, gat_rst_uaif2, qch_aclk, qch_bclk2);

	sysreg_base = ioremap(SYSREG_AUD_BASE, SYSREG_AUD_SIZE);
	if (sysreg_base) {
		drcg = readl_relaxed(sysreg_base + SYSREG_AUD_BUS_DRCG_EN);
		memclk = readl_relaxed(sysreg_base + SYSREG_AUD_MEMCLK);
		iounmap(sysreg_base);
		pr_info("sysreg_aud: bus_drcg_en=0x%08x memclk=0x%08x\n",
			drcg, memclk);
	} else {
		pr_info("sysreg_aud ioremap failed\n");
	}

	abox_bus_on = (gat_aclk & CMU_AUD_GATE_ENABLE_BIT) &&
		      (gat_lhm_axi_p & CMU_AUD_GATE_ENABLE_BIT);
	uaif2_clk_on = abox_bus_on &&
		       (gat_bclk_uaif2 & CMU_AUD_GATE_ENABLE_BIT) &&
		       (gat_rst_uaif2 & CMU_AUD_GATE_ENABLE_BIT);

	if (!abox_bus_on) {
		pr_info("guard skip: ABOX bus clocks gated (aclk=0x%08x lhm_axi_p=0x%08x)\n",
			gat_aclk, gat_lhm_axi_p);
		return;
	}

	abox_base = ioremap(ABOX_SFR_BASE, ABOX_SFR_PAGE_SIZE);
	if (!abox_base) {
		pr_info("abox sfr ioremap(0x%lx) failed\n", ABOX_SFR_BASE);
		return;
	}

	for (i = 0; i < 8; i++) {
		u32 off = i * sizeof(u32);
		u32 val = readl_relaxed(abox_base + off);

		pr_info("abox[0x%08lx (+0x%02x)] = 0x%08x\n",
			ABOX_SFR_BASE + off, off, val);
	}

	if (!uaif2_clk_on) {
		pr_info("guard skip: UAIF2 clocks gated (bclk=0x%08x rst=0x%08x), skipping 0x18c50c20\n",
			gat_bclk_uaif2, gat_rst_uaif2);
		iounmap(abox_base);
		return;
	}

	for (i = 0; i < 4; i++) {
		u32 off = ABOX_UAIF2_OFF + i * sizeof(u32);
		u32 val = readl_relaxed(abox_base + off);

		pr_info("uaif2[0x%08lx (+0x%02x)] = 0x%08x\n",
			ABOX_SFR_BASE + off, i * 4, val);
	}

#ifdef CONFIG_P3S_ABOX_PROBE_ALLOW_WRITE
	if (probe_write) {
		u32 before = readl_relaxed(abox_base + ABOX_UAIF2_OFF);
		u32 after;

		writel_relaxed(before, abox_base + ABOX_UAIF2_OFF);
		after = readl_relaxed(abox_base + ABOX_UAIF2_OFF);
		pr_info("write check [0x%08lx]: before=0x%08x after=0x%08x\n",
			ABOX_SFR_BASE + ABOX_UAIF2_OFF, before, after);
	} else {
		pr_info("write path compiled but probe_write=0 (read-only)\n");
	}
#else
	pr_info("write path not compiled (read-only build; probe_write=%u)\n",
		probe_write);
#endif

	iounmap(abox_base);
}

static int __init p3s_abox_probe_init(void)
{
	pr_info("start (probe_write=%u probe_s2mpu_rw=%u probe_el2_log=%u probe_el2_log_full=%u)\n",
		probe_write, probe_s2mpu_rw, probe_el2_log, probe_el2_log_full);

	p3s_probe_hvc_queries();
	p3s_probe_mmio();

	pr_info("done (returning -ENODEV so nothing stays loaded)\n");
	return -ENODEV;
}

static void __exit p3s_abox_probe_exit(void)
{
}

module_init(p3s_abox_probe_init);
module_exit(p3s_abox_probe_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("p3s bring-up");
MODULE_DESCRIPTION("Ephemeral read-only diagnostic probe for p3s ABOX/UAIF2/S2MPU");
