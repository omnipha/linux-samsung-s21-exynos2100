// SPDX-License-Identifier: GPL-2.0
/*
 * PCIe host controller driver for Samsung Exynos SoCs
 *
 * Copyright (C) 2013-2020 Samsung Electronics Co., Ltd.
 *		https://www.samsung.com
 *
 * Author: Jingoo Han <jg1.han@samsung.com>
 *	   Jaehoon Chung <jh80.chung@samsung.com>
 */

#include <linux/capability.h>
#include <linux/clk.h>
#include <linux/delay.h>
#include <linux/gpio/consumer.h>
#include <linux/interrupt.h>
#include <linux/kernel.h>
#include <linux/init.h>
#include <linux/mfd/syscon.h>
#include <linux/mutex.h>
#include <linux/pci.h>
#include <linux/pinctrl/consumer.h>
#include <linux/platform_device.h>
#include <linux/phy/phy.h>
#include <linux/regmap.h>
#include <linux/regulator/consumer.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>

#include "pcie-designware.h"

#define to_exynos_pcie(x)	dev_get_drvdata((x)->dev)

/* PCIe ELBI registers */
#define PCIE_IRQ_PULSE			0x000
#define IRQ_INTA_ASSERT			BIT(0)
#define IRQ_INTB_ASSERT			BIT(2)
#define IRQ_INTC_ASSERT			BIT(4)
#define IRQ_INTD_ASSERT			BIT(6)
#define PCIE_IRQ_LEVEL			0x004
#define PCIE_IRQ_SPECIAL		0x008
#define PCIE_IRQ_EN_PULSE		0x00c
#define PCIE_IRQ_EN_LEVEL		0x010
#define PCIE_IRQ_EN_SPECIAL		0x014
#define PCIE_SW_WAKE			0x018
#define PCIE_BUS_EN			BIT(1)
#define PCIE_CORE_RESET			0x01c
#define PCIE_CORE_RESET_ENABLE		BIT(0)
#define PCIE_STICKY_RESET		0x020
#define PCIE_NONSTICKY_RESET		0x024
#define PCIE_APP_INIT_RESET		0x028
#define PCIE_APP_LTSSM_ENABLE		0x02c
#define PCIE_ELBI_RDLH_LINKUP		0x074
#define PCIE_ELBI_XMLH_LINKUP		BIT(4)
#define PCIE_ELBI_LTSSM_ENABLE		0x1
#define PCIE_ELBI_SLV_AWMISC		0x11c
#define PCIE_ELBI_SLV_ARMISC		0x120
#define PCIE_ELBI_SLV_DBI_ENABLE	BIT(21)

/* Exynos2100 HSI1 CMU, SYSREG, PMU, and Gen2 ELBI/PCS registers */
#define EXYNOS2100_HSI1_PCIE_MUX_USER	0x0620
#define EXYNOS2100_HSI1_PCIE_REF_GATE	0x2000
#define EXYNOS2100_HSI1_PCIE_DBI_GATE	0x2024
#define EXYNOS2100_HSI1_PCIE_PHY_GATE	0x2028
#define EXYNOS2100_HSI1_PCIE_MSTR_GATE	0x202c
#define EXYNOS2100_HSI1_PCIE_APB_GATE	0x2030
#define EXYNOS2100_HSI1_PCIE_PCS_GATE	0x2034
#define EXYNOS2100_HSI1_PCIE_SLV_GATE	0x2038
#define EXYNOS2100_CLK_GATE_MANUAL	BIT(20)
#define EXYNOS2100_CLK_GATE_ENABLE	BIT(21)
#define EXYNOS2100_CLK_GATE_HWACG	BIT(28)

#define EXYNOS2100_HSI1_QCH_REF		0x3000
#define EXYNOS2100_HSI1_QCH_APB		0x303c
#define EXYNOS2100_HSI1_QCH_DBI		0x3040
#define EXYNOS2100_HSI1_QCH_MSTR	0x3044
#define EXYNOS2100_HSI1_QCH_PCS		0x3048
#define EXYNOS2100_HSI1_QCH_PHY		0x304c
#define EXYNOS2100_QCH_ENABLE		BIT(0)
#define EXYNOS2100_QCH_CLOCK_REQ	BIT(1)

#define EXYNOS2100_PMU_PCIE_PHY_CTRL	0x071c
#define EXYNOS2100_PMU_PHY_TCXO_CON	0x3e10
#define EXYNOS2100_PMU_TCXO_FAR_BIT	BIT(3)

#define EXYNOS2100_SYSREG_HSI1_CTRL0	0x1044
#define EXYNOS2100_SYSREG_HSI1_PHY_CTRL	0x1050
#define EXYNOS2100_SYSREG_GEN4_NCLKOFF	0x1064

#define EXYNOS2100_PCIE_APP_REQ_EXIT_L1	0x00f4
#define EXYNOS2100_PCIE_LINKDOWN_RST	0x01b8
#define EXYNOS2100_PCIE_SOFT_CORE_RESET	0x01d0
#define EXYNOS2100_PCIE_QCH_SEL		0x02c8
#define EXYNOS2100_PCIE_L12ERR_CTRL	0x02f0
#define EXYNOS2100_PCS_RX_ELECIDLE	0x00ec
#define EXYNOS2100_PCS_IGNORE_ELECIDLE	BIT(3)
#define EXYNOS2100_PHY_PLL_STATE	0x00bc

struct exynos_pcie {
	struct dw_pcie			pci;
	void __iomem			*phy_base;
	void __iomem			*pcs_base;
	void __iomem			*cmu_base;
	struct regmap			*sysreg;
	struct regmap			*pmu;
	struct clk_bulk_data		*clks;
	int				num_clks;
	struct phy			*phy;
	struct gpio_desc		*perst;
	struct regulator		*vpcie;
	struct pinctrl			*pinctrl;
	struct pinctrl_state		*pinctrl_active;
	struct mutex			stage_lock;
	unsigned int			stage;
	bool				is_exynos2100;
	bool				vpcie_enabled;
	bool				clks_enabled;
	bool				irq_requested;
	bool				host_attempted;
	bool				host_initialized;
	struct regulator_bulk_data	supplies[2];
};

static void exynos2100_hsi1_gate(struct exynos_pcie *ep, u32 reg)
{
	u32 val = readl(ep->cmu_base + reg);

	/*
	 * Exynos2100 CMU gates only honor CG_VAL (BIT(21)) when MANUAL (BIT(20))
	 * is set and automatic HWACG (BIT(28)) is disabled.
	 */
	val |= EXYNOS2100_CLK_GATE_MANUAL | EXYNOS2100_CLK_GATE_ENABLE;
	val &= ~EXYNOS2100_CLK_GATE_HWACG;
	writel(val, ep->cmu_base + reg);
}

