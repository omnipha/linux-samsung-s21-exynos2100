// SPDX-License-Identifier: GPL-2.0-only
/*
 * Ephemeral spike module for Exynos 2100 (p3s) stock AUD / Calliope
 * verification HVC path (#60, audit §29 rank 1 / §32).
 *
 * Never built into boot.img. All opt-in flags default to 0; bare insmod only
 * prints the plan and returns -ENODEV. Always returns -ENODEV so nothing stays
 * loaded. Never invokes SMC, EL2 CLEAR, SET_S2MPU grants, or clock/power
 * register writes.
 */

#define pr_fmt(fmt) "p3s_calliope_spike: " fmt

#include <linux/arm-smccc.h>
#include <linux/device.h>
#include <linux/firmware.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/pm_runtime.h>
#include <linux/sizes.h>

#include "p3s_calliope_gate.h"

#define PD_AUD_PMU_BASE			0x15861880UL
#define PD_AUD_PMU_SIZE			0x10UL
#define PD_AUD_CFG_OFF			0x00UL
#define PD_AUD_STS_OFF			0x04UL
#define PD_AUD_PWR_ON_BIT		BIT(0)

#define CMU_AUD_BASE			0x18c00000UL
#define CMU_AUD_SIZE			0x4000UL
#define CMU_AUD_GAT_ABOX_ACLK		0x2010UL
#define CMU_AUD_GAT_LHM_AXI_P		0x2058UL
#define CMU_AUD_GATE_ENABLE_BIT		BIT(21)

#define SYSREG_AUD_BASE			0x18c10000UL
#define SYSREG_AUD_SIZE			0x1000UL
#define SYSREG_AUD_BUS_DRCG_EN		0x0104UL
#define SYSREG_AUD_MEMCLK		0x0108UL

#define SUBSYSTEM_FW_NUM_SHIFT		32U
#define SUBSYSTEM_INDEX_SHIFT		0U
#define P3S_CALLIOPE_FW_NAME		"calliope_sram.bin"
#define P3S_CALLIOPE_SRAM_CHECK_MAP	0x1000UL

static bool do_pd_restore;
module_param(do_pd_restore, bool, 0444);
MODULE_PARM_DESC(do_pd_restore,
		 "Opt-in step 1: HVC 0xC6000108 (RESTORE=1, pd_id, 0, 0) when pd_id_set=1 (default 0)");

static unsigned long pd_id;
module_param(pd_id, ulong, 0444);
MODULE_PARM_DESC(pd_id,
		 "Explicit post-SMC pd id for step 1 (0xC6000108); used only with do_pd_restore=1 pd_id_set=1 (default 0)");

static bool pd_id_set;
module_param(pd_id_set, bool, 0444);
MODULE_PARM_DESC(pd_id_set,
		 "Opt-in gate enabling pd_id (including pd_id=0) for HVC 0xC6000108 when do_pd_restore=1 (default 0)");

static bool do_sram_check;
module_param(do_sram_check, bool, 0444);
MODULE_PARM_DESC(do_sram_check,
		 "Opt-in step 2: read-only first 16 bytes of 0x18e00000 after pd_aud/CMU_AUD guards (default 0)");

static bool do_verify;
module_param(do_verify, bool, 0444);
MODULE_PARM_DESC(do_verify,
		 "Opt-in step 3: request_firmware(calliope_sram.bin), size==83968 copy to 0x18e00000 + HVC 0xC6000110 (default 0)");

static bool do_stage2;
module_param(do_stage2, bool, 0444);
MODULE_PARM_DESC(do_stage2,
		 "Opt-in step 4: HVC 0xC6000102 REQUEST_FW_STAGE2_AP(AUD=4), refused unless verify succeeded (default 0)");

static void p3s_spike_log_line(void *vctx, const char *step, const char *detail)
{
	(void)vctx;
	pr_info("step %s: %s\n", step, detail);
}

