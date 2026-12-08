// SPDX-License-Identifier: GPL-2.0
//
// Exynos Generic power domain support.
//
// Copyright (c) 2012 Samsung Electronics Co., Ltd.
//		http://www.samsung.com
//
// Implementation of Exynos specific power domain control which is used in
// conjunction with runtime-pm. Support for both device-tree and non-device-tree
// based power domain support is included.

#include <linux/arm-smccc.h>
#include <linux/io.h>
#include <linux/err.h>
#include <linux/platform_device.h>
#include <linux/slab.h>
#include <linux/pm_domain.h>
#include <linux/delay.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/pm_runtime.h>

#define EXYNOS_PD_SMC_PREPARE_PD_ONOFF	0x82000410
#define EXYNOS_PD_SMC_IN_DOWN		0
#define EXYNOS_PD_SMC_WAKEUP		1
#define EXYNOS_PD_SMC_TZPC_GROUP	2

#define AUD_PLL_CON0_AUD0		0x0100
#define AUD_PLL_CON3_AUD0		0x010c
#define AUD_PLL_CON0_AUD1		0x0140
#define AUD_PLL_CON3_AUD1		0x014c
#define AUD_PLL_ENABLE_BIT		BIT(31)
#define AUD_PLL_LOCK_BIT		BIT(29)
#define AUD_PLL_MUX_SEL_BIT		BIT(4)
#define AUD_CMU_CTRL_OPT		0x0800
#define AUD_CMU_OPT_MEM_PWR_GATING	BIT(24)
#define AUD_MUX_CLK_UAIF6		0x1024
#define AUD_MUX_UAIF6_MASK		0x3
#define SYSREG_AUD_BUS_DRCG_EN		0x0104
#define SYSREG_AUD_MEMCLK		0x0108

struct exynos_pm_domain_config {
	/* Value for LOCAL_PWR_CFG and STATUS fields for each domain */
	u32 local_pwr_cfg;
};

/*
 * Exynos specific wrapper around the generic power domain
 */
struct exynos_pm_domain {
	void __iomem *base;
	void __iomem *cmu_base;
	void __iomem *sysreg_base;
	struct generic_pm_domain pd;
	struct mutex lock;
	u32 local_pwr_cfg;
	u32 tzpc_addr;
	unsigned long tzpc_s2mpu_pd;
	bool tzpc_s2mpu_pd_valid;
	u32 *cmu_save;
	u32 sysreg_drcg;
	u32 sysreg_memclk;
	bool cmu_saved;
};

/*
 * Register save/restore order for pd_aud (Exynos2100 BLK_AUD):
 * PLL locktime + non-CON0 PLL regs first, then CON0 mux select, CMU mux/div/
 * gates/QCH/MEMPG, and global controller option last.
 */