static void exynos2100_hsi1_qch_req(struct exynos_pcie *ep, u32 reg)
{
	u32 val = readl(ep->cmu_base + reg);

	val &= ~EXYNOS2100_QCH_ENABLE;
	val |= EXYNOS2100_QCH_CLOCK_REQ;
	writel(val, ep->cmu_base + reg);
}

static void exynos2100_pcie_enable_clocks(struct exynos_pcie *ep)
{
	u32 val;

	/* Select CLKCMU_HSI1_PCIE and ungate every Gen2 clock path. */
	val = readl(ep->cmu_base + EXYNOS2100_HSI1_PCIE_MUX_USER);
	writel(val | BIT(4), ep->cmu_base + EXYNOS2100_HSI1_PCIE_MUX_USER);

	exynos2100_hsi1_gate(ep, EXYNOS2100_HSI1_PCIE_REF_GATE);
	exynos2100_hsi1_gate(ep, EXYNOS2100_HSI1_PCIE_DBI_GATE);
	exynos2100_hsi1_gate(ep, EXYNOS2100_HSI1_PCIE_PHY_GATE);
	exynos2100_hsi1_gate(ep, EXYNOS2100_HSI1_PCIE_MSTR_GATE);
	exynos2100_hsi1_gate(ep, EXYNOS2100_HSI1_PCIE_APB_GATE);
	exynos2100_hsi1_gate(ep, EXYNOS2100_HSI1_PCIE_PCS_GATE);
	exynos2100_hsi1_gate(ep, EXYNOS2100_HSI1_PCIE_SLV_GATE);

	/* Keep HSI1 PCIE_GEN2 Q-channels requested during bring-up. */
	exynos2100_hsi1_qch_req(ep, EXYNOS2100_HSI1_QCH_REF);
	exynos2100_hsi1_qch_req(ep, EXYNOS2100_HSI1_QCH_APB);
	exynos2100_hsi1_qch_req(ep, EXYNOS2100_HSI1_QCH_DBI);
	exynos2100_hsi1_qch_req(ep, EXYNOS2100_HSI1_QCH_MSTR);
	exynos2100_hsi1_qch_req(ep, EXYNOS2100_HSI1_QCH_PCS);
	exynos2100_hsi1_qch_req(ep, EXYNOS2100_HSI1_QCH_PHY);
}

static void exynos2100_pcie_check_rx_elecidle(struct exynos_pcie *ep, bool ignore)
{
	u32 val = readl(ep->pcs_base + EXYNOS2100_PCS_RX_ELECIDLE);

	if (ignore)
		val |= EXYNOS2100_PCS_IGNORE_ELECIDLE;
	else
		val &= ~EXYNOS2100_PCS_IGNORE_ELECIDLE;
	writel(val, ep->pcs_base + EXYNOS2100_PCS_RX_ELECIDLE);
}

static int exynos2100_pcie_phy_all_pwrdn_clear(struct exynos_pcie *ep)
{
	u32 val;
	int ret;

	ret = regmap_update_bits(ep->sysreg, EXYNOS2100_SYSREG_HSI1_PHY_CTRL,
				 BIT(12), BIT(12));
	if (ret)
		return ret;

	val = readl(ep->pcs_base + 0x100);
	val &= ~BIT(6);
	writel(val, ep->pcs_base + 0x100);

	val = readl(ep->pcs_base + 0x104);
	val &= ~BIT(7);
	writel(val, ep->pcs_base + 0x104);

	writel(0xc0, ep->phy_base + (0x20 * 4));
	writel(0x7e, ep->phy_base + (0x57 * 4));
	return 0;
}

static int exynos2100_pcie_phy_init(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	/* Exynos2100 Ch0 HS1 Gen2 26MHz PHY tables (pcie-exynos2100-v0-cal). */
	static const u32 cmn[] = {
		0x01, 0xe1, 0x05, 0x00, 0x88, 0x88, 0x88, 0x0c,
		0x91, 0x45, 0x65, 0x24, 0x33, 0x18, 0xe3, 0xfc,
		0xd8, 0x05, 0xe6, 0x80, 0x00, 0x00, 0x00, 0x00,
		0x60, 0x11, 0x01, 0xa0, 0x10, 0x04, 0x27, 0x88,
		0xc0, 0xff, 0x9b, 0x52, 0x22, 0x30, 0x4f, 0xdc,
		0x40, 0x00, 0x00, 0x00, 0x00, 0x0b, 0x00, 0x80,
	};
	static const u32 trsv[] = {
		0x31, 0x40, 0x37, 0x99, 0x85, 0x00, 0xc0, 0xff,
		0xff, 0x3f, 0x8c, 0xc8, 0x02, 0x01, 0x88, 0x80,
		0x06, 0x90, 0x6c, 0x66, 0x09, 0x60, 0x42, 0x48,
		0xc8, 0x50, 0x0e, 0x33, 0x58, 0xe7, 0x20, 0x22,
		0x80, 0x38, 0x05, 0x85, 0x00, 0x00, 0x00, 0x7e,
		0x00, 0x00, 0x55, 0x15, 0xac, 0xaa, 0x3e, 0x00,
		0x00, 0x00, 0x20, 0x3f, 0x00, 0x03, 0x40, 0x00,
		0x10, 0x07, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40,
		0x05, 0x85, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00,
	};
	u32 pmu_before, pmu_after;
	u32 sr0_before, sr0_after;
	u32 src_before, src_after;
	u32 val, pll;
	int ret;
	int i;

	ret = regmap_read(ep->pmu, EXYNOS2100_PMU_PCIE_PHY_CTRL, &pmu_before);
	if (ret)
		return ret;
	ret = regmap_update_bits(ep->pmu, EXYNOS2100_PMU_PCIE_PHY_CTRL,
				 BIT(0), BIT(0));
	if (ret)
		return ret;
	ret = regmap_read(ep->pmu, EXYNOS2100_PMU_PCIE_PHY_CTRL, &pmu_after);
	if (ret)
		return ret;

	ret = regmap_read(ep->sysreg, EXYNOS2100_SYSREG_HSI1_CTRL0, &sr0_before);
	if (ret)
		return ret;
	ret = regmap_write(ep->sysreg, EXYNOS2100_SYSREG_HSI1_CTRL0,
			   sr0_before | BIT(1));
	if (ret)
		return ret;
	ret = regmap_read(ep->sysreg, EXYNOS2100_SYSREG_HSI1_CTRL0, &sr0_after);
	if (ret)
		return ret;

	ret = regmap_read(ep->sysreg, EXYNOS2100_SYSREG_HSI1_PHY_CTRL,
			  &src_before);
	if (ret)
		return ret;
	val = src_before;
	val &= ~GENMASK(7, 2);
	val |= 0x3 << 2;
	val &= ~BIT(1);
	val |= BIT(12);
	ret = regmap_write(ep->sysreg, EXYNOS2100_SYSREG_HSI1_PHY_CTRL, val);
	if (ret)
		return ret;
	ret = regmap_read(ep->sysreg, EXYNOS2100_SYSREG_HSI1_PHY_CTRL,
			  &src_after);
	if (ret)
		return ret;

	dev_info(pci->dev,
		 "Exynos2100 PCIe0 PHY syscon: pmu+0x71c %08x->%08x sysreg+0x1044 %08x->%08x sysreg+0x1050 %08x->%08x\n",
		 pmu_before, pmu_after, sr0_before, sr0_after,
		 src_before, src_after);

	ret = exynos2100_pcie_phy_all_pwrdn_clear(ep);
	if (ret)
		return ret;

	/* PHY / MAC / PCS reset sequence. */
	writel(0x1, pci->elbi_base + 0x288);
	writel(0x1, pci->elbi_base + 0x290);
	writel(0x1, pci->elbi_base + 0x294);
	writel(0x1, pci->elbi_base + 0x28c);
	udelay(10);
	writel(0x0, pci->elbi_base + 0x288);
	writel(0x0, pci->elbi_base + 0x290);
	writel(0x0, pci->elbi_base + 0x294);
	writel(0x0, pci->elbi_base + 0x28c);
	udelay(10);
	writel(0x1, pci->elbi_base + 0x288);

	for (i = 0; i < ARRAY_SIZE(cmn); i++)
		writel(cmn[i], ep->phy_base + i * 4);
	for (i = 0; i < ARRAY_SIZE(trsv); i++)
		writel(trsv[i], ep->phy_base + (0x30 + i) * 4);

	writel(0x70, ep->pcs_base + 0xf8);
	writel(0x87, ep->pcs_base + 0x100);
	writel(0x50, ep->pcs_base + 0x104);
	val = readl(ep->pcs_base + 0x0c);
	writel((val & ~BIT(1)) | BIT(4), ep->pcs_base + 0x0c);

	mdelay(1);
	writel(0x1, pci->elbi_base + 0x290);
	writel(0x1, pci->elbi_base + 0x294);
	writel(0x1, pci->elbi_base + 0x28c);
	mdelay(5);

	pll = readl(ep->phy_base + EXYNOS2100_PHY_PLL_STATE);
	dev_info(pci->dev, "Exynos2100 PCIe0 PHY PLL state: 0x%08x\n", pll);

	return 0;
}