static bool p3s_spike_check_sram_guards(u32 *memclk_out)
{
	struct device *pd_dev;
	struct device *cmu_dev;
	void __iomem *pmu_base;
	void __iomem *cmu_base;
	void __iomem *sysreg_base;
	u32 cfg, sts, gat_aclk, gat_lhm_axi_p;
	u32 drcg = 0, memclk = 0;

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

	if ((cfg & PD_AUD_PWR_ON_BIT) != PD_AUD_PWR_ON_BIT ||
	    (sts & PD_AUD_PWR_ON_BIT) != PD_AUD_PWR_ON_BIT) {
		pr_info("guard skip: pd_aud PMU off (cfg=0x%08x sts=0x%08x)\n",
			cfg, sts);
		return false;
	}

	cmu_base = ioremap(CMU_AUD_BASE, CMU_AUD_SIZE);
	if (!cmu_base) {
		pr_info("guard skip: cmu_aud ioremap failed\n");
		return false;
	}
	gat_aclk = readl_relaxed(cmu_base + CMU_AUD_GAT_ABOX_ACLK);
	gat_lhm_axi_p = readl_relaxed(cmu_base + CMU_AUD_GAT_LHM_AXI_P);
	iounmap(cmu_base);

	if (!(gat_aclk & CMU_AUD_GATE_ENABLE_BIT) ||
	    !(gat_lhm_axi_p & CMU_AUD_GATE_ENABLE_BIT)) {
		pr_info("guard skip: ABOX bus clocks gated (aclk=0x%08x lhm_axi_p=0x%08x)\n",
			gat_aclk, gat_lhm_axi_p);
		return false;
	}

	sysreg_base = ioremap(SYSREG_AUD_BASE, SYSREG_AUD_SIZE);
	if (!sysreg_base) {
		pr_info("guard skip: sysreg_aud ioremap failed\n");
		return false;
	}
	drcg = readl_relaxed(sysreg_base + SYSREG_AUD_BUS_DRCG_EN);
	memclk = readl_relaxed(sysreg_base + SYSREG_AUD_MEMCLK);
	iounmap(sysreg_base);

	if (memclk_out)
		*memclk_out = memclk;

	pr_info("guard ok: pd_aud cfg=0x%08x sts=0x%08x cmu aclk=0x%08x lhm_axi_p=0x%08x sysreg drcg=0x%08x memclk=0x%08x\n",
		cfg, sts, gat_aclk, gat_lhm_axi_p, drcg, memclk);
	return true;
}

static int p3s_spike_read_pd_tzpc(void *vctx, unsigned long *tzpc_out)
{
	(void)vctx;
	(void)tzpc_out;

	/*
	 * Mainline exynos-pm-domains.c stores tzpc_s2mpu_pd inside a
	 * file-local struct without an exported getter or sysfs interface,
	 * and this module never issues an SMC itself.
	 */
	return -ENOENT;
}

static void p3s_spike_hvc_pd_restore(void *vctx, unsigned long tzpc,
				     unsigned long args_out[4],
				     unsigned long hvc_out[4])
{
	struct arm_smccc_res res = {};

	(void)vctx;
	args_out[0] = EXYNOS_PD_S2MPU_RESTORE;
	args_out[1] = tzpc;
	args_out[2] = 0;
	args_out[3] = 0;

	arm_smccc_hvc(EXYNOS_HVC_BACKUP_RESTORE_S2MPU, args_out[0], args_out[1],
		      args_out[2], args_out[3], 0, 0, 0, &res);
	hvc_out[0] = res.a0;
	hvc_out[1] = res.a1;
	hvc_out[2] = res.a2;
	hvc_out[3] = res.a3;

	pr_info("step pd_restore: fid=0x%lx arg1=0x%lx arg2=0x%lx arg3=0x%lx arg4=0x%lx a0=0x%lx a1=0x%lx a2=0x%lx a3=0x%lx\n",
		EXYNOS_HVC_BACKUP_RESTORE_S2MPU, args_out[0], args_out[1],
		args_out[2], args_out[3], res.a0, res.a1, res.a2, res.a3);
}

static int p3s_spike_read_sram_head(void *vctx, u32 words[4])
{
	void __iomem *sram_base;
	u32 memclk = 0;
	unsigned int i;

	(void)vctx;
	if (!p3s_spike_check_sram_guards(&memclk)) {
		pr_info("step sram_check: FAILED guard check at 0x%lx\n",
			P3S_CALLIOPE_SRAM_BASE);
		return -ENODEV;
	}

	sram_base = ioremap(P3S_CALLIOPE_SRAM_BASE, P3S_CALLIOPE_SRAM_CHECK_MAP);
	if (!sram_base) {
		pr_info("step sram_check: FAILED ioremap(0x%lx, 0x%lx)\n",
			P3S_CALLIOPE_SRAM_BASE, P3S_CALLIOPE_SRAM_CHECK_MAP);
		return -ENOMEM;
	}

	for (i = 0; i < 4; i++)
		words[i] = readl_relaxed(sram_base + i * sizeof(u32));

	iounmap(sram_base);

	pr_info("step sram_check: pa=0x%lx words=[0x%08x 0x%08x 0x%08x 0x%08x]\n",
		P3S_CALLIOPE_SRAM_BASE, words[0], words[1], words[2], words[3]);
	return 0;
}