static const u16 exynos2100_aud_cmu_offs[] = {
	/* PLL locktime & configuration (restored before CON0 mux switch) */
	0x0000, 0x0004,
	0x0108, 0x0110, 0x0114, 0x0118, 0x011c, 0x0120, 0x0124, 0x0104, 0x010c,
	0x0148, 0x0150, 0x0154, 0x0158, 0x015c, 0x0160, 0x0164, 0x0144, 0x014c,
	/* PLL output muxes, HCHGEN, USER muxes */
	0x0100, 0x0140, 0x0850, 0x0600, 0x0610, 0x0620,
	/* Internal muxes */
	0x1000, 0x1004, 0x1008, 0x100c, 0x1010, 0x1014, 0x1018, 0x101c,
	0x1020, 0x1024, 0x1028, 0x102c, 0x1030,
	/* Dividers */
	0x1800, 0x1804, 0x1808, 0x180c, 0x1810, 0x1814, 0x1818, 0x181c,
	0x1820, 0x1824, 0x1828, 0x182c, 0x1830, 0x1834, 0x1838, 0x183c,
	0x1840, 0x1844, 0x1848, 0x184c, 0x1850,
	/* Gates */
	0x2000, 0x2004, 0x2008, 0x200c, 0x2010, 0x2014, 0x2018, 0x201c,
	0x2020, 0x2024, 0x2028, 0x202c, 0x2030, 0x2034, 0x2038, 0x203c,
	0x2040, 0x2044, 0x2048, 0x204c, 0x2050, 0x2054, 0x2058, 0x205c,
	0x2060, 0x2064, 0x2068, 0x206c, 0x2070, 0x2074, 0x2078, 0x207c,
	0x2080, 0x2084, 0x2088, 0x208c, 0x2090, 0x2094, 0x2098, 0x209c,
	0x20a0, 0x20a4, 0x20a8, 0x20ac, 0x20b0, 0x20b4, 0x20b8, 0x20bc,
	0x20c0, 0x20c4, 0x20c8, 0x20cc, 0x20d0, 0x20d4, 0x20d8, 0x20dc,
	0x20e0, 0x20e4, 0x20e8, 0x20ec, 0x20f8, 0x20fc, 0x2100, 0x2104,
	0x2108, 0x210c, 0x2110, 0x2114, 0x2118,
	/* Q-channel & MEMPG */
	0x3000, 0x3004, 0x3008, 0x300c, 0x3010, 0x301c, 0x3020, 0x3024,
	0x3028, 0x302c, 0x3030, 0x3034, 0x3038, 0x303c, 0x3040, 0x3044,
	0x3048, 0x304c, 0x3050, 0x3054, 0x3058, 0x305c, 0x3060, 0x3064,
	0x3068, 0x306c, 0x3070, 0x3074, 0x3078, 0x307c, 0x3080, 0x3084,
	0x3088, 0x308c, 0x3090, 0x3094, 0x3098, 0x309c, 0x30ac, 0x30b0,
	0x30bc, 0x30c0, 0x30c4, 0x30c8, 0x30d4, 0x30e0, 0x30e4, 0x30e8,
	0x30ec, 0x30f0, 0x30f4, 0x30f8,
	/* Global CMU controller option */
	0x0800,
};

static int exynos_pd_tzpc_smc(struct exynos_pm_domain *pd, bool power_on,
			      unsigned long *res_a0, unsigned long *res_a1)
{
	struct arm_smccc_res res;
	unsigned long mode;

	if (!pd->tzpc_addr)
		return 0;

	mode = power_on ? EXYNOS_PD_SMC_WAKEUP : EXYNOS_PD_SMC_IN_DOWN;
	arm_smccc_smc(EXYNOS_PD_SMC_PREPARE_PD_ONOFF, mode, pd->tzpc_addr,
		      EXYNOS_PD_SMC_TZPC_GROUP, 0, 0, 0, 0, &res);
	pd->tzpc_s2mpu_pd = res.a1;
	if (res_a0)
		*res_a0 = res.a0;
	if (res_a1)
		*res_a1 = res.a1;
	if (res.a0) {
		pd->tzpc_s2mpu_pd_valid = false;
		pr_err("Power domain %s TZPC SMC(%lu, 0x%x) failed: %ld\n",
		       pd->pd.name, mode, pd->tzpc_addr, (long)res.a0);
		return -EIO;
	}

	pd->tzpc_s2mpu_pd_valid = true;
	return 0;
}

static void exynos_pd_aud_save_state(struct exynos_pm_domain *pd)
{
	size_t i;

	if (pd->cmu_base && pd->cmu_save) {
		for (i = 0; i < ARRAY_SIZE(exynos2100_aud_cmu_offs); i++)
			pd->cmu_save[i] = readl_relaxed(pd->cmu_base +
						exynos2100_aud_cmu_offs[i]);
		pd->cmu_saved = true;
	}
	if (pd->sysreg_base) {
		pd->sysreg_drcg = readl_relaxed(pd->sysreg_base +
						SYSREG_AUD_BUS_DRCG_EN);
		pd->sysreg_memclk = readl_relaxed(pd->sysreg_base +
						  SYSREG_AUD_MEMCLK) & 0x1;
	}
}