static void exynos_pcie_writel(void __iomem *base, u32 val, u32 reg)
{
	writel(val, base + reg);
}

static u32 exynos_pcie_readl(void __iomem *base, u32 reg)
{
	return readl(base + reg);
}

static void exynos_pcie_sideband_dbi_w_mode(struct exynos_pcie *ep, bool on)
{
	struct dw_pcie *pci = &ep->pci;
	u32 val;

	val = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_SLV_AWMISC);
	if (on)
		val |= PCIE_ELBI_SLV_DBI_ENABLE;
	else
		val &= ~PCIE_ELBI_SLV_DBI_ENABLE;
	exynos_pcie_writel(pci->elbi_base, val, PCIE_ELBI_SLV_AWMISC);
}

static void exynos_pcie_sideband_dbi_r_mode(struct exynos_pcie *ep, bool on)
{
	struct dw_pcie *pci = &ep->pci;
	u32 val;

	val = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_SLV_ARMISC);
	if (on)
		val |= PCIE_ELBI_SLV_DBI_ENABLE;
	else
		val &= ~PCIE_ELBI_SLV_DBI_ENABLE;
	exynos_pcie_writel(pci->elbi_base, val, PCIE_ELBI_SLV_ARMISC);
}

static void exynos_pcie_assert_core_reset(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	u32 val;

	val = exynos_pcie_readl(pci->elbi_base, PCIE_CORE_RESET);
	val &= ~PCIE_CORE_RESET_ENABLE;
	exynos_pcie_writel(pci->elbi_base, val, PCIE_CORE_RESET);
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_STICKY_RESET);
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_NONSTICKY_RESET);
}

static void exynos_pcie_deassert_core_reset(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	u32 val;

	val = exynos_pcie_readl(pci->elbi_base, PCIE_CORE_RESET);
	val |= PCIE_CORE_RESET_ENABLE;

	exynos_pcie_writel(pci->elbi_base, val, PCIE_CORE_RESET);
	exynos_pcie_writel(pci->elbi_base, 1, PCIE_STICKY_RESET);
	exynos_pcie_writel(pci->elbi_base, 1, PCIE_NONSTICKY_RESET);
	exynos_pcie_writel(pci->elbi_base, 1, PCIE_APP_INIT_RESET);
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_APP_INIT_RESET);
}

static int exynos_pcie_start_link(struct dw_pcie *pci)
{
	struct exynos_pcie *ep = to_exynos_pcie(pci);
	u32 val;

	if (ep->is_exynos2100) {
		exynos2100_pcie_check_rx_elecidle(ep, false);
		if (ep->perst) {
			/* Deassert PERST (active low -> logical 0 = physical HIGH). */
			gpiod_set_value_cansleep(ep->perst, 0);
			usleep_range(20000, 22000);
		}
	}

	val = exynos_pcie_readl(pci->elbi_base, PCIE_SW_WAKE);
	val &= ~PCIE_BUS_EN;
	exynos_pcie_writel(pci->elbi_base, val, PCIE_SW_WAKE);

	/* assert LTSSM enable */
	exynos_pcie_writel(pci->elbi_base, PCIE_ELBI_LTSSM_ENABLE,
			  PCIE_APP_LTSSM_ENABLE);
	return 0;
}

static void exynos_pcie_clear_irq_pulse(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	u32 val = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_PULSE);

	if (val)
		exynos_pcie_writel(pci->elbi_base, val, PCIE_IRQ_PULSE);
}

static irqreturn_t exynos_pcie_irq_handler(int irq, void *arg)
{
	struct exynos_pcie *ep = arg;
	struct dw_pcie *pci = &ep->pci;
	u32 val;

	if (ep->is_exynos2100 && ep->stage < 2)
		return IRQ_NONE;

	val = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_PULSE);
	if (!val)
		return IRQ_NONE;

	exynos_pcie_writel(pci->elbi_base, val, PCIE_IRQ_PULSE);
	return IRQ_HANDLED;
}