static int p3s_spike_verify_fw_sram(void *vctx, unsigned long args_out[4],
				    unsigned long hvc_out[4],
				    bool *fw_missing_out)
{
	struct device *dev = vctx;
	const struct firmware *fw = NULL;
	struct arm_smccc_res res = {};
	void __iomem *sram_base;
	u32 memclk = 0;
	int rc;

	*fw_missing_out = false;
	if (!dev) {
		pr_info("step verify: FAILED missing temporary device for request_firmware\n");
		return -ENODEV;
	}

	rc = request_firmware(&fw, P3S_CALLIOPE_FW_NAME, dev);
	if (rc || !fw) {
		*fw_missing_out = true;
		pr_info("step verify: MISSING %s (rc=%d, skipping SRAM copy and HVC 0x%lx)\n",
			P3S_CALLIOPE_FW_NAME, rc, EXYNOS_HVC_VERIFY_SUBSYSTEM_FW);
		return rc ? rc : -ENOENT;
	}

	if (fw->size != P3S_CALLIOPE_SRAM_SIZE || !IS_ALIGNED(fw->size, 4)) {
		pr_info("step verify: FAILED size=%zu expected=%u for %s (skipping SRAM copy and HVC 0x%lx)\n",
			fw->size, P3S_CALLIOPE_SRAM_SIZE, P3S_CALLIOPE_FW_NAME,
			EXYNOS_HVC_VERIFY_SUBSYSTEM_FW);
		release_firmware(fw);
		return -EINVAL;
	}

	if (!IS_ALIGNED(P3S_CALLIOPE_SRAM_BASE, SZ_64K) ||
	    !IS_ALIGNED(P3S_CALLIOPE_SRAM_SPAN, SZ_64K)) {
		release_firmware(fw);
		return -EINVAL;
	}

	if (!p3s_spike_check_sram_guards(&memclk)) {
		pr_info("step verify: FAILED guard check before copying %s to 0x%lx\n",
			P3S_CALLIOPE_FW_NAME, P3S_CALLIOPE_SRAM_BASE);
		release_firmware(fw);
		return -ENODEV;
	}

	sram_base = ioremap(P3S_CALLIOPE_SRAM_BASE, P3S_CALLIOPE_SRAM_SPAN);
	if (!sram_base) {
		pr_info("step verify: FAILED ioremap(0x%lx, 0x%lx)\n",
			P3S_CALLIOPE_SRAM_BASE, P3S_CALLIOPE_SRAM_SPAN);
		release_firmware(fw);
		return -ENOMEM;
	}

	memcpy_toio(sram_base, fw->data, fw->size);
	/* Ensure SRAM image copy completes before invoking EL2 signature check. */
	wmb();
	iounmap(sram_base);
	release_firmware(fw);

	/*
	 * Vendor abox_imgloader_verify_fw() / exynos_verify_subsystem_fw() ABI:
	 * arg1=(fw_id<<32)|subsys_idx, arg2=64KiB-aligned fw_base,
	 * arg3=4B-aligned fw_bin_size, arg4=64KiB-aligned fw_mem_size.
	 */
	BUILD_BUG_ON(!IS_ALIGNED(P3S_CALLIOPE_SRAM_BASE, SZ_64K));
	BUILD_BUG_ON(!IS_ALIGNED(P3S_CALLIOPE_SRAM_SIZE, 4));
	BUILD_BUG_ON(!IS_ALIGNED(P3S_CALLIOPE_SRAM_SPAN, SZ_64K));

	args_out[0] = ((unsigned long)EXYNOS_SUBSYSTEM_FW_ID_AUD <<
		       SUBSYSTEM_FW_NUM_SHIFT) |
		      (EXYNOS_S2MPU_AUD_IDX << SUBSYSTEM_INDEX_SHIFT);
	args_out[1] = P3S_CALLIOPE_SRAM_BASE;
	args_out[2] = P3S_CALLIOPE_SRAM_SIZE;
	args_out[3] = P3S_CALLIOPE_SRAM_SPAN;

	arm_smccc_hvc(EXYNOS_HVC_VERIFY_SUBSYSTEM_FW, args_out[0], args_out[1],
		      args_out[2], args_out[3], 0, 0, 0, &res);
	hvc_out[0] = res.a0;
	hvc_out[1] = res.a1;
	hvc_out[2] = res.a2;
	hvc_out[3] = res.a3;

	pr_info("step verify: fid=0x%lx arg1=0x%lx arg2=0x%lx arg3=0x%lx arg4=0x%lx a0=0x%lx a1=0x%lx a2=0x%lx a3=0x%lx\n",
		EXYNOS_HVC_VERIFY_SUBSYSTEM_FW, args_out[0], args_out[1],
		args_out[2], args_out[3], res.a0, res.a1, res.a2, res.a3);
	return 0;
}