static void exynos_pd_aud_prep_off(struct exynos_pm_domain *pd)
{
	u32 val;

	if (!pd->cmu_base)
		return;

	val = readl_relaxed(pd->cmu_base + AUD_MUX_CLK_UAIF6);
	val &= ~AUD_MUX_UAIF6_MASK;
	writel_relaxed(val, pd->cmu_base + AUD_MUX_CLK_UAIF6);

	val = readl_relaxed(pd->cmu_base + AUD_CMU_CTRL_OPT);
	val &= ~AUD_CMU_OPT_MEM_PWR_GATING;
	writel_relaxed(val, pd->cmu_base + AUD_CMU_CTRL_OPT);

	val = readl_relaxed(pd->cmu_base + AUD_PLL_CON0_AUD1);
	val &= ~AUD_PLL_MUX_SEL_BIT;
	writel_relaxed(val, pd->cmu_base + AUD_PLL_CON0_AUD1);
	(void)readl_relaxed(pd->cmu_base + AUD_PLL_CON0_AUD1);
}

static void exynos_pd_aud_wait_pll_lock(struct exynos_pm_domain *pd, u16 offset,
					u32 saved_con3)
{
	int tries = 100;

	if ((saved_con3 & (AUD_PLL_ENABLE_BIT | AUD_PLL_LOCK_BIT)) !=
	    (AUD_PLL_ENABLE_BIT | AUD_PLL_LOCK_BIT))
		return;

	while (!(readl_relaxed(pd->cmu_base + offset) & AUD_PLL_LOCK_BIT)) {
		if (!tries--) {
			pr_warn("Power domain %s PLL@0x%x lock wait timed out\n",
				pd->pd.name, offset);
			break;
		}
		udelay(10);
	}
}

static void exynos_pd_aud_restore_state(struct exynos_pm_domain *pd)
{
	size_t i;
	u32 aud0_con3 = 0, aud1_con3 = 0, val;
	bool pll_waited = false;

	if (!pd->cmu_saved)
		return;

	if (pd->cmu_base && pd->cmu_save) {
		for (i = 0; i < ARRAY_SIZE(exynos2100_aud_cmu_offs); i++) {
			u16 off = exynos2100_aud_cmu_offs[i];

			if (!pll_waited && off == AUD_PLL_CON0_AUD0) {
				exynos_pd_aud_wait_pll_lock(pd, AUD_PLL_CON3_AUD0,
							    aud0_con3);
				exynos_pd_aud_wait_pll_lock(pd, AUD_PLL_CON3_AUD1,
							    aud1_con3);
				pll_waited = true;
			}
			writel_relaxed(pd->cmu_save[i], pd->cmu_base + off);
			if (off == AUD_PLL_CON3_AUD0)
				aud0_con3 = pd->cmu_save[i];
			else if (off == AUD_PLL_CON3_AUD1)
				aud1_con3 = pd->cmu_save[i];
		}
	}
	if (pd->sysreg_base) {
		writel_relaxed(pd->sysreg_drcg,
			       pd->sysreg_base + SYSREG_AUD_BUS_DRCG_EN);
		val = readl_relaxed(pd->sysreg_base + SYSREG_AUD_MEMCLK);
		val = (val & ~0x1U) | pd->sysreg_memclk;
		writel_relaxed(val, pd->sysreg_base + SYSREG_AUD_MEMCLK);
	}
}

static int exynos_pd_wait_status(struct exynos_pm_domain *pd, bool power_on,
				 u32 pwr)
{
	u32 timeout = 50;

	while ((readl_relaxed(pd->base + 0x4) & pd->local_pwr_cfg) != pwr) {
		if (!timeout) {
			pr_err("Power domain %s %s failed (status=0x%x)\n",
			       pd->pd.name, power_on ? "enable" : "disable",
			       readl_relaxed(pd->base + 0x4));
			return -ETIMEDOUT;
		}
		timeout--;
		cpu_relax();
		usleep_range(80, 100);
	}

	return 0;
}