static void exynos_pcie_enable_irq_pulse(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	u32 val = IRQ_INTA_ASSERT | IRQ_INTB_ASSERT |
		  IRQ_INTC_ASSERT | IRQ_INTD_ASSERT;

	exynos_pcie_writel(pci->elbi_base, val, PCIE_IRQ_EN_PULSE);
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_IRQ_EN_LEVEL);
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_IRQ_EN_SPECIAL);
}

static void exynos_pcie_disable_irq_pulse(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;

	exynos_pcie_writel(pci->elbi_base, 0, PCIE_IRQ_EN_PULSE);
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_IRQ_EN_LEVEL);
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_IRQ_EN_SPECIAL);
	exynos_pcie_clear_irq_pulse(ep);
}

static u32 exynos_pcie_read_dbi(struct dw_pcie *pci, void __iomem *base,
				u32 reg, size_t size)
{
	struct exynos_pcie *ep = to_exynos_pcie(pci);
	u32 val;

	if (ep->is_exynos2100) {
		dw_pcie_read(base + reg, size, &val);
		return val;
	}

	exynos_pcie_sideband_dbi_r_mode(ep, true);
	dw_pcie_read(base + reg, size, &val);
	exynos_pcie_sideband_dbi_r_mode(ep, false);
	return val;
}

static void exynos_pcie_write_dbi(struct dw_pcie *pci, void __iomem *base,
				  u32 reg, size_t size, u32 val)
{
	struct exynos_pcie *ep = to_exynos_pcie(pci);

	if (ep->is_exynos2100) {
		dw_pcie_write(base + reg, size, val);
		return;
	}

	exynos_pcie_sideband_dbi_w_mode(ep, true);
	dw_pcie_write(base + reg, size, val);
	exynos_pcie_sideband_dbi_w_mode(ep, false);
}

static int exynos_pcie_rd_own_conf(struct pci_bus *bus, unsigned int devfn,
				   int where, int size, u32 *val)
{
	struct dw_pcie *pci = to_dw_pcie_from_pp(bus->sysdata);

	if (PCI_SLOT(devfn))
		return PCIBIOS_DEVICE_NOT_FOUND;

	*val = dw_pcie_read_dbi(pci, where, size);
	return PCIBIOS_SUCCESSFUL;
}

static int exynos_pcie_wr_own_conf(struct pci_bus *bus, unsigned int devfn,
				   int where, int size, u32 val)
{
	struct dw_pcie *pci = to_dw_pcie_from_pp(bus->sysdata);

	if (PCI_SLOT(devfn))
		return PCIBIOS_DEVICE_NOT_FOUND;

	dw_pcie_write_dbi(pci, where, size, val);
	return PCIBIOS_SUCCESSFUL;
}

static struct pci_ops exynos_pci_ops = {
	.read = exynos_pcie_rd_own_conf,
	.write = exynos_pcie_wr_own_conf,
};

static bool exynos_pcie_link_up(struct dw_pcie *pci)
{
	struct exynos_pcie *ep = to_exynos_pcie(pci);
	u32 val = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);

	if (ep->is_exynos2100) {
		val &= 0x1f;
		return val >= 0x0d && val <= 0x14;
	}

	return val & PCIE_ELBI_XMLH_LINKUP;
}

/*
 * Confirm DBI responsiveness before entering DWC core setup so
 * dw_pcie_iatu_detect() never trips over 0xffffffff -> unmapped +0x300000.
 */
static int exynos2100_pcie_check_dbi(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	u32 id, iatu_vp;

	exynos2100_pcie_check_rx_elecidle(ep, true);
	id = dw_pcie_readl_dbi(pci, PCI_VENDOR_ID);
	iatu_vp = dw_pcie_readl_dbi(pci, PCIE_ATU_VIEWPORT);
	exynos2100_pcie_check_rx_elecidle(ep, false);

	dev_info(pci->dev,
		 "Exynos2100 PCIe0 DBI check: id=0x%08x iatu_vp=0x%08x\n",
		 id, iatu_vp);

	if (id == 0xffffffff || id == 0 || iatu_vp == 0xffffffff) {
		dev_err(pci->dev,
			"Exynos2100 PCIe0 DBI unresponsive (id=0x%08x iatu_vp=0x%08x); aborting before iATU detect\n",
			id, iatu_vp);
		return -EIO;
	}

	return 0;
}

static void exynos2100_pcie_disable_aspm(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	u8 offset;
	u32 before, after;

	offset = dw_pcie_find_capability(pci, PCI_CAP_ID_EXP);
	if (!offset) {
		dev_warn(pci->dev, "Exynos2100 PCIe0: PCI_CAP_ID_EXP not found\n");
		return;
	}

	/*
	 * Mask L0s/L1 on the Root Port so bus scan does not enable ASPM L1
	 * before Exynos2100 L1/QCH support is proven.
	 */
	dw_pcie_dbi_ro_wr_en(pci);
	before = dw_pcie_readl_dbi(pci, offset + PCI_EXP_LNKCAP);
	dw_pcie_writel_dbi(pci, offset + PCI_EXP_LNKCAP,
			   before & ~(PCI_EXP_LNKCAP_ASPM_L0S |
				      PCI_EXP_LNKCAP_ASPM_L1));
	after = dw_pcie_readl_dbi(pci, offset + PCI_EXP_LNKCAP);
	dw_pcie_dbi_ro_wr_dis(pci);

	dev_info(pci->dev,
		 "Exynos2100 PCIe0 Root Port LNKCAP ASPM mask: 0x%08x -> 0x%08x\n",
		 before, after);
}

static int exynos_pcie_host_init(struct dw_pcie_rp *pp)
{
	struct dw_pcie *pci = to_dw_pcie_from_pp(pp);
	struct exynos_pcie *ep = to_exynos_pcie(pci);
	u32 val;
	int ret;

	pp->bridge->ops = &exynos_pci_ops;

	if (ep->is_exynos2100) {
		if (ep->stage < 3)
			return -EINVAL;

		if (ep->perst)
			gpiod_set_value_cansleep(ep->perst, 1);

		writel(0, pci->elbi_base + EXYNOS2100_PCIE_L12ERR_CTRL);
		ret = exynos2100_pcie_check_dbi(ep);
		if (ret)
			return ret;

		exynos2100_pcie_check_rx_elecidle(ep, true);
		exynos2100_pcie_disable_aspm(ep);

		val = exynos_pcie_readl(pci->elbi_base,
					EXYNOS2100_PCIE_APP_REQ_EXIT_L1);
		val |= BIT(0) | BIT(4);
		exynos_pcie_writel(pci->elbi_base, val,
				   EXYNOS2100_PCIE_APP_REQ_EXIT_L1);
		exynos_pcie_writel(pci->elbi_base, BIT(1),
				   EXYNOS2100_PCIE_LINKDOWN_RST);

		exynos_pcie_enable_irq_pulse(ep);
		return 0;
	}

	exynos_pcie_assert_core_reset(ep);

	phy_init(ep->phy);
	phy_power_on(ep->phy);

	exynos_pcie_deassert_core_reset(ep);
	exynos_pcie_enable_irq_pulse(ep);

	return 0;
}