static void p3s_spike_hvc_stage2(void *vctx, unsigned long args_out[4],
				 unsigned long hvc_out[4])
{
	struct arm_smccc_res res = {};

	(void)vctx;
	args_out[0] = EXYNOS_S2MPU_AUD_IDX;
	args_out[1] = 0;
	args_out[2] = 0;
	args_out[3] = 0;

	arm_smccc_hvc(EXYNOS_HVC_REQUEST_FW_STAGE2_AP, args_out[0], args_out[1],
		      args_out[2], args_out[3], 0, 0, 0, &res);
	hvc_out[0] = res.a0;
	hvc_out[1] = res.a1;
	hvc_out[2] = res.a2;
	hvc_out[3] = res.a3;

	pr_info("step stage2: fid=0x%lx arg1=0x%lx arg2=0x%lx arg3=0x%lx arg4=0x%lx a0=0x%lx a1=0x%lx a2=0x%lx a3=0x%lx\n",
		EXYNOS_HVC_REQUEST_FW_STAGE2_AP, args_out[0], args_out[1],
		args_out[2], args_out[3], res.a0, res.a1, res.a2, res.a3);
}

static int __init p3s_calliope_spike_init(void)
{
	struct platform_device *pdev = NULL;
	struct p3s_spike_opts opts = {
		.do_pd_restore = do_pd_restore,
		.pd_id_set = pd_id_set,
		.pd_id = pd_id,
		.do_sram_check = do_sram_check,
		.do_verify = do_verify,
		.do_stage2 = do_stage2,
	};
	struct p3s_spike_ops ops = {
		.read_pd_tzpc = p3s_spike_read_pd_tzpc,
		.hvc_pd_restore = p3s_spike_hvc_pd_restore,
		.read_sram_head = p3s_spike_read_sram_head,
		.verify_fw_sram = p3s_spike_verify_fw_sram,
		.hvc_stage2 = p3s_spike_hvc_stage2,
		.log_line = p3s_spike_log_line,
	};
	struct p3s_spike_result sres = {};

	pr_info("start (do_pd_restore=%u pd_id_set=%u pd_id=0x%lx do_sram_check=%u do_verify=%u do_stage2=%u)\n",
		do_pd_restore, pd_id_set, pd_id, do_sram_check, do_verify,
		do_stage2);
	pr_info("plan: order=pd_restore(0x%lx)->sram_check(0x%lx/16B)->verify(0x%lx/%u->0x%lx)->stage2(0x%lx); returning -ENODEV\n",
		EXYNOS_HVC_BACKUP_RESTORE_S2MPU, P3S_CALLIOPE_SRAM_BASE,
		EXYNOS_HVC_VERIFY_SUBSYSTEM_FW, P3S_CALLIOPE_SRAM_SIZE,
		P3S_CALLIOPE_SRAM_SPAN, EXYNOS_HVC_REQUEST_FW_STAGE2_AP);

	if (do_verify) {
		pdev = platform_device_register_simple("p3s_calliope_spike",
						       PLATFORM_DEVID_NONE,
						       NULL, 0);
		if (IS_ERR(pdev)) {
			pr_info("failed to register temporary device (%ld)\n",
				PTR_ERR(pdev));
			pdev = NULL;
		}
	}

	p3s_spike_run(&opts, &ops, pdev ? &pdev->dev : NULL, &sres);

	if (pdev)
		platform_device_unregister(pdev);

	pr_info("summary pd_restore=%s sram_check=%s verify=%s stage2=%s failed_step=%s\n",
		p3s_spike_status_str(sres.pd_restore),
		p3s_spike_status_str(sres.sram_check),
		p3s_spike_status_str(sres.verify),
		p3s_spike_status_str(sres.stage2),
		sres.failed_step);
	pr_info("done (returning -ENODEV so nothing stays loaded)\n");
	return -ENODEV;
}

static void __exit p3s_calliope_spike_exit(void)
{
}

module_init(p3s_calliope_spike_init);
module_exit(p3s_calliope_spike_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("p3s bring-up");
MODULE_DESCRIPTION("Ephemeral spike for Exynos2100 AUD/Calliope authentication HVCs (#60)");