static int __exynos_pd_power_locked(struct exynos_pm_domain *pd, bool power_on)
{
	u32 pwr = power_on ? pd->local_pwr_cfg : 0;
	int ret;

	if (!power_on) {
		exynos_pd_aud_save_state(pd);
		ret = exynos_pd_tzpc_smc(pd, false, NULL, NULL);
		if (ret)
			return ret;
		exynos_pd_aud_prep_off(pd);
		writel(pwr, pd->base);
		return exynos_pd_wait_status(pd, false, pwr);
	}

	writel(pwr, pd->base);
	ret = exynos_pd_wait_status(pd, true, pwr);
	if (ret)
		return ret;
	ret = exynos_pd_tzpc_smc(pd, true, NULL, NULL);
	if (ret)
		return ret;
	exynos_pd_aud_restore_state(pd);
	return 0;
}

static noinline int exynos_pd_power(struct generic_pm_domain *domain,
				    bool power_on)
{
	struct exynos_pm_domain *pd;
	int ret;

	pd = container_of(domain, struct exynos_pm_domain, pd);
	mutex_lock(&pd->lock);
	ret = __exynos_pd_power_locked(pd, power_on);
	mutex_unlock(&pd->lock);

	return ret;
}

static int exynos_pd_power_on(struct generic_pm_domain *domain)
{
	return exynos_pd_power(domain, true);
}

static int exynos_pd_power_off(struct generic_pm_domain *domain)
{
	return exynos_pd_power(domain, false);
}

static int exynos_pd_cycle(struct exynos_pm_domain *pd)
{
	int ret;

	mutex_lock(&pd->lock);
	ret = __exynos_pd_power_locked(pd, false);
	if (!ret)
		ret = __exynos_pd_power_locked(pd, true);
	mutex_unlock(&pd->lock);

	return ret;
}

static ssize_t power_cycle_test_store(struct device *dev,
				      struct device_attribute *attr,
				      const char *buf, size_t count)
{
	struct exynos_pm_domain *pd = dev_get_drvdata(dev);
	int ret;

	ret = exynos_pd_cycle(pd);
	if (ret)
		return ret;

	return count;
}
static DEVICE_ATTR_WO(power_cycle_test);

static const struct exynos_pm_domain_config exynos4210_cfg = {
	.local_pwr_cfg		= 0x7,
};

static const struct exynos_pm_domain_config exynos5433_cfg = {
	.local_pwr_cfg		= 0xf,
};

static const struct exynos_pm_domain_config exynos2100_cfg = {
	.local_pwr_cfg		= 0x1,
};

static const struct of_device_id exynos_pm_domain_of_match[] = {
	{
		.compatible = "samsung,exynos4210-pd",
		.data = &exynos4210_cfg,
	}, {
		.compatible = "samsung,exynos5433-pd",
		.data = &exynos5433_cfg,
	}, {
		.compatible = "samsung,exynos2100-pd",
		.data = &exynos2100_cfg,
	},
	{ },
};

static const char *exynos_get_domain_name(struct device *dev,
					  struct device_node *node)
{
	const char *name;

	if (of_property_read_string(node, "label", &name) < 0)
		name = kbasename(node->full_name);
	return devm_kstrdup_const(dev, name, GFP_KERNEL);
}