static void exynos_pcie_host_deinit(struct dw_pcie_rp *pp)
{
	struct dw_pcie *pci = to_dw_pcie_from_pp(pp);
	struct exynos_pcie *ep = to_exynos_pcie(pci);

	if (!ep->is_exynos2100)
		return;

	exynos_pcie_disable_irq_pulse(ep);
	if (ep->perst)
		gpiod_set_value_cansleep(ep->perst, 1);
}

static const struct dw_pcie_host_ops exynos_pcie_host_ops = {
	.init = exynos_pcie_host_init,
	.deinit = exynos_pcie_host_deinit,
};

static int exynos_add_pcie_port(struct exynos_pcie *ep,
				struct platform_device *pdev)
{
	struct dw_pcie *pci = &ep->pci;
	struct dw_pcie_rp *pp = &pci->pp;
	struct device *dev = &pdev->dev;
	int ret;

	pp->irq = platform_get_irq(pdev, 0);
	if (pp->irq < 0)
		return pp->irq;

	if (ep->is_exynos2100) {
		exynos_pcie_disable_irq_pulse(ep);
		ret = request_irq(pp->irq, exynos_pcie_irq_handler,
				  IRQF_SHARED, "exynos-pcie", ep);
		if (ret) {
			dev_err(dev, "failed to request irq %d: %d\n", pp->irq, ret);
			return ret;
		}
		ep->irq_requested = true;

		pp->ops = &exynos_pcie_host_ops;
		pp->msi_irq[0] = -ENODEV;
		pp->defer_probe = true;
		pp->defer_ep_bind = true;

		ret = dw_pcie_host_init(pp);
		if (ret) {
			dev_err(dev, "failed to initialize host: %d\n", ret);
			exynos_pcie_disable_irq_pulse(ep);
			if (ep->perst)
				gpiod_set_value_cansleep(ep->perst, 1);
			free_irq(pp->irq, ep);
			ep->irq_requested = false;
			return ret;
		}
		return 0;
	}

	ret = devm_request_irq(dev, pp->irq, exynos_pcie_irq_handler,
			       IRQF_SHARED, "exynos-pcie", ep);
	if (ret) {
		dev_err(dev, "failed to request irq\n");
		return ret;
	}

	pp->ops = &exynos_pcie_host_ops;
	pp->msi_irq[0] = -ENODEV;

	ret = dw_pcie_host_init(pp);
	if (ret) {
		dev_err(dev, "failed to initialize host\n");
		return ret;
	}

	return 0;
}

static int exynos2100_pcie_set_stage(struct exynos_pcie *ep, unsigned int target)
{
	struct dw_pcie *pci = &ep->pci;
	struct device *dev = pci->dev;
	u32 mux, dbi_gate, ctrl_gate, linkup, tcxo, gen4;
	u32 irq_pulse, irq_level, irq_spec;
	int ret;

	if (target == ep->stage)
		return 0;

	if (target == 0) {
		if (ep->stage == 1) {
			if (ep->vpcie) {
				ret = regulator_disable(ep->vpcie);
				if (ret)
					return ret;
			}
			ep->vpcie_enabled = false;
			ep->stage = 0;
			dev_info(dev, "Exynos2100 PCIe0 stage 0: vpcie (wlan_power) disabled\n");
			return 0;
		}

		dev_warn(dev,
			 "Exynos2100 PCIe0 stage %u cannot be software-reset without untested PHY/CMU teardown; reboot to return to stage 0\n",
			 ep->stage);
		return -EBUSY;
	}

	if (target != ep->stage + 1) {
		dev_warn(dev,
			 "Exynos2100 PCIe0 stage jump %u -> %u rejected; advance one stage at a time\n",
			 ep->stage, target);
		return -EINVAL;
	}

	switch (target) {
	case 1:
		if (ep->vpcie) {
			ret = regulator_enable(ep->vpcie);
			if (ret) {
				dev_err(dev, "Exynos2100 PCIe0 stage 1 failed to enable vpcie: %d\n",
					ret);
				return ret;
			}
		}
		ep->vpcie_enabled = true;
		ep->stage = 1;
		dev_info(dev, "Exynos2100 PCIe0 stage 1: vpcie (wlan_power / WL_REG_ON) enabled\n");
		return 0;

	case 2:
		ret = pinctrl_select_state(ep->pinctrl, ep->pinctrl_active);
		if (ret) {
			dev_err(dev, "Exynos2100 PCIe0 stage 2 failed to select active pinctrl: %d\n",
				ret);
			return ret;
		}
		if (ep->perst) {
			ret = gpiod_direction_output(ep->perst, 1);
			if (ret) {
				dev_err(dev, "Exynos2100 PCIe0 stage 2 failed to assert PERST: %d\n",
					ret);
				return ret;
			}
		}
		/* Ensure HSI TCXO_FAR, PHY isolation release, and Gen4 nclkoff clear. */
		ret = regmap_update_bits(ep->pmu, EXYNOS2100_PMU_PHY_TCXO_CON,
					 EXYNOS2100_PMU_TCXO_FAR_BIT,
					 EXYNOS2100_PMU_TCXO_FAR_BIT);
		if (ret) {
			dev_err(dev, "Exynos2100 PCIe0 stage 2 TCXO_FAR failed: %d\n",
				ret);
			return ret;
		}
		ret = regmap_update_bits(ep->pmu, EXYNOS2100_PMU_PCIE_PHY_CTRL,
					 BIT(0), BIT(0));
		if (ret) {
			dev_err(dev, "Exynos2100 PCIe0 stage 2 PMU isolation release failed: %d\n",
				ret);
			return ret;
		}
		ret = regmap_update_bits(ep->sysreg, EXYNOS2100_SYSREG_GEN4_NCLKOFF,
					 BIT(1), 0);
		if (ret) {
			dev_err(dev, "Exynos2100 PCIe0 stage 2 GEN4_NCLKOFF clear failed: %d\n",
				ret);
			return ret;
		}

		ret = clk_bulk_prepare_enable(ep->num_clks, ep->clks);
		if (ret) {
			dev_err(dev, "Exynos2100 PCIe0 stage 2 failed to enable CMU clock: %d\n",
				ret);
			return ret;
		}
		ep->clks_enabled = true;
		exynos2100_pcie_enable_clocks(ep);
		writel(0, pci->elbi_base + EXYNOS2100_PCIE_L12ERR_CTRL);
		mux = readl(ep->cmu_base + EXYNOS2100_HSI1_PCIE_MUX_USER);
		dbi_gate = readl(ep->cmu_base + EXYNOS2100_HSI1_PCIE_DBI_GATE);
		ctrl_gate = readl(ep->cmu_base + EXYNOS2100_HSI1_PCIE_APB_GATE);
		regmap_read(ep->pmu, EXYNOS2100_PMU_PHY_TCXO_CON, &tcxo);
		regmap_read(ep->sysreg, EXYNOS2100_SYSREG_GEN4_NCLKOFF, &gen4);
		linkup = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);
		ep->stage = 2;
		dev_info(dev,
			 "Exynos2100 PCIe0 stage 2: HSI1 clocks ungated, active pinctrl selected, PERST asserted (mux=0x%08x dbi_gate=0x%08x ctrl_gate=0x%08x tcxo=0x%08x gen4=0x%08x linkup=0x%08x)\n",
			 mux, dbi_gate, ctrl_gate, tcxo, gen4, linkup);
		return 0;

	case 3:
		ret = exynos2100_pcie_phy_init(ep);
		if (ret) {
			dev_err(dev, "Exynos2100 PCIe0 stage 3 PHY init failed: %d\n",
				ret);
			return ret;
		}
		/* Establish a clean DWC core after PHY setup. */
		writel(0, pci->elbi_base + EXYNOS2100_PCIE_SOFT_CORE_RESET);
		udelay(20);
		writel(1, pci->elbi_base + EXYNOS2100_PCIE_SOFT_CORE_RESET);
		usleep_range(1000, 1200);
		/* Keep AXI/APB/PMU clocks ungated and clear NCLK_OFF for DBI. */
		writel(readl(pci->elbi_base + EXYNOS2100_PCIE_QCH_SEL) &
		       ~GENMASK(11, 0),
		       pci->elbi_base + EXYNOS2100_PCIE_QCH_SEL);
		writel(0, pci->elbi_base + EXYNOS2100_PCIE_L12ERR_CTRL);
		ret = exynos2100_pcie_check_dbi(ep);
		if (ret)
			return ret;
		ep->stage = 3;
		dev_info(dev, "Exynos2100 PCIe0 stage 3: PHY initialized, DWC core reset, DBI live\n");
		return 0;

	case 4:
		if (ep->host_attempted) {
			dev_warn(dev, "Exynos2100 PCIe0 stage 4 already attempted; reboot to retry cleanly\n");
			return -EBUSY;
		}
		ep->host_attempted = true;
		ret = exynos_add_pcie_port(ep, to_platform_device(dev));
		if (ret)
			return ret;
		ep->host_initialized = true;
		ep->stage = 4;
		linkup = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);
		irq_pulse = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_PULSE);
		irq_level = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_LEVEL);
		irq_spec = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_SPECIAL);
		dev_info(dev,
			 "Exynos2100 PCIe0 stage 4: RC ready and link up (scan deferred; linkup=0x%08x irq=0x%08x/%08x/%08x)\n",
			 linkup, irq_pulse, irq_level, irq_spec);
		return 0;

	case 5:
		ret = dw_pcie_host_scan_bus(&pci->pp);
		if (ret)
			return ret;
		ep->stage = 5;
		linkup = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);
		irq_pulse = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_PULSE);
		irq_level = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_LEVEL);
		irq_spec = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_SPECIAL);
		dev_info(dev,
			 "Exynos2100 PCIe0 stage 5: bus scanned (resource assign/portdrv deferred; linkup=0x%08x irq=0x%08x/%08x/%08x)\n",
			 linkup, irq_pulse, irq_level, irq_spec);
		return 0;

	case 6:
		ret = dw_pcie_host_finish_probe(&pci->pp);
		if (ret)
			return ret;
		ep->stage = 6;
		linkup = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);
		irq_pulse = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_PULSE);
		irq_level = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_LEVEL);
		irq_spec = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_SPECIAL);
		dev_info(dev,
			 "Exynos2100 PCIe0 stage 6: resources assigned and devices added (endpoint probe gated; linkup=0x%08x irq=0x%08x/%08x/%08x)\n",
			 linkup, irq_pulse, irq_level, irq_spec);
		return 0;

	case 7:
		ret = dw_pcie_host_bind_endpoints(&pci->pp);
		if (ret < 0)
			return ret;
		ep->stage = 7;
		linkup = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);
		irq_pulse = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_PULSE);
		irq_level = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_LEVEL);
		irq_spec = exynos_pcie_readl(pci->elbi_base, PCIE_IRQ_SPECIAL);
		dev_info(dev,
			 "Exynos2100 PCIe0 stage 7: endpoint driver bind triggered (matched=%d linkup=0x%08x irq=0x%08x/%08x/%08x)\n",
			 ret, linkup, irq_pulse, irq_level, irq_spec);
		return 0;

	default:
		return -EINVAL;
	}
}

static ssize_t stage_show(struct device *dev, struct device_attribute *attr,
			  char *buf)
{
	struct exynos_pcie *ep = dev_get_drvdata(dev);
	unsigned int val;

	mutex_lock(&ep->stage_lock);
	val = ep->stage;
	mutex_unlock(&ep->stage_lock);

	return sysfs_emit(buf, "%u\n", val);
}

static ssize_t stage_store(struct device *dev, struct device_attribute *attr,
			   const char *buf, size_t count)
{
	struct exynos_pcie *ep = dev_get_drvdata(dev);
	unsigned int target;
	int ret;

	if (!capable(CAP_SYS_ADMIN))
		return -EPERM;

	ret = kstrtouint(buf, 10, &target);
	if (ret)
		return ret;
	if (target > 7)
		return -EINVAL;

	mutex_lock(&ep->stage_lock);
	ret = exynos2100_pcie_set_stage(ep, target);
	mutex_unlock(&ep->stage_lock);

	return ret ? ret : count;
}

static ssize_t status_show(struct device *dev, struct device_attribute *attr,
			   char *buf)
{
	struct exynos_pcie *ep = dev_get_drvdata(dev);
	struct dw_pcie *pci = &ep->pci;
	u32 linkup = 0;
	bool has_linkup = false;
	bool link_up = false;
	bool bus_scanned = false;
	ssize_t n;

	mutex_lock(&ep->stage_lock);
	if (ep->stage >= 2) {
		linkup = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);
		has_linkup = true;
		link_up = exynos_pcie_link_up(pci);
	}
	bus_scanned = pci->pp.bridge && pci->pp.bridge->bus;
	if (has_linkup)
		n = sysfs_emit(buf,
			       "stage=%u vpcie=%d clks=%d irq=%d host_attempted=%d host_init=%d bus_scanned=%d link_up=%d elbi_linkup=0x%08x\n",
			       ep->stage, ep->vpcie_enabled, ep->clks_enabled,
			       ep->irq_requested, ep->host_attempted,
			       ep->host_initialized, bus_scanned, link_up, linkup);
	else
		n = sysfs_emit(buf,
			       "stage=%u vpcie=%d clks=%d irq=%d host_attempted=%d host_init=%d bus_scanned=%d link_up=%d elbi_linkup=n/a\n",
			       ep->stage, ep->vpcie_enabled, ep->clks_enabled,
			       ep->irq_requested, ep->host_attempted,
			       ep->host_initialized, bus_scanned, link_up);
	mutex_unlock(&ep->stage_lock);

	return n;
}