static int exynos_pd_probe(struct platform_device *pdev)
{
	const struct exynos_pm_domain_config *pm_domain_cfg;
	struct device *dev = &pdev->dev;
	struct device_node *np = dev->of_node;
	struct of_phandle_args child, parent;
	struct exynos_pm_domain *pd;
	int on, ret;
	bool initial_on;

	pm_domain_cfg = of_device_get_match_data(dev);
	pd = devm_kzalloc(dev, sizeof(*pd), GFP_KERNEL);
	if (!pd)
		return -ENOMEM;

	pd->pd.name = exynos_get_domain_name(dev, np);
	if (!pd->pd.name)
		return -ENOMEM;

	pd->base = of_iomap(np, 0);
	if (!pd->base)
		return -ENODEV;

	mutex_init(&pd->lock);
	pd->pd.power_off = exynos_pd_power_off;
	pd->pd.power_on = exynos_pd_power_on;
	pd->local_pwr_cfg = pm_domain_cfg->local_pwr_cfg;

	of_property_read_u32(np, "samsung,tzpc-addr", &pd->tzpc_addr);
	/* Use of_iomap() so shared CMU_AUD/SYSREG ranges do not conflict with request_mem_region(). */
	pd->cmu_base = of_iomap(np, 1);
	if (pd->cmu_base) {
		pd->cmu_save = devm_kcalloc(dev,
					    ARRAY_SIZE(exynos2100_aud_cmu_offs),
					    sizeof(*pd->cmu_save), GFP_KERNEL);
		if (!pd->cmu_save)
			return -ENOMEM;
	}
	pd->sysreg_base = of_iomap(np, 2);

	/*
	 * Some Samsung platforms with bootloaders turning on the splash-screen
	 * and handing it over to the kernel, requires the power-domains to be
	 * reset during boot.
	 */
	if (IS_ENABLED(CONFIG_ARM) &&
	    of_device_is_compatible(np, "samsung,exynos4210-pd"))
		exynos_pd_power_off(&pd->pd);

	if (of_property_read_bool(np, "samsung,always-on"))
		pd->pd.flags |= GENPD_FLAG_ALWAYS_ON;

	on = readl_relaxed(pd->base + 0x4) & pd->local_pwr_cfg;
	initial_on = !!on;
	if (!on && (pd->pd.flags & GENPD_FLAG_ALWAYS_ON)) {
		ret = exynos_pd_power_on(&pd->pd);
		if (ret) {
			dev_err(dev, "failed to power on domain: %d\n", ret);
			return ret;
		}
		on = readl_relaxed(pd->base + 0x4) & pd->local_pwr_cfg;
	}

	if (pd->tzpc_addr && initial_on) {
		unsigned long tzpc_a0 = 0, tzpc_a1 = 0;

		mutex_lock(&pd->lock);
		ret = exynos_pd_tzpc_smc(pd, true, &tzpc_a0, &tzpc_a1);
		mutex_unlock(&pd->lock);
		if (ret)
			dev_err(dev,
				"TZPC init failed for %s (initial_on=%d, res.a0=0x%lx, res.a1=0x%lx)\n",
				pd->pd.name, initial_on, tzpc_a0, tzpc_a1);
		else
			dev_info(dev,
				 "TZPC init for %s: initial_on=%d res.a0=0x%lx res.a1=0x%lx\n",
				 pd->pd.name, initial_on, tzpc_a0, tzpc_a1);
	}

	platform_set_drvdata(pdev, pd);
	pm_genpd_init(&pd->pd, NULL, !on);
	ret = of_genpd_add_provider_simple(np, &pd->pd);

	if (ret == 0 && (pd->tzpc_addr || pd->cmu_base))
		(void)device_create_file(dev, &dev_attr_power_cycle_test);

	if (ret == 0 && of_parse_phandle_with_args(np, "power-domains",
				      "#power-domain-cells", 0, &parent) == 0) {
		child.np = np;
		child.args_count = 0;

		if (of_genpd_add_subdomain(&parent, &child))
			pr_warn("%pOF failed to add subdomain: %pOF\n",
				parent.np, child.np);
		else
			pr_info("%pOF has as child subdomain: %pOF.\n",
				parent.np, child.np);
	}

	pm_runtime_enable(dev);
	return ret;
}

static struct platform_driver exynos_pd_driver = {
	.probe	= exynos_pd_probe,
	.driver	= {
		.name		= "exynos-pd",
		.of_match_table	= exynos_pm_domain_of_match,
		.suppress_bind_attrs = true,
	}
};

static __init int exynos4_pm_init_power_domain(void)
{
	return platform_driver_register(&exynos_pd_driver);
}
core_initcall(exynos4_pm_init_power_domain);