static int exynos2100_pcie_reset_ep(struct exynos_pcie *ep)
{
	struct dw_pcie *pci = &ep->pci;
	struct dw_pcie_rp *pp = &pci->pp;
	struct pci_bus *bus;
	struct pci_bus *child, *ctmp;
	struct pci_dev *pdev, *ptmp;
	u32 linkup;
	int ret;

	if (!ep->is_exynos2100 || !ep->host_initialized || ep->stage < 5 ||
	    !pp->bridge || !pp->bridge->bus)
		return -ENODEV;

	bus = pp->bridge->bus;

	pci_lock_rescan_remove();
	list_for_each_entry(child, &bus->children, node) {
		list_for_each_entry(pdev, &child->devices, bus_list) {
			if (!pci_is_bridge(pdev) && pdev->dev.driver) {
				pci_unlock_rescan_remove();
				return -EBUSY;
			}
		}
	}
	list_for_each_entry_safe(child, ctmp, &bus->children, node) {
		list_for_each_entry_safe(pdev, ptmp, &child->devices,
					 bus_list) {
			if (!pci_is_bridge(pdev))
				pci_stop_and_remove_bus_device(pdev);
		}
	}
	pci_unlock_rescan_remove();

	/* Quiesce LTSSM, assert PERST#, and power-cycle WL_REG_ON (vpcie). */
	exynos_pcie_writel(pci->elbi_base, 0, PCIE_APP_LTSSM_ENABLE);
	msleep(5);

	if (ep->perst) {
		gpiod_set_value_cansleep(ep->perst, 1);
		msleep(20);
	}

	if (ep->vpcie && ep->vpcie_enabled) {
		ret = regulator_disable(ep->vpcie);
		if (ret) {
			dev_err(pci->dev,
				"Exynos2100 PCIe0 reset_ep failed to disable vpcie: %d\n",
				ret);
			return ret;
		}
		ep->vpcie_enabled = false;
	}
	msleep(120);

	if (ep->vpcie) {
		ret = regulator_enable(ep->vpcie);
		if (ret) {
			dev_err(pci->dev,
				"Exynos2100 PCIe0 reset_ep failed to re-enable vpcie: %d\n",
				ret);
			return ret;
		}
		ep->vpcie_enabled = true;
		msleep(50);
	}

	exynos_pcie_clear_irq_pulse(ep);
	ret = exynos_pcie_start_link(pci);
	if (ret)
		return ret;

	ret = dw_pcie_wait_for_link(pci);
	if (ret) {
		linkup = exynos_pcie_readl(pci->elbi_base,
					   PCIE_ELBI_RDLH_LINKUP);
		dev_err(pci->dev,
			"Exynos2100 PCIe0 reset_ep link retrain failed: %d (elbi_linkup=0x%08x)\n",
			ret, linkup);
		return ret;
	}

	pci_lock_rescan_remove();
	pci_rescan_bus(bus);
	pci_unlock_rescan_remove();

	linkup = exynos_pcie_readl(pci->elbi_base, PCIE_ELBI_RDLH_LINKUP);
	dev_info(pci->dev,
		 "Exynos2100 PCIe0 reset_ep complete: PERST#/vpcie cycled, elbi_linkup=0x%08x\n",
		 linkup);
	return 0;
}

static ssize_t reset_ep_store(struct device *dev, struct device_attribute *attr,
			      const char *buf, size_t count)
{
	struct exynos_pcie *ep = dev_get_drvdata(dev);
	unsigned int val;
	int ret;

	if (!capable(CAP_SYS_ADMIN))
		return -EPERM;

	ret = kstrtouint(buf, 10, &val);
	if (ret || val != 1)
		return ret ? ret : -EINVAL;

	mutex_lock(&ep->stage_lock);
	ret = exynos2100_pcie_reset_ep(ep);
	mutex_unlock(&ep->stage_lock);

	return ret ? ret : count;
}

static DEVICE_ATTR(stage, 0600, stage_show, stage_store);
static DEVICE_ATTR(status, 0400, status_show, NULL);
static DEVICE_ATTR(reset_ep, 0200, NULL, reset_ep_store);

static struct attribute *exynos2100_pcie_attrs[] = {
	&dev_attr_stage.attr,
	&dev_attr_status.attr,
	&dev_attr_reset_ep.attr,
	NULL,
};

static const struct attribute_group exynos2100_pcie_attr_group = {
	.attrs = exynos2100_pcie_attrs,
};

static const struct dw_pcie_ops dw_pcie_ops = {
	.read_dbi = exynos_pcie_read_dbi,
	.write_dbi = exynos_pcie_write_dbi,
	.link_up = exynos_pcie_link_up,
	.start_link = exynos_pcie_start_link,
};

static int exynos_pcie_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct exynos_pcie *ep;
	struct device_node *np = dev->of_node;
	struct resource *res;
	int ret;

	ep = devm_kzalloc(dev, sizeof(*ep), GFP_KERNEL);
	if (!ep)
		return -ENOMEM;

	ep->pci.dev = dev;
	ep->pci.ops = &dw_pcie_ops;
	ep->is_exynos2100 = of_device_is_compatible(np,
						    "samsung,exynos2100-pcie");

	if (ep->is_exynos2100) {
		mutex_init(&ep->stage_lock);

		ep->pci.elbi_base =
			devm_platform_ioremap_resource_byname(pdev, "elbi");
		if (IS_ERR(ep->pci.elbi_base))
			return PTR_ERR(ep->pci.elbi_base);
		ep->phy_base =
			devm_platform_ioremap_resource_byname(pdev, "phy");
		if (IS_ERR(ep->phy_base))
			return PTR_ERR(ep->phy_base);
		ep->pcs_base =
			devm_platform_ioremap_resource_byname(pdev, "pcs");
		if (IS_ERR(ep->pcs_base))
			return PTR_ERR(ep->pcs_base);
		ep->cmu_base =
			devm_platform_ioremap_resource_byname(pdev, "cmu");
		if (IS_ERR(ep->cmu_base))
			return PTR_ERR(ep->cmu_base);

		res = platform_get_resource_byname(pdev, IORESOURCE_MEM, "dbi");
		if (!res)
			return -ENODEV;
		ep->pci.dbi_base = devm_pci_remap_cfg_resource(dev, res);
		if (IS_ERR(ep->pci.dbi_base))
			return PTR_ERR(ep->pci.dbi_base);
		ep->pci.dbi_phys_addr = res->start;

		ep->sysreg = syscon_regmap_lookup_by_phandle(np,
							     "samsung,sysreg");
		if (IS_ERR(ep->sysreg))
			return PTR_ERR(ep->sysreg);
		ep->pmu = syscon_regmap_lookup_by_phandle(np, "samsung,pmu");
		if (IS_ERR(ep->pmu))
			return PTR_ERR(ep->pmu);

		ep->num_clks = devm_clk_bulk_get_all(dev, &ep->clks);
		if (ep->num_clks < 0)
			return ep->num_clks;

		ep->vpcie = devm_regulator_get_optional(dev, "vpcie");
		if (IS_ERR(ep->vpcie))
			return dev_err_probe(dev, PTR_ERR(ep->vpcie),
					     "failed to get vpcie supply\n");

		ep->pinctrl = devm_pinctrl_get(dev);
		if (IS_ERR(ep->pinctrl))
			return dev_err_probe(dev, PTR_ERR(ep->pinctrl),
					     "failed to get pinctrl\n");
		ep->pinctrl_active = pinctrl_lookup_state(ep->pinctrl, "active");
		if (IS_ERR(ep->pinctrl_active))
			return dev_err_probe(dev, PTR_ERR(ep->pinctrl_active),
					     "failed to lookup active pinctrl state\n");

		ep->perst = devm_gpiod_get_optional(dev, "reset", GPIOD_ASIS);
		if (IS_ERR(ep->perst))
			return dev_err_probe(dev, PTR_ERR(ep->perst),
					     "failed to get PERST GPIO\n");

		platform_set_drvdata(pdev, ep);
		ret = devm_device_add_group(dev, &exynos2100_pcie_attr_group);
		if (ret)
			return ret;

		dev_info(dev, "Exynos2100 PCIe0 controller bound (stage 0: inert, post-SSH opt-in)\n");
		return 0;
	}

	ep->phy = devm_of_phy_get(dev, np, NULL);
	if (IS_ERR(ep->phy))
		return PTR_ERR(ep->phy);

	ret = devm_clk_bulk_get_all_enabled(dev, &ep->clks);
	if (ret < 0)
		return ret;

	ep->supplies[0].supply = "vdd18";
	ep->supplies[1].supply = "vdd10";
	ret = devm_regulator_bulk_get(dev, ARRAY_SIZE(ep->supplies),
				      ep->supplies);
	if (ret)
		return ret;

	ret = regulator_bulk_enable(ARRAY_SIZE(ep->supplies), ep->supplies);
	if (ret)
		return ret;

	platform_set_drvdata(pdev, ep);

	ret = exynos_add_pcie_port(ep, pdev);
	if (ret < 0)
		goto fail_probe;

	return 0;

fail_probe:
	phy_exit(ep->phy);
	regulator_bulk_disable(ARRAY_SIZE(ep->supplies), ep->supplies);

	return ret;
}

static void exynos_pcie_remove(struct platform_device *pdev)
{
	struct exynos_pcie *ep = platform_get_drvdata(pdev);

	if (ep->is_exynos2100) {
		mutex_lock(&ep->stage_lock);
		if (ep->host_initialized) {
			dw_pcie_host_deinit(&ep->pci.pp);
			ep->host_initialized = false;
		}
		if (ep->irq_requested) {
			free_irq(ep->pci.pp.irq, ep);
			ep->irq_requested = false;
		}
		if (ep->stage >= 2 && ep->perst)
			gpiod_set_value_cansleep(ep->perst, 1);
		if (ep->clks_enabled) {
			clk_bulk_disable_unprepare(ep->num_clks, ep->clks);
			ep->clks_enabled = false;
		}
		if (ep->vpcie_enabled && ep->vpcie) {
			regulator_disable(ep->vpcie);
			ep->vpcie_enabled = false;
		}
		ep->stage = 0;
		mutex_unlock(&ep->stage_lock);
		return;
	}

	dw_pcie_host_deinit(&ep->pci.pp);
	exynos_pcie_assert_core_reset(ep);
	phy_power_off(ep->phy);
	phy_exit(ep->phy);
	regulator_bulk_disable(ARRAY_SIZE(ep->supplies), ep->supplies);
}

static int exynos_pcie_suspend_noirq(struct device *dev)
{
	struct exynos_pcie *ep = dev_get_drvdata(dev);

	if (ep->is_exynos2100)
		return 0;

	exynos_pcie_assert_core_reset(ep);
	phy_power_off(ep->phy);
	phy_exit(ep->phy);
	regulator_bulk_disable(ARRAY_SIZE(ep->supplies), ep->supplies);

	return 0;
}

static int exynos_pcie_resume_noirq(struct device *dev)
{
	struct exynos_pcie *ep = dev_get_drvdata(dev);
	struct dw_pcie *pci = &ep->pci;
	struct dw_pcie_rp *pp = &pci->pp;
	int ret;

	if (ep->is_exynos2100)
		return 0;

	ret = regulator_bulk_enable(ARRAY_SIZE(ep->supplies), ep->supplies);
	if (ret)
		return ret;

	/* exynos_pcie_host_init controls ep->phy */
	exynos_pcie_host_init(pp);
	dw_pcie_setup_rc(pp);
	exynos_pcie_start_link(pci);
	return dw_pcie_wait_for_link(pci);
}

static const struct dev_pm_ops exynos_pcie_pm_ops = {
	NOIRQ_SYSTEM_SLEEP_PM_OPS(exynos_pcie_suspend_noirq,
				  exynos_pcie_resume_noirq)
};

static const struct of_device_id exynos_pcie_of_match[] = {
	{ .compatible = "samsung,exynos5433-pcie", },
	{ .compatible = "samsung,exynos2100-pcie", },
	{ },
};

static struct platform_driver exynos_pcie_driver = {
	.probe		= exynos_pcie_probe,
	.remove		= exynos_pcie_remove,
	.driver = {
		.name	= "exynos-pcie",
		.of_match_table = exynos_pcie_of_match,
		.pm		= &exynos_pcie_pm_ops,
	},
};
module_platform_driver(exynos_pcie_driver);
MODULE_DESCRIPTION("Samsung Exynos PCIe host controller driver");
MODULE_LICENSE("GPL v2");
MODULE_DEVICE_TABLE(of, exynos_pcie_of_match);
