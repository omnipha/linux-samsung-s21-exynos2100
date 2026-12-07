// SPDX-License-Identifier: GPL-2.0-only
/*
 * Common Clock Framework support for Samsung Exynos 2100 SoC.
 *
 * Register offsets and Q-channel controls from Samsung cal-if/exynos2100.
 */

#include <linux/clk-provider.h>
#include <linux/io.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/platform_device.h>

#include <dt-bindings/clock/samsung,exynos2100-cmu.h>

#include "clk.h"
#include "clk-exynos-arm64.h"

/* ---- CMU_TOP (0x1a330000) ----------------------------------------------- */

#define PLL_LOCKTIME_PLL_SHARED0				0x0008
#define PLL_LOCKTIME_PLL_SHARED1				0x000c
#define PLL_LOCKTIME_PLL_SHARED2				0x0010
#define PLL_LOCKTIME_PLL_SHARED3				0x0014
#define PLL_LOCKTIME_PLL_SHARED4				0x0018
#define PLL_LOCKTIME_PLL_SHARED_MIF				0x001c
#define PLL_CON3_PLL_SHARED0					0x018c
#define PLL_CON3_PLL_SHARED1					0x01cc
#define PLL_CON3_PLL_SHARED2					0x020c
#define PLL_CON3_PLL_SHARED3					0x024c
#define PLL_CON3_PLL_SHARED4					0x028c
#define PLL_CON3_PLL_SHARED_MIF					0x02cc

#define CLK_CON_MUX_CLKCMU_DPUF0_BUS				0x1000
#define CLK_CON_MUX_CLKCMU_DPUB_BUS				0x100c
#define CLK_CON_MUX_MUX_CLKCMU_DPUF0				0x1060
#define CLK_CON_MUX_MUX_CLKCMU_DPUF0_ALT			0x1064
#define CLK_CON_MUX_MUX_CLKCMU_HSI0_BUS				0x1078
#define CLK_CON_MUX_MUX_CLKCMU_HSI1_BUS				0x1088
#define CLK_CON_MUX_MUX_CLKCMU_HSI1_PCIE			0x1090
#define CLK_CON_MUX_MUX_CLKCMU_DPUB				0x10b4
#define CLK_CON_MUX_MUX_CLKCMU_PERIC0_BUS			0x10cc
#define CLK_CON_MUX_MUX_CLKCMU_PERIC0_IP0			0x10d0
#define CLK_CON_MUX_MUX_CLKCMU_PERIC1_BUS			0x10d4
#define CLK_CON_MUX_MUX_CLKCMU_DPUB_ALT				0x10ec
#define CLK_CON_MUX_MUX_CLKCMU_HSI0_DPGTC			0x110c
#define CLK_CON_MUX_MUX_CLKCMU_HSI0_USB31DRD			0x1110
#define CLK_CON_MUX_MUX_CLKCMU_PERIC0_IP1			0x1134
#define CLK_CON_MUX_MUX_CLKCMU_HSI1_UFS_EMBD			0x1160

#define CLK_CON_DIV_CLKCMU_HSI0_BUS				0x1870
#define CLK_CON_DIV_CLKCMU_HSI1_BUS				0x1880
#define CLK_CON_DIV_CLKCMU_HSI1_PCIE				0x1888
#define CLK_CON_DIV_CLKCMU_HSI0_DPGTC				0x188c
#define CLK_CON_DIV_CLKCMU_HSI0_USB31DRD			0x1898
#define CLK_CON_DIV_CLKCMU_PERIC0_BUS				0x18c4
#define CLK_CON_DIV_CLKCMU_PERIC0_IP0				0x18c8
#define CLK_CON_DIV_CLKCMU_PERIC1_BUS				0x18cc
#define CLK_CON_DIV_DIV_CLKCMU_DPUF0				0x18e8
#define CLK_CON_DIV_DIV_CLKCMU_DPUF0_ALT			0x18ec
#define CLK_CON_DIV_CLKCMU_PERIC0_IP1				0x1908
#define CLK_CON_DIV_DIV_CLKCMU_DPUB				0x1938
#define CLK_CON_DIV_DIV_CLKCMU_DPUB_ALT				0x193c
#define CLK_CON_DIV_CLKCMU_HSI1_UFS_EMBD			0x194c

#define CLK_CON_GAT_GATE_CLKCMU_DPUF0				0x2060
#define CLK_CON_GAT_GATE_CLKCMU_DPUF0_BUS			0x2064
#define CLK_CON_GAT_GATE_CLKCMU_HSI0_BUS			0x207c
#define CLK_CON_GAT_GATE_CLKCMU_HSI1_BUS			0x208c
#define CLK_CON_GAT_GATE_CLKCMU_DPUB				0x2090
#define CLK_CON_GAT_GATE_CLKCMU_HSI1_PCIE			0x2094
#define CLK_CON_GAT_GATE_CLKCMU_DPUB_BUS			0x2098
#define CLK_CON_GAT_GATE_CLKCMU_PERIC0_BUS			0x20cc
#define CLK_CON_GAT_GATE_CLKCMU_PERIC0_IP0			0x20d0
#define CLK_CON_GAT_GATE_CLKCMU_PERIC1_BUS			0x20d4
#define CLK_CON_GAT_GATE_CLKCMU_HSI0_DPGTC_CPY			0x20f4
#define CLK_CON_GAT_GATE_CLKCMU_HSI0_USB31DRD_CPY		0x20f8
#define CLK_CON_GAT_GATE_CLKCMU_HSI1_UFS_EMBD			0x2110
#define CLK_CON_GAT_GATE_CLKCMU_PERIC0_IP1			0x211c

static const unsigned long top_clk_regs[] __initconst = {
	PLL_LOCKTIME_PLL_SHARED0,
	PLL_LOCKTIME_PLL_SHARED1,
	PLL_LOCKTIME_PLL_SHARED2,
	PLL_LOCKTIME_PLL_SHARED3,
	PLL_LOCKTIME_PLL_SHARED4,
	PLL_LOCKTIME_PLL_SHARED_MIF,
	PLL_CON3_PLL_SHARED0,
	PLL_CON3_PLL_SHARED1,
	PLL_CON3_PLL_SHARED2,
	PLL_CON3_PLL_SHARED3,
	PLL_CON3_PLL_SHARED4,
	PLL_CON3_PLL_SHARED_MIF,
	CLK_CON_MUX_CLKCMU_DPUF0_BUS,
	CLK_CON_MUX_CLKCMU_DPUB_BUS,
	CLK_CON_MUX_MUX_CLKCMU_DPUF0,
	CLK_CON_MUX_MUX_CLKCMU_DPUF0_ALT,
	CLK_CON_MUX_MUX_CLKCMU_HSI0_BUS,
	CLK_CON_MUX_MUX_CLKCMU_HSI1_BUS,
	CLK_CON_MUX_MUX_CLKCMU_HSI1_PCIE,
	CLK_CON_MUX_MUX_CLKCMU_DPUB,
	CLK_CON_MUX_MUX_CLKCMU_PERIC0_BUS,
	CLK_CON_MUX_MUX_CLKCMU_PERIC0_IP0,
	CLK_CON_MUX_MUX_CLKCMU_PERIC1_BUS,
	CLK_CON_MUX_MUX_CLKCMU_DPUB_ALT,
	CLK_CON_MUX_MUX_CLKCMU_HSI0_DPGTC,
	CLK_CON_MUX_MUX_CLKCMU_HSI0_USB31DRD,
	CLK_CON_MUX_MUX_CLKCMU_PERIC0_IP1,
	CLK_CON_MUX_MUX_CLKCMU_HSI1_UFS_EMBD,
	CLK_CON_DIV_CLKCMU_HSI0_BUS,
	CLK_CON_DIV_CLKCMU_HSI1_BUS,
	CLK_CON_DIV_CLKCMU_HSI1_PCIE,
	CLK_CON_DIV_CLKCMU_HSI0_DPGTC,
	CLK_CON_DIV_CLKCMU_HSI0_USB31DRD,
	CLK_CON_DIV_CLKCMU_PERIC0_BUS,
	CLK_CON_DIV_CLKCMU_PERIC0_IP0,
	CLK_CON_DIV_CLKCMU_PERIC1_BUS,
	CLK_CON_DIV_DIV_CLKCMU_DPUF0,
	CLK_CON_DIV_DIV_CLKCMU_DPUF0_ALT,
	CLK_CON_DIV_CLKCMU_PERIC0_IP1,
	CLK_CON_DIV_DIV_CLKCMU_DPUB,
	CLK_CON_DIV_DIV_CLKCMU_DPUB_ALT,
	CLK_CON_DIV_CLKCMU_HSI1_UFS_EMBD,
	CLK_CON_GAT_GATE_CLKCMU_DPUF0,
	CLK_CON_GAT_GATE_CLKCMU_DPUF0_BUS,
	CLK_CON_GAT_GATE_CLKCMU_HSI0_BUS,
	CLK_CON_GAT_GATE_CLKCMU_HSI1_BUS,
	CLK_CON_GAT_GATE_CLKCMU_DPUB,
	CLK_CON_GAT_GATE_CLKCMU_HSI1_PCIE,
	CLK_CON_GAT_GATE_CLKCMU_DPUB_BUS,
	CLK_CON_GAT_GATE_CLKCMU_PERIC0_BUS,
	CLK_CON_GAT_GATE_CLKCMU_PERIC0_IP0,
	CLK_CON_GAT_GATE_CLKCMU_PERIC1_BUS,
	CLK_CON_GAT_GATE_CLKCMU_HSI0_DPGTC_CPY,
	CLK_CON_GAT_GATE_CLKCMU_HSI0_USB31DRD_CPY,
	CLK_CON_GAT_GATE_CLKCMU_HSI1_UFS_EMBD,
	CLK_CON_GAT_GATE_CLKCMU_PERIC0_IP1,
};

static const struct samsung_pll_clock top_pll_clks[] __initconst = {
	PLL(pll_0822x, CLK_FOUT_SHARED0_PLL, "fout_shared0_pll", "oscclk",
	    PLL_LOCKTIME_PLL_SHARED0, PLL_CON3_PLL_SHARED0, NULL),
	PLL(pll_0822x, CLK_FOUT_SHARED1_PLL, "fout_shared1_pll", "oscclk",
	    PLL_LOCKTIME_PLL_SHARED1, PLL_CON3_PLL_SHARED1, NULL),
	PLL(pll_0822x, CLK_FOUT_SHARED2_PLL, "fout_shared2_pll", "oscclk",
	    PLL_LOCKTIME_PLL_SHARED2, PLL_CON3_PLL_SHARED2, NULL),
	PLL(pll_0822x, CLK_FOUT_SHARED3_PLL, "fout_shared3_pll", "oscclk",
	    PLL_LOCKTIME_PLL_SHARED3, PLL_CON3_PLL_SHARED3, NULL),
	PLL(pll_0822x, CLK_FOUT_SHARED4_PLL, "fout_shared4_pll", "oscclk",
	    PLL_LOCKTIME_PLL_SHARED4, PLL_CON3_PLL_SHARED4, NULL),
	PLL(pll_0822x, CLK_FOUT_SHARED_MIF_PLL, "fout_shared_mif_pll", "oscclk",
	    PLL_LOCKTIME_PLL_SHARED_MIF, PLL_CON3_PLL_SHARED_MIF, NULL),
};

static const struct samsung_fixed_factor_clock top_fixed_factor_clks[] __initconst = {
	FFACTOR(CLK_FOUT_SHARED0_DIV2, "fout_shared0_div2",
		"fout_shared0_pll", 1, 2, 0),
	FFACTOR(CLK_FOUT_SHARED1_DIV2, "fout_shared1_div2",
		"fout_shared1_pll", 1, 2, 0),
	FFACTOR(CLK_FOUT_SHARED2_DIV2, "fout_shared2_div2",
		"fout_shared2_pll", 1, 2, 0),
	FFACTOR(CLK_FOUT_SHARED4_DIV2, "fout_shared4_div2",
		"fout_shared4_pll", 1, 2, 0),
	FFACTOR(CLK_DOUT_CMU_HSI1_PCIE, "dout_cmu_hsi1_pcie",
		"gout_cmu_hsi1_pcie", 1, 8, 0),
};

PNAME(mout_cmu_peric0_bus_p) = { "fout_shared0_div2", "fout_shared2_div2" };
PNAME(mout_cmu_peric_ip_p) = {
	"fout_shared0_div2", "fout_shared1_div2",
	"fout_shared2_div2", "fout_shared4_div2",
};
PNAME(mout_cmu_hsi0_bus_p) = { "fout_shared0_div2", "fout_shared2_div2" };
PNAME(mout_cmu_hsi_ip_p) = {
	"oscclk", "fout_shared0_div2",
	"fout_shared2_div2", "fout_shared4_div2",
};
PNAME(mout_cmu_hsi1_pcie_p) = { "oscclk", "fout_shared2_pll" };
PNAME(mout_cmu_dpu_p) = {
	"fout_shared3_pll", "fout_shared4_pll",
	"fout_shared0_div2", "fout_shared1_div2",
};
PNAME(mout_cmu_dpu_alt_p) = {
	"fout_shared4_pll", "fout_shared0_div2",
	"fout_shared1_div2", "fout_shared2_div2",
};
PNAME(mout_cmu_dpub_bus_p) = { "dout_cmu_dpub", "dout_cmu_dpub_alt" };
PNAME(mout_cmu_dpuf0_bus_p) = { "dout_cmu_dpuf0", "dout_cmu_dpuf0_alt" };

static const struct samsung_mux_clock top_mux_clks[] __initconst = {
	MUX(CLK_MOUT_CMU_PERIC0_BUS, "mout_cmu_peric0_bus",
	    mout_cmu_peric0_bus_p, CLK_CON_MUX_MUX_CLKCMU_PERIC0_BUS, 0, 1),
	MUX(CLK_MOUT_CMU_PERIC0_IP0, "mout_cmu_peric0_ip0",
	    mout_cmu_peric_ip_p, CLK_CON_MUX_MUX_CLKCMU_PERIC0_IP0, 0, 2),
	MUX(CLK_MOUT_CMU_PERIC0_IP1, "mout_cmu_peric0_ip1",
	    mout_cmu_peric_ip_p, CLK_CON_MUX_MUX_CLKCMU_PERIC0_IP1, 0, 2),
	MUX(CLK_MOUT_CMU_PERIC1_BUS, "mout_cmu_peric1_bus",
	    mout_cmu_peric0_bus_p, CLK_CON_MUX_MUX_CLKCMU_PERIC1_BUS, 0, 1),
	MUX(CLK_MOUT_CMU_HSI0_BUS, "mout_cmu_hsi0_bus",
	    mout_cmu_hsi0_bus_p, CLK_CON_MUX_MUX_CLKCMU_HSI0_BUS, 0, 1),
	MUX(CLK_MOUT_CMU_HSI0_USB31DRD, "mout_cmu_hsi0_usb31drd",
	    mout_cmu_hsi_ip_p, CLK_CON_MUX_MUX_CLKCMU_HSI0_USB31DRD, 0, 2),
	MUX(CLK_MOUT_CMU_HSI0_DPGTC, "mout_cmu_hsi0_dpgtc",
	    mout_cmu_hsi_ip_p, CLK_CON_MUX_MUX_CLKCMU_HSI0_DPGTC, 0, 2),
	MUX(CLK_MOUT_CMU_HSI1_BUS, "mout_cmu_hsi1_bus",
	    mout_cmu_peric_ip_p, CLK_CON_MUX_MUX_CLKCMU_HSI1_BUS, 0, 2),
	MUX(CLK_MOUT_CMU_HSI1_UFS_EMBD, "mout_cmu_hsi1_ufs_embd",
	    mout_cmu_hsi_ip_p, CLK_CON_MUX_MUX_CLKCMU_HSI1_UFS_EMBD, 0, 2),
	MUX(CLK_MOUT_CMU_HSI1_PCIE, "mout_cmu_hsi1_pcie",
	    mout_cmu_hsi1_pcie_p, CLK_CON_MUX_MUX_CLKCMU_HSI1_PCIE, 0, 1),
	MUX(CLK_MOUT_CMU_DPUB, "mout_cmu_dpub",
	    mout_cmu_dpu_p, CLK_CON_MUX_MUX_CLKCMU_DPUB, 0, 2),
	MUX(CLK_MOUT_CMU_DPUB_ALT, "mout_cmu_dpub_alt",
	    mout_cmu_dpu_alt_p, CLK_CON_MUX_MUX_CLKCMU_DPUB_ALT, 0, 2),
	MUX(CLK_MOUT_CMU_DPUF0, "mout_cmu_dpuf0",
	    mout_cmu_dpu_p, CLK_CON_MUX_MUX_CLKCMU_DPUF0, 0, 2),
	MUX(CLK_MOUT_CMU_DPUF0_ALT, "mout_cmu_dpuf0_alt",
	    mout_cmu_dpu_alt_p, CLK_CON_MUX_MUX_CLKCMU_DPUF0_ALT, 0, 2),
	MUX(CLK_MOUT_CMU_DPUB_BUS, "mout_cmu_dpub_bus",
	    mout_cmu_dpub_bus_p, CLK_CON_MUX_CLKCMU_DPUB_BUS, 0, 1),
	MUX(CLK_MOUT_CMU_DPUF0_BUS, "mout_cmu_dpuf0_bus",
	    mout_cmu_dpuf0_bus_p, CLK_CON_MUX_CLKCMU_DPUF0_BUS, 0, 1),
};

static const struct samsung_gate_clock top_gate_clks[] __initconst = {
	GATE(CLK_GOUT_CMU_PERIC0_BUS, "gout_cmu_peric0_bus",
	     "mout_cmu_peric0_bus", CLK_CON_GAT_GATE_CLKCMU_PERIC0_BUS, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	/* Keep PERIC0 IP gates and unconsumed HSI0 DPGTC on; HSI0 BUS/USB31DRD are held by consumers. */
	GATE(CLK_GOUT_CMU_PERIC0_IP0, "gout_cmu_peric0_ip0",
	     "mout_cmu_peric0_ip0", CLK_CON_GAT_GATE_CLKCMU_PERIC0_IP0, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_PERIC0_IP1, "gout_cmu_peric0_ip1",
	     "mout_cmu_peric0_ip1", CLK_CON_GAT_GATE_CLKCMU_PERIC0_IP1, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_PERIC1_BUS, "gout_cmu_peric1_bus",
	     "mout_cmu_peric1_bus", CLK_CON_GAT_GATE_CLKCMU_PERIC1_BUS, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_HSI0_BUS, "gout_cmu_hsi0_bus",
	     "mout_cmu_hsi0_bus", CLK_CON_GAT_GATE_CLKCMU_HSI0_BUS, 21,
	     CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_HSI0_USB31DRD, "gout_cmu_hsi0_usb31drd",
	     "mout_cmu_hsi0_usb31drd", CLK_CON_GAT_GATE_CLKCMU_HSI0_USB31DRD_CPY,
	     21, CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_HSI0_DPGTC, "gout_cmu_hsi0_dpgtc",
	     "mout_cmu_hsi0_dpgtc", CLK_CON_GAT_GATE_CLKCMU_HSI0_DPGTC_CPY,
	     21, CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_HSI1_BUS, "gout_cmu_hsi1_bus",
	     "mout_cmu_hsi1_bus", CLK_CON_GAT_GATE_CLKCMU_HSI1_BUS, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_HSI1_UFS_EMBD, "gout_cmu_hsi1_ufs_embd",
	     "mout_cmu_hsi1_ufs_embd", CLK_CON_GAT_GATE_CLKCMU_HSI1_UFS_EMBD,
	     21, CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_HSI1_PCIE, "gout_cmu_hsi1_pcie",
	     "mout_cmu_hsi1_pcie", CLK_CON_GAT_GATE_CLKCMU_HSI1_PCIE,
	     21, CLK_SET_RATE_PARENT, 0),
	/* Keep DECON/DPUF0 scanout feeds on when clk_ignore_unused is retired. */
	GATE(CLK_GOUT_CMU_DPUB, "gout_cmu_dpub",
	     "mout_cmu_dpub", CLK_CON_GAT_GATE_CLKCMU_DPUB, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_DPUB_BUS, "gout_cmu_dpub_bus",
	     "mout_cmu_dpub_alt", CLK_CON_GAT_GATE_CLKCMU_DPUB_BUS, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_DPUF0, "gout_cmu_dpuf0",
	     "mout_cmu_dpuf0", CLK_CON_GAT_GATE_CLKCMU_DPUF0, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_CMU_DPUF0_BUS, "gout_cmu_dpuf0_bus",
	     "mout_cmu_dpuf0_alt", CLK_CON_GAT_GATE_CLKCMU_DPUF0_BUS, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
};

static const struct samsung_div_clock top_div_clks[] __initconst = {
	DIV(CLK_DOUT_CMU_PERIC0_BUS, "dout_cmu_peric0_bus",
	    "gout_cmu_peric0_bus", CLK_CON_DIV_CLKCMU_PERIC0_BUS, 0, 4),
	DIV(CLK_DOUT_CMU_PERIC0_IP0, "dout_cmu_peric0_ip0",
	    "gout_cmu_peric0_ip0", CLK_CON_DIV_CLKCMU_PERIC0_IP0, 0, 4),
	DIV(CLK_DOUT_CMU_PERIC0_IP1, "dout_cmu_peric0_ip1",
	    "gout_cmu_peric0_ip1", CLK_CON_DIV_CLKCMU_PERIC0_IP1, 0, 4),
	DIV(CLK_DOUT_CMU_PERIC1_BUS, "dout_cmu_peric1_bus",
	    "gout_cmu_peric1_bus", CLK_CON_DIV_CLKCMU_PERIC1_BUS, 0, 4),
	DIV(CLK_DOUT_CMU_HSI0_BUS, "dout_cmu_hsi0_bus",
	    "gout_cmu_hsi0_bus", CLK_CON_DIV_CLKCMU_HSI0_BUS, 0, 4),
	DIV(CLK_DOUT_CMU_HSI0_USB31DRD, "dout_cmu_hsi0_usb31drd",
	    "gout_cmu_hsi0_usb31drd", CLK_CON_DIV_CLKCMU_HSI0_USB31DRD, 0, 5),
	DIV(CLK_DOUT_CMU_HSI0_DPGTC, "dout_cmu_hsi0_dpgtc",
	    "gout_cmu_hsi0_dpgtc", CLK_CON_DIV_CLKCMU_HSI0_DPGTC, 0, 3),
	DIV(CLK_DOUT_CMU_HSI1_BUS, "dout_cmu_hsi1_bus",
	    "gout_cmu_hsi1_bus", CLK_CON_DIV_CLKCMU_HSI1_BUS, 0, 4),
	DIV(CLK_DOUT_CMU_HSI1_UFS_EMBD, "dout_cmu_hsi1_ufs_embd",
	    "gout_cmu_hsi1_ufs_embd", CLK_CON_DIV_CLKCMU_HSI1_UFS_EMBD, 0, 4),
	DIV(CLK_DOUT_CMU_DPUB, "dout_cmu_dpub",
	    "gout_cmu_dpub", CLK_CON_DIV_DIV_CLKCMU_DPUB, 0, 4),
	DIV(CLK_DOUT_CMU_DPUB_ALT, "dout_cmu_dpub_alt",
	    "gout_cmu_dpub_bus", CLK_CON_DIV_DIV_CLKCMU_DPUB_ALT, 0, 4),
	DIV(CLK_DOUT_CMU_DPUF0, "dout_cmu_dpuf0",
	    "gout_cmu_dpuf0", CLK_CON_DIV_DIV_CLKCMU_DPUF0, 0, 4),
	DIV(CLK_DOUT_CMU_DPUF0_ALT, "dout_cmu_dpuf0_alt",
	    "gout_cmu_dpuf0_bus", CLK_CON_DIV_DIV_CLKCMU_DPUF0_ALT, 0, 4),
};

#define TOP_NR_CLKS			(CLK_DOUT_CMU_HSI1_PCIE + 1)

static const struct samsung_cmu_info top_cmu_info __initconst = {
	.pll_clks		= top_pll_clks,
	.nr_pll_clks		= ARRAY_SIZE(top_pll_clks),
	.fixed_factor_clks	= top_fixed_factor_clks,
	.nr_fixed_factor_clks	= ARRAY_SIZE(top_fixed_factor_clks),
	.mux_clks		= top_mux_clks,
	.nr_mux_clks		= ARRAY_SIZE(top_mux_clks),
	.div_clks		= top_div_clks,
	.nr_div_clks		= ARRAY_SIZE(top_div_clks),
	.gate_clks		= top_gate_clks,
	.nr_gate_clks		= ARRAY_SIZE(top_gate_clks),
	.nr_clk_ids		= TOP_NR_CLKS,
	.clk_regs		= top_clk_regs,
	.nr_clk_regs		= ARRAY_SIZE(top_clk_regs),
};

static void __init exynos2100_cmu_top_init(struct device_node *np)
{
	exynos_arm64_register_cmu(NULL, np, &top_cmu_info);
}

CLK_OF_DECLARE(exynos2100_cmu_top, "samsung,exynos2100-cmu-top",
	       exynos2100_cmu_top_init);

/* ---- CMU_HSI0 (0x10a00000) ---------------------------------------------- */

#define PLL_CON0_MUX_CLKCMU_HSI0_BUS_USER			0x0600
#define PLL_CON0_MUX_CLKCMU_HSI0_DPGTC_USER			0x0610
#define PLL_CON0_MUX_CLKCMU_HSI0_USB31DRD_USER			0x0620
#define PLL_CON0_MUX_CLK_USB20PHY_USER				0x0660

#define CLK_CON_MUX_MUX_CLK_HSI0_BUS				0x1000
#define CLK_CON_MUX_MUX_CLK_HSI0_USB31DRD			0x1004

#define CLK_CON_DIV_DIV_CLK_HSI0_USB31DRD			0x1800

#define CLK_CON_GAT_HSI0_CMU_HSI0_PCLK				0x2000
#define CLK_CON_GAT_D_TZPC_HSI0_PCLK				0x200c
#define CLK_CON_GAT_LHM_AXI_P_HSI0_I_CLK			0x2010
#define CLK_CON_GAT_LHS_ACEL_D_HSI0_I_CLK			0x2014
#define CLK_CON_GAT_PPMU_HSI0_BUS1_ACLK				0x2018
#define CLK_CON_GAT_PPMU_HSI0_BUS1_PCLK				0x201c
#define CLK_CON_GAT_RSTNSYNC_CLK_HSI0_BUS_CLK			0x2020
#define CLK_CON_GAT_SYSMMU_USB_CLK_S2				0x2024
#define CLK_CON_GAT_SYSREG_HSI0_PCLK				0x2028
#define CLK_CON_GAT_USB31DRD_ACLK_PHYCTRL			0x202c
#define CLK_CON_GAT_USB31DRD_BUS_CLK_EARLY			0x2030
#define CLK_CON_GAT_USB31DRD_REF_CLK_40				0x2034
#define CLK_CON_GAT_USB31DRD_USBDPPHY_SCL_APB_PCLK		0x203c
#define CLK_CON_GAT_USB31DRD_USBPCS_APB_CLK			0x2040
#define CLK_CON_GAT_VGEN_LITE_HSI0_CLK				0x2044
#define CLK_CON_GAT_XIU_D1_HSI0_ACLK				0x205c

#define QCH_CON_SYSREG_HSI0_QCH					0x3034
#define QCH_CON_USB31DRD_QCH_APB				0x3038
#define QCH_CON_USB31DRD_QCH_PCS				0x303c
#define QCH_CON_USB31DRD_QCH_SLV_CTRL				0x3040
#define QCH_CON_USB31DRD_QCH_SLV_LINK				0x3044

static const unsigned long hsi0_clk_regs[] __initconst = {
	PLL_CON0_MUX_CLKCMU_HSI0_BUS_USER,
	PLL_CON0_MUX_CLKCMU_HSI0_DPGTC_USER,
	PLL_CON0_MUX_CLKCMU_HSI0_USB31DRD_USER,
	PLL_CON0_MUX_CLK_USB20PHY_USER,
	CLK_CON_MUX_MUX_CLK_HSI0_BUS,
	CLK_CON_MUX_MUX_CLK_HSI0_USB31DRD,
	CLK_CON_DIV_DIV_CLK_HSI0_USB31DRD,
	CLK_CON_GAT_HSI0_CMU_HSI0_PCLK,
	CLK_CON_GAT_D_TZPC_HSI0_PCLK,
	CLK_CON_GAT_LHM_AXI_P_HSI0_I_CLK,
	CLK_CON_GAT_LHS_ACEL_D_HSI0_I_CLK,
	CLK_CON_GAT_PPMU_HSI0_BUS1_ACLK,
	CLK_CON_GAT_PPMU_HSI0_BUS1_PCLK,
	CLK_CON_GAT_RSTNSYNC_CLK_HSI0_BUS_CLK,
	CLK_CON_GAT_SYSMMU_USB_CLK_S2,
	CLK_CON_GAT_SYSREG_HSI0_PCLK,
	CLK_CON_GAT_USB31DRD_ACLK_PHYCTRL,
	CLK_CON_GAT_USB31DRD_BUS_CLK_EARLY,
	CLK_CON_GAT_USB31DRD_REF_CLK_40,
	CLK_CON_GAT_USB31DRD_USBDPPHY_SCL_APB_PCLK,
	CLK_CON_GAT_USB31DRD_USBPCS_APB_CLK,
	CLK_CON_GAT_VGEN_LITE_HSI0_CLK,
	CLK_CON_GAT_XIU_D1_HSI0_ACLK,
};

static const unsigned long hsi0_qch_regs[] __initconst = {
	QCH_CON_SYSREG_HSI0_QCH,
	QCH_CON_USB31DRD_QCH_APB,
	QCH_CON_USB31DRD_QCH_PCS,
	QCH_CON_USB31DRD_QCH_SLV_CTRL,
	QCH_CON_USB31DRD_QCH_SLV_LINK,
};

static const struct samsung_fixed_rate_clock hsi0_fixed_clks[] __initconst = {
	FRATE(0, "usb20phy_clk", NULL, 0, 60000000),
};

PNAME(mout_hsi0_bus_user_p) = { "oscclk", "dout_cmu_hsi0_bus" };
PNAME(mout_hsi0_dpgtc_user_p) = { "oscclk", "dout_cmu_hsi0_dpgtc" };
PNAME(mout_hsi0_usb31drd_user_p) = { "oscclk", "dout_cmu_hsi0_usb31drd" };
PNAME(mout_hsi0_usb20phy_user_p) = { "oscclk", "usb20phy_clk" };
PNAME(mout_hsi0_bus_p) = { "mout_hsi0_bus_user", "oscclk" };
PNAME(mout_hsi0_usb31drd_p) = {
	"mout_hsi0_usb31drd_user", "oscclk", "dout_hsi0_usb31drd", "oscclk",
};

static const struct samsung_mux_clock hsi0_mux_clks[] __initconst = {
	MUX(CLK_MOUT_HSI0_BUS_USER, "mout_hsi0_bus_user", mout_hsi0_bus_user_p,
	    PLL_CON0_MUX_CLKCMU_HSI0_BUS_USER, 4, 1),
	MUX(CLK_MOUT_HSI0_DPGTC_USER, "mout_hsi0_dpgtc_user",
	    mout_hsi0_dpgtc_user_p, PLL_CON0_MUX_CLKCMU_HSI0_DPGTC_USER, 4, 1),
	MUX(CLK_MOUT_HSI0_USB31DRD_USER, "mout_hsi0_usb31drd_user",
	    mout_hsi0_usb31drd_user_p,
	    PLL_CON0_MUX_CLKCMU_HSI0_USB31DRD_USER, 4, 1),
	MUX(CLK_MOUT_HSI0_USB20PHY_USER, "mout_hsi0_usb20phy_user",
	    mout_hsi0_usb20phy_user_p, PLL_CON0_MUX_CLK_USB20PHY_USER, 4, 1),
	MUX(CLK_MOUT_HSI0_BUS, "mout_hsi0_bus", mout_hsi0_bus_p,
	    CLK_CON_MUX_MUX_CLK_HSI0_BUS, 0, 1),
	MUX(CLK_MOUT_HSI0_USB31DRD, "mout_hsi0_usb31drd", mout_hsi0_usb31drd_p,
	    CLK_CON_MUX_MUX_CLK_HSI0_USB31DRD, 0, 2),
};

static const struct samsung_fixed_factor_clock hsi0_fixed_factor_clks[] __initconst = {
	/* Vendor cal-if FIXEDFACTOR(DIV_CLK_HSI0_USB31DRD, MUX_CLK_USB20PHY_USER, 2) -> /3 */
	FFACTOR(CLK_DOUT_HSI0_USB31DRD, "dout_hsi0_usb31drd",
		"mout_hsi0_usb20phy_user", 1, 3, 0),
};

static const struct samsung_gate_clock hsi0_gate_clks[] __initconst = {
	GATE(CLK_GOUT_HSI0_CMU_PCLK, "gout_hsi0_cmu_pclk", "mout_hsi0_bus",
	     CLK_CON_GAT_HSI0_CMU_HSI0_PCLK, 21, CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_D_TZPC_PCLK, "gout_hsi0_d_tzpc_pclk",
	     "mout_hsi0_bus", CLK_CON_GAT_D_TZPC_HSI0_PCLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_LHM_AXI_P, "gout_hsi0_lhm_axi_p", "mout_hsi0_bus",
	     CLK_CON_GAT_LHM_AXI_P_HSI0_I_CLK, 21, CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_LHS_ACEL_D, "gout_hsi0_lhs_acel_d", "mout_hsi0_bus",
	     CLK_CON_GAT_LHS_ACEL_D_HSI0_I_CLK, 21, CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_PPMU_BUS1_ACLK, "gout_hsi0_ppmu_bus1_aclk",
	     "mout_hsi0_bus", CLK_CON_GAT_PPMU_HSI0_BUS1_ACLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_PPMU_BUS1_PCLK, "gout_hsi0_ppmu_bus1_pclk",
	     "mout_hsi0_bus", CLK_CON_GAT_PPMU_HSI0_BUS1_PCLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_RSTNSYNC_BUS, "gout_hsi0_rstnsync_bus",
	     "mout_hsi0_bus", CLK_CON_GAT_RSTNSYNC_CLK_HSI0_BUS_CLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_SYSMMU_USB_CLK_S2, "gout_hsi0_sysmmu_usb_clk_s2",
	     "mout_hsi0_bus", CLK_CON_GAT_SYSMMU_USB_CLK_S2, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_SYSREG_PCLK, "gout_hsi0_sysreg_pclk",
	     "mout_hsi0_bus", CLK_CON_GAT_SYSREG_HSI0_PCLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_VGEN_LITE_CLK, "gout_hsi0_vgen_lite_clk",
	     "mout_hsi0_bus", CLK_CON_GAT_VGEN_LITE_HSI0_CLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_XIU_D1_ACLK, "gout_hsi0_xiu_d1_aclk",
	     "mout_hsi0_bus", CLK_CON_GAT_XIU_D1_HSI0_ACLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI0_USB31DRD_ACLK_PHYCTRL,
	     "gout_hsi0_usb31drd_aclk_phyctrl", "mout_hsi0_bus",
	     CLK_CON_GAT_USB31DRD_ACLK_PHYCTRL, 21, CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI0_USB31DRD_BUS_CLK_EARLY,
	     "gout_hsi0_usb31drd_bus_clk_early", "mout_hsi0_bus",
	     CLK_CON_GAT_USB31DRD_BUS_CLK_EARLY, 21, CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI0_USB31DRD_REF_CLK_40,
	     "gout_hsi0_usb31drd_ref_clk_40", "mout_hsi0_usb31drd",
	     CLK_CON_GAT_USB31DRD_REF_CLK_40, 21, CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI0_USB31DRD_USBDPPHY_SCL_APB,
	     "gout_hsi0_usb31drd_usbdpphy_scl_apb", "mout_hsi0_bus",
	     CLK_CON_GAT_USB31DRD_USBDPPHY_SCL_APB_PCLK, 21,
	     CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI0_USB31DRD_USBPCS_APB_CLK,
	     "gout_hsi0_usb31drd_usbpcs_apb_clk", "mout_hsi0_bus",
	     CLK_CON_GAT_USB31DRD_USBPCS_APB_CLK, 21, CLK_SET_RATE_PARENT, 0),
};

#define HSI0_NR_CLKS		(CLK_DOUT_HSI0_USB31DRD + 1)

static const struct samsung_cmu_info hsi0_cmu_info __initconst = {
	.mux_clks		= hsi0_mux_clks,
	.nr_mux_clks		= ARRAY_SIZE(hsi0_mux_clks),
	.gate_clks		= hsi0_gate_clks,
	.nr_gate_clks		= ARRAY_SIZE(hsi0_gate_clks),
	.fixed_clks		= hsi0_fixed_clks,
	.nr_fixed_clks		= ARRAY_SIZE(hsi0_fixed_clks),
	.fixed_factor_clks	= hsi0_fixed_factor_clks,
	.nr_fixed_factor_clks	= ARRAY_SIZE(hsi0_fixed_factor_clks),
	.nr_clk_ids		= HSI0_NR_CLKS,
	.clk_regs		= hsi0_clk_regs,
	.nr_clk_regs		= ARRAY_SIZE(hsi0_clk_regs),
	.clk_name		= "bus",
};

/* ---- CMU_HSI1 (0x11000000) ---------------------------------------------- */

#define PLL_CON0_MUX_CLKCMU_HSI1_BUS_USER			0x0600
#define PLL_CON0_MUX_CLKCMU_HSI1_UFS_EMBD_USER			0x0640

#define CLK_CON_GAT_D_TZPC_HSI1_PCLK				0x2008
#define CLK_CON_GAT_GPIO_HSI1_PCLK				0x200c
#define CLK_CON_GAT_LHM_AXI_P_HSI1_I_CLK			0x2014
#define CLK_CON_GAT_LHS_ACEL_D_HSI1_I_CLK			0x2018
#define CLK_CON_GAT_PPMU_HSI1_ACLK				0x205c
#define CLK_CON_GAT_PPMU_HSI1_PCLK				0x2060
#define CLK_CON_GAT_RSTNSYNC_CLK_HSI1_BUS_CLK			0x2064
#define CLK_CON_GAT_SYSREG_HSI1_PCLK				0x2070
#define CLK_CON_GAT_RSTNSYNC_CLK_HSI1_OSCCLK_CLK		0x2074
#define CLK_CON_GAT_RSTNSYNC_CLK_HSI1_UFS_EMBD_CLK		0x2080
#define CLK_CON_GAT_UFS_EMBD_I_ACLK				0x2084
#define CLK_CON_GAT_UFS_EMBD_I_CLK_UNIPRO			0x2088
#define CLK_CON_GAT_VGEN_LITE_HSI1_CLK				0x208c
#define CLK_CON_GAT_XIU_D_HSI1_ACLK				0x2090
#define CLK_CON_GAT_XIU_P_HSI1_ACLK				0x2094
#define CLK_CON_GAT_UFS_EMBD_I_FMP_CLK				0x2098

#define QCH_CON_GPIO_HSI1_QCH					0x3028
#define QCH_CON_SYSREG_HSI1_QCH					0x3074
#define QCH_CON_UFS_EMBD_QCH_FMP				0x3098
#define QCH_CON_UFS_EMBD_QCH					0x309c

static const unsigned long hsi1_clk_regs[] __initconst = {
	PLL_CON0_MUX_CLKCMU_HSI1_BUS_USER,
	PLL_CON0_MUX_CLKCMU_HSI1_UFS_EMBD_USER,
	CLK_CON_GAT_D_TZPC_HSI1_PCLK,
	CLK_CON_GAT_GPIO_HSI1_PCLK,
	CLK_CON_GAT_LHM_AXI_P_HSI1_I_CLK,
	CLK_CON_GAT_LHS_ACEL_D_HSI1_I_CLK,
	CLK_CON_GAT_PPMU_HSI1_ACLK,
	CLK_CON_GAT_PPMU_HSI1_PCLK,
	CLK_CON_GAT_RSTNSYNC_CLK_HSI1_BUS_CLK,
	CLK_CON_GAT_SYSREG_HSI1_PCLK,
	CLK_CON_GAT_RSTNSYNC_CLK_HSI1_OSCCLK_CLK,
	CLK_CON_GAT_RSTNSYNC_CLK_HSI1_UFS_EMBD_CLK,
	CLK_CON_GAT_UFS_EMBD_I_ACLK,
	CLK_CON_GAT_UFS_EMBD_I_CLK_UNIPRO,
	CLK_CON_GAT_VGEN_LITE_HSI1_CLK,
	CLK_CON_GAT_XIU_D_HSI1_ACLK,
	CLK_CON_GAT_XIU_P_HSI1_ACLK,
	CLK_CON_GAT_UFS_EMBD_I_FMP_CLK,
};

static const unsigned long hsi1_qch_regs[] __initconst = {
	QCH_CON_GPIO_HSI1_QCH,
	QCH_CON_SYSREG_HSI1_QCH,
	QCH_CON_UFS_EMBD_QCH_FMP,
	QCH_CON_UFS_EMBD_QCH,
};

PNAME(mout_hsi1_bus_user_p) = { "oscclk", "dout_cmu_hsi1_bus" };
PNAME(mout_hsi1_ufs_embd_user_p) = { "oscclk", "dout_cmu_hsi1_ufs_embd" };

static const struct samsung_mux_clock hsi1_mux_clks[] __initconst = {
	MUX(CLK_MOUT_HSI1_BUS_USER, "mout_hsi1_bus_user", mout_hsi1_bus_user_p,
	    PLL_CON0_MUX_CLKCMU_HSI1_BUS_USER, 4, 1),
	MUX(CLK_MOUT_HSI1_UFS_EMBD_USER, "mout_hsi1_ufs_embd_user",
	    mout_hsi1_ufs_embd_user_p, PLL_CON0_MUX_CLKCMU_HSI1_UFS_EMBD_USER,
	    4, 1),
};

static const struct samsung_gate_clock hsi1_gate_clks[] __initconst = {
	GATE(CLK_GOUT_HSI1_D_TZPC_PCLK, "gout_hsi1_d_tzpc_pclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_D_TZPC_HSI1_PCLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_GPIO_PCLK, "gout_hsi1_gpio_pclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_GPIO_HSI1_PCLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_LHM_AXI_P, "gout_hsi1_lhm_axi_p",
	     "mout_hsi1_bus_user", CLK_CON_GAT_LHM_AXI_P_HSI1_I_CLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_LHS_ACEL_D, "gout_hsi1_lhs_acel_d",
	     "mout_hsi1_bus_user", CLK_CON_GAT_LHS_ACEL_D_HSI1_I_CLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_PPMU_ACLK, "gout_hsi1_ppmu_aclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_PPMU_HSI1_ACLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_PPMU_PCLK, "gout_hsi1_ppmu_pclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_PPMU_HSI1_PCLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_RSTNSYNC_BUS, "gout_hsi1_rstnsync_bus",
	     "mout_hsi1_bus_user", CLK_CON_GAT_RSTNSYNC_CLK_HSI1_BUS_CLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_SYSREG_PCLK, "gout_hsi1_sysreg_pclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_SYSREG_HSI1_PCLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_RSTNSYNC_OSCCLK, "gout_hsi1_rstnsync_oscclk",
	     "oscclk", CLK_CON_GAT_RSTNSYNC_CLK_HSI1_OSCCLK_CLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_RSTNSYNC_UFS_EMBD, "gout_hsi1_rstnsync_ufs_embd",
	     "mout_hsi1_ufs_embd_user",
	     CLK_CON_GAT_RSTNSYNC_CLK_HSI1_UFS_EMBD_CLK, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI1_UFS_EMBD_ACLK, "gout_hsi1_ufs_embd_aclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_UFS_EMBD_I_ACLK, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI1_UFS_EMBD_CLK_UNIPRO, "gout_hsi1_ufs_embd_clk_unipro",
	     "mout_hsi1_ufs_embd_user", CLK_CON_GAT_UFS_EMBD_I_CLK_UNIPRO, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI1_UFS_EMBD_FMP_CLK, "gout_hsi1_ufs_embd_fmp_clk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_UFS_EMBD_I_FMP_CLK, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_HSI1_VGEN_LITE_CLK, "gout_hsi1_vgen_lite_clk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_VGEN_LITE_HSI1_CLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_XIU_D_ACLK, "gout_hsi1_xiu_d_aclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_XIU_D_HSI1_ACLK, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_HSI1_XIU_P_ACLK, "gout_hsi1_xiu_p_aclk",
	     "mout_hsi1_bus_user", CLK_CON_GAT_XIU_P_HSI1_ACLK, 21,
	     CLK_IS_CRITICAL, 0),
};

#define HSI1_NR_CLKS		(CLK_GOUT_HSI1_XIU_P_ACLK + 1)

static const struct samsung_cmu_info hsi1_cmu_info __initconst = {
	.mux_clks		= hsi1_mux_clks,
	.nr_mux_clks		= ARRAY_SIZE(hsi1_mux_clks),
	.gate_clks		= hsi1_gate_clks,
	.nr_gate_clks		= ARRAY_SIZE(hsi1_gate_clks),
	.nr_clk_ids		= HSI1_NR_CLKS,
	.clk_regs		= hsi1_clk_regs,
	.nr_clk_regs		= ARRAY_SIZE(hsi1_clk_regs),
	.clk_name		= "bus",
};

/* ---- CMU_PERIC0 (0x10400000) -------------------------------------------- */

#define PLL_CON0_MUX_CLKCMU_PERIC0_BUS_USER			0x0600
#define PLL_CON1_MUX_CLKCMU_PERIC0_BUS_USER			0x0604
#define PLL_CON0_MUX_CLKCMU_PERIC0_IP1_USER			0x0610
#define PLL_CON1_MUX_CLKCMU_PERIC0_IP1_USER			0x0614
#define PLL_CON0_MUX_CLKCMU_PERIC0_IP0_USER			0x0620
#define PLL_CON1_MUX_CLKCMU_PERIC0_IP0_USER			0x0624

#define CLK_CON_MUX_MUX_CLK_PERIC0_USI00_USI			0x1004
#define CLK_CON_MUX_MUX_CLK_PERIC0_USI01_USI			0x1008
#define CLK_CON_MUX_MUX_CLK_PERIC0_USI02_USI			0x100c
#define CLK_CON_MUX_MUX_CLK_PERIC0_USI03_USI			0x1010
#define CLK_CON_MUX_MUX_CLK_PERIC0_USI04_USI			0x1014
#define CLK_CON_MUX_MUX_CLK_PERIC0_USI05_USI			0x1018
#define CLK_CON_MUX_MUX_CLK_PERIC0_USI_I2C			0x1028

#define CLK_CON_DIV_DIV_CLK_PERIC0_USI00_USI			0x1804
#define CLK_CON_DIV_DIV_CLK_PERIC0_USI01_USI			0x1808
#define CLK_CON_DIV_DIV_CLK_PERIC0_USI02_USI			0x180c
#define CLK_CON_DIV_DIV_CLK_PERIC0_USI03_USI			0x1810
#define CLK_CON_DIV_DIV_CLK_PERIC0_USI04_USI			0x1814
#define CLK_CON_DIV_DIV_CLK_PERIC0_USI05_USI			0x1818
#define CLK_CON_DIV_DIV_CLK_PERIC0_USI_I2C			0x1828

#define CLK_CON_GAT_PERIC0_CMU_PERIC0_PCLK			0x2004
#define CLK_CON_GAT_PERIC0_GPIO_PCLK				0x2010
#define CLK_CON_GAT_PERIC0_LHM_AXI_P_I_CLK			0x2014
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_10			0x2018
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_11			0x201c
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_12			0x2020
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_13			0x2024
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_14			0x2028
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_15			0x202c
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_5				0x2034
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_6				0x2038
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_7				0x203c
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_8				0x2040
#define CLK_CON_GAT_PERIC0_TOP0_IPCLK_9				0x2044
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_10				0x2048
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_11				0x204c
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_12				0x2050
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_13				0x2054
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_14				0x2058
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_15				0x205c
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_5				0x2064
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_6				0x2068
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_7				0x206c
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_8				0x2070
#define CLK_CON_GAT_PERIC0_TOP0_PCLK_9				0x2074
#define CLK_CON_GAT_RSTNSYNC_PERIC0_BUSP			0x20b4
#define CLK_CON_GAT_RSTNSYNC_PERIC0_USI00_USI			0x20bc
#define CLK_CON_GAT_RSTNSYNC_PERIC0_USI01_USI			0x20c0
#define CLK_CON_GAT_RSTNSYNC_PERIC0_USI02_USI			0x20c4
#define CLK_CON_GAT_RSTNSYNC_PERIC0_USI03_USI			0x20c8
#define CLK_CON_GAT_RSTNSYNC_PERIC0_USI04_USI			0x20cc
#define CLK_CON_GAT_RSTNSYNC_PERIC0_USI05_USI			0x20d0
#define CLK_CON_GAT_RSTNSYNC_PERIC0_USI_I2C			0x20e0
#define CLK_CON_GAT_SYSREG_PERIC0_PCLK				0x20e4

#define QCH_CON_PERIC0_TOP0_QCH_USI00_I2C			0x3018
#define QCH_CON_PERIC0_TOP0_QCH_USI00_USI			0x301c
#define QCH_CON_PERIC0_TOP0_QCH_USI01_I2C			0x3020
#define QCH_CON_PERIC0_TOP0_QCH_USI01_USI			0x3024
#define QCH_CON_PERIC0_TOP0_QCH_USI02_I2C			0x3028
#define QCH_CON_PERIC0_TOP0_QCH_USI02_USI			0x302c
#define QCH_CON_PERIC0_TOP0_QCH_USI03_I2C			0x3030
#define QCH_CON_PERIC0_TOP0_QCH_USI03_USI			0x3034
#define QCH_CON_PERIC0_TOP0_QCH_USI04_I2C			0x3038
#define QCH_CON_PERIC0_TOP0_QCH_USI04_USI			0x303c
#define QCH_CON_PERIC0_TOP0_QCH_USI05_USI			0x3040

#define QCH_ENABLE						BIT(0)
#define QCH_CLOCK_REQ						BIT(1)

static const unsigned long peric0_clk_regs[] __initconst = {
	PLL_CON0_MUX_CLKCMU_PERIC0_BUS_USER,
	PLL_CON1_MUX_CLKCMU_PERIC0_BUS_USER,
	PLL_CON0_MUX_CLKCMU_PERIC0_IP1_USER,
	PLL_CON1_MUX_CLKCMU_PERIC0_IP1_USER,
	PLL_CON0_MUX_CLKCMU_PERIC0_IP0_USER,
	PLL_CON1_MUX_CLKCMU_PERIC0_IP0_USER,
	CLK_CON_MUX_MUX_CLK_PERIC0_USI00_USI,
	CLK_CON_MUX_MUX_CLK_PERIC0_USI01_USI,
	CLK_CON_MUX_MUX_CLK_PERIC0_USI02_USI,
	CLK_CON_MUX_MUX_CLK_PERIC0_USI03_USI,
	CLK_CON_MUX_MUX_CLK_PERIC0_USI04_USI,
	CLK_CON_MUX_MUX_CLK_PERIC0_USI05_USI,
	CLK_CON_MUX_MUX_CLK_PERIC0_USI_I2C,
	CLK_CON_DIV_DIV_CLK_PERIC0_USI00_USI,
	CLK_CON_DIV_DIV_CLK_PERIC0_USI01_USI,
	CLK_CON_DIV_DIV_CLK_PERIC0_USI02_USI,
	CLK_CON_DIV_DIV_CLK_PERIC0_USI03_USI,
	CLK_CON_DIV_DIV_CLK_PERIC0_USI04_USI,
	CLK_CON_DIV_DIV_CLK_PERIC0_USI05_USI,
	CLK_CON_DIV_DIV_CLK_PERIC0_USI_I2C,
	CLK_CON_GAT_PERIC0_CMU_PERIC0_PCLK,
	CLK_CON_GAT_PERIC0_GPIO_PCLK,
	CLK_CON_GAT_PERIC0_LHM_AXI_P_I_CLK,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_10,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_11,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_12,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_13,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_14,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_15,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_5,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_6,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_7,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_8,
	CLK_CON_GAT_PERIC0_TOP0_IPCLK_9,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_10,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_11,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_12,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_13,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_14,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_15,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_5,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_6,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_7,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_8,
	CLK_CON_GAT_PERIC0_TOP0_PCLK_9,
	CLK_CON_GAT_RSTNSYNC_PERIC0_BUSP,
	CLK_CON_GAT_RSTNSYNC_PERIC0_USI00_USI,
	CLK_CON_GAT_RSTNSYNC_PERIC0_USI01_USI,
	CLK_CON_GAT_RSTNSYNC_PERIC0_USI02_USI,
	CLK_CON_GAT_RSTNSYNC_PERIC0_USI03_USI,
	CLK_CON_GAT_RSTNSYNC_PERIC0_USI04_USI,
	CLK_CON_GAT_RSTNSYNC_PERIC0_USI05_USI,
	CLK_CON_GAT_RSTNSYNC_PERIC0_USI_I2C,
	CLK_CON_GAT_SYSREG_PERIC0_PCLK,
};

static const unsigned long peric0_qch_regs[] __initconst = {
	QCH_CON_PERIC0_TOP0_QCH_USI00_I2C,
	QCH_CON_PERIC0_TOP0_QCH_USI00_USI,
	QCH_CON_PERIC0_TOP0_QCH_USI01_I2C,
	QCH_CON_PERIC0_TOP0_QCH_USI01_USI,
	QCH_CON_PERIC0_TOP0_QCH_USI02_I2C,
	QCH_CON_PERIC0_TOP0_QCH_USI02_USI,
	QCH_CON_PERIC0_TOP0_QCH_USI03_I2C,
	QCH_CON_PERIC0_TOP0_QCH_USI03_USI,
	QCH_CON_PERIC0_TOP0_QCH_USI04_I2C,
	QCH_CON_PERIC0_TOP0_QCH_USI04_USI,
	QCH_CON_PERIC0_TOP0_QCH_USI05_USI,
};

PNAME(mout_peric0_bus_user_p) = { "oscclk", "dout_cmu_peric0_bus" };
PNAME(mout_peric0_ip0_user_p) = { "oscclk", "dout_cmu_peric0_ip0" };
PNAME(mout_peric0_ip1_user_p) = { "oscclk", "dout_cmu_peric0_ip1" };
PNAME(mout_peric0_usi_p) = {
	"oscclk",
	"mout_peric0_ip0_user",
	"mout_peric0_ip1_user",
	"oscclk",
};

static const struct samsung_mux_clock peric0_mux_clks[] __initconst = {
	MUX(CLK_MOUT_PERIC0_BUS_USER, "mout_peric0_bus_user",
	    mout_peric0_bus_user_p, PLL_CON0_MUX_CLKCMU_PERIC0_BUS_USER, 4, 1),
	MUX(CLK_MOUT_PERIC0_IP0_USER, "mout_peric0_ip0_user",
	    mout_peric0_ip0_user_p, PLL_CON0_MUX_CLKCMU_PERIC0_IP0_USER, 4, 1),
	MUX(CLK_MOUT_PERIC0_IP1_USER, "mout_peric0_ip1_user",
	    mout_peric0_ip1_user_p, PLL_CON0_MUX_CLKCMU_PERIC0_IP1_USER, 4, 1),
	MUX(CLK_MOUT_PERIC0_USI_I2C, "mout_peric0_usi_i2c", mout_peric0_usi_p,
	    CLK_CON_MUX_MUX_CLK_PERIC0_USI_I2C, 0, 2),
	MUX(CLK_MOUT_PERIC0_USI00, "mout_peric0_usi00", mout_peric0_usi_p,
	    CLK_CON_MUX_MUX_CLK_PERIC0_USI00_USI, 0, 2),
	MUX(CLK_MOUT_PERIC0_USI01, "mout_peric0_usi01", mout_peric0_usi_p,
	    CLK_CON_MUX_MUX_CLK_PERIC0_USI01_USI, 0, 2),
	MUX(CLK_MOUT_PERIC0_USI02, "mout_peric0_usi02", mout_peric0_usi_p,
	    CLK_CON_MUX_MUX_CLK_PERIC0_USI02_USI, 0, 2),
	MUX(CLK_MOUT_PERIC0_USI03, "mout_peric0_usi03", mout_peric0_usi_p,
	    CLK_CON_MUX_MUX_CLK_PERIC0_USI03_USI, 0, 2),
	MUX(CLK_MOUT_PERIC0_USI04, "mout_peric0_usi04", mout_peric0_usi_p,
	    CLK_CON_MUX_MUX_CLK_PERIC0_USI04_USI, 0, 2),
	MUX(CLK_MOUT_PERIC0_USI05, "mout_peric0_usi05", mout_peric0_usi_p,
	    CLK_CON_MUX_MUX_CLK_PERIC0_USI05_USI, 0, 2),
};

static const struct samsung_div_clock peric0_div_clks[] __initconst = {
	DIV(CLK_DOUT_PERIC0_USI_I2C, "dout_peric0_usi_i2c",
	    "mout_peric0_usi_i2c", CLK_CON_DIV_DIV_CLK_PERIC0_USI_I2C, 0, 4),
	DIV(CLK_DOUT_PERIC0_USI00, "dout_peric0_usi00", "mout_peric0_usi00",
	    CLK_CON_DIV_DIV_CLK_PERIC0_USI00_USI, 0, 7),
	DIV(CLK_DOUT_PERIC0_USI01, "dout_peric0_usi01", "mout_peric0_usi01",
	    CLK_CON_DIV_DIV_CLK_PERIC0_USI01_USI, 0, 7),
	DIV(CLK_DOUT_PERIC0_USI02, "dout_peric0_usi02", "mout_peric0_usi02",
	    CLK_CON_DIV_DIV_CLK_PERIC0_USI02_USI, 0, 7),
	DIV(CLK_DOUT_PERIC0_USI03, "dout_peric0_usi03", "mout_peric0_usi03",
	    CLK_CON_DIV_DIV_CLK_PERIC0_USI03_USI, 0, 7),
	DIV(CLK_DOUT_PERIC0_USI04, "dout_peric0_usi04", "mout_peric0_usi04",
	    CLK_CON_DIV_DIV_CLK_PERIC0_USI04_USI, 0, 7),
	DIV(CLK_DOUT_PERIC0_USI05, "dout_peric0_usi05", "mout_peric0_usi05",
	    CLK_CON_DIV_DIV_CLK_PERIC0_USI05_USI, 0, 7),
};

static const struct samsung_gate_clock peric0_gate_clks[] __initconst = {
	GATE(CLK_GOUT_PERIC0_BUSP, "gout_peric0_busp", "mout_peric0_bus_user",
	     CLK_CON_GAT_RSTNSYNC_PERIC0_BUSP, 21, CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_PERIC0_RSTNSYNC_USI_I2C, "gout_peric0_rstnsync_usi_i2c",
	     "dout_peric0_usi_i2c", CLK_CON_GAT_RSTNSYNC_PERIC0_USI_I2C, 21,
	     CLK_SET_RATE_PARENT | CLK_IGNORE_UNUSED, 0),
	GATE(CLK_GOUT_PERIC0_RSTNSYNC_USI00, "gout_peric0_rstnsync_usi00",
	     "dout_peric0_usi00", CLK_CON_GAT_RSTNSYNC_PERIC0_USI00_USI, 21,
	     CLK_SET_RATE_PARENT | CLK_IGNORE_UNUSED, 0),
	GATE(CLK_GOUT_PERIC0_RSTNSYNC_USI01, "gout_peric0_rstnsync_usi01",
	     "dout_peric0_usi01", CLK_CON_GAT_RSTNSYNC_PERIC0_USI01_USI, 21,
	     CLK_SET_RATE_PARENT | CLK_IGNORE_UNUSED, 0),
	GATE(CLK_GOUT_PERIC0_RSTNSYNC_USI02, "gout_peric0_rstnsync_usi02",
	     "dout_peric0_usi02", CLK_CON_GAT_RSTNSYNC_PERIC0_USI02_USI, 21,
	     CLK_SET_RATE_PARENT | CLK_IGNORE_UNUSED, 0),
	GATE(CLK_GOUT_PERIC0_RSTNSYNC_USI03, "gout_peric0_rstnsync_usi03",
	     "dout_peric0_usi03", CLK_CON_GAT_RSTNSYNC_PERIC0_USI03_USI, 21,
	     CLK_SET_RATE_PARENT | CLK_IGNORE_UNUSED, 0),
	GATE(CLK_GOUT_PERIC0_RSTNSYNC_USI04, "gout_peric0_rstnsync_usi04",
	     "dout_peric0_usi04", CLK_CON_GAT_RSTNSYNC_PERIC0_USI04_USI, 21,
	     CLK_SET_RATE_PARENT | CLK_IGNORE_UNUSED, 0),
	GATE(CLK_GOUT_PERIC0_RSTNSYNC_USI05, "gout_peric0_rstnsync_usi05",
	     "dout_peric0_usi05", CLK_CON_GAT_RSTNSYNC_PERIC0_USI05_USI, 21,
	     CLK_SET_RATE_PARENT | CLK_IGNORE_UNUSED, 0),

	GATE(CLK_GOUT_PERIC0_USI00_PCLK, "gout_peric0_usi00_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_5, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI00_IPCLK, "gout_peric0_usi00_ipclk",
	     "gout_peric0_rstnsync_usi00", CLK_CON_GAT_PERIC0_TOP0_IPCLK_5, 21,
	     CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_PERIC0_USI00_I2C_PCLK, "gout_peric0_usi00_i2c_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_6, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI00_I2C_IPCLK, "gout_peric0_usi00_i2c_ipclk",
	     "gout_peric0_rstnsync_usi_i2c", CLK_CON_GAT_PERIC0_TOP0_IPCLK_6,
	     21, CLK_SET_RATE_PARENT, 0),

	GATE(CLK_GOUT_PERIC0_USI01_PCLK, "gout_peric0_usi01_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_7, 21,
	     CLK_IS_CRITICAL, 0),
	GATE(CLK_GOUT_PERIC0_USI01_IPCLK, "gout_peric0_usi01_ipclk",
	     "gout_peric0_rstnsync_usi01", CLK_CON_GAT_PERIC0_TOP0_IPCLK_7, 21,
	     CLK_IS_CRITICAL | CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_PERIC0_USI01_I2C_PCLK, "gout_peric0_usi01_i2c_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_8, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI01_I2C_IPCLK, "gout_peric0_usi01_i2c_ipclk",
	     "gout_peric0_rstnsync_usi_i2c", CLK_CON_GAT_PERIC0_TOP0_IPCLK_8,
	     21, CLK_SET_RATE_PARENT, 0),

	GATE(CLK_GOUT_PERIC0_USI02_PCLK, "gout_peric0_usi02_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_9, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI02_IPCLK, "gout_peric0_usi02_ipclk",
	     "gout_peric0_rstnsync_usi02", CLK_CON_GAT_PERIC0_TOP0_IPCLK_9, 21,
	     CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_PERIC0_USI02_I2C_PCLK, "gout_peric0_usi02_i2c_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_10, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI02_I2C_IPCLK, "gout_peric0_usi02_i2c_ipclk",
	     "gout_peric0_rstnsync_usi_i2c", CLK_CON_GAT_PERIC0_TOP0_IPCLK_10,
	     21, CLK_SET_RATE_PARENT, 0),

	GATE(CLK_GOUT_PERIC0_USI03_PCLK, "gout_peric0_usi03_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_11, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI03_IPCLK, "gout_peric0_usi03_ipclk",
	     "gout_peric0_rstnsync_usi03", CLK_CON_GAT_PERIC0_TOP0_IPCLK_11,
	     21, CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_PERIC0_USI03_I2C_PCLK, "gout_peric0_usi03_i2c_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_12, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI03_I2C_IPCLK, "gout_peric0_usi03_i2c_ipclk",
	     "gout_peric0_rstnsync_usi_i2c", CLK_CON_GAT_PERIC0_TOP0_IPCLK_12,
	     21, CLK_SET_RATE_PARENT, 0),

	GATE(CLK_GOUT_PERIC0_USI04_PCLK, "gout_peric0_usi04_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_13, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI04_IPCLK, "gout_peric0_usi04_ipclk",
	     "gout_peric0_rstnsync_usi04", CLK_CON_GAT_PERIC0_TOP0_IPCLK_13,
	     21, CLK_SET_RATE_PARENT, 0),
	GATE(CLK_GOUT_PERIC0_USI04_I2C_PCLK, "gout_peric0_usi04_i2c_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_14, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI04_I2C_IPCLK, "gout_peric0_usi04_i2c_ipclk",
	     "gout_peric0_rstnsync_usi_i2c", CLK_CON_GAT_PERIC0_TOP0_IPCLK_14,
	     21, CLK_SET_RATE_PARENT, 0),

	GATE(CLK_GOUT_PERIC0_USI05_PCLK, "gout_peric0_usi05_pclk",
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_15, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI05_IPCLK, "gout_peric0_usi05_ipclk",
	     "gout_peric0_rstnsync_usi05", CLK_CON_GAT_PERIC0_TOP0_IPCLK_15,
	     21, CLK_SET_RATE_PARENT, 0),
};

#define PERIC0_NR_CLKS		(CLK_GOUT_PERIC0_USI05_IPCLK + 1)

static const struct samsung_cmu_info peric0_cmu_info __initconst = {
	.mux_clks		= peric0_mux_clks,
	.nr_mux_clks		= ARRAY_SIZE(peric0_mux_clks),
	.div_clks		= peric0_div_clks,
	.nr_div_clks		= ARRAY_SIZE(peric0_div_clks),
	.gate_clks		= peric0_gate_clks,
	.nr_gate_clks		= ARRAY_SIZE(peric0_gate_clks),
	.nr_clk_ids		= PERIC0_NR_CLKS,
	.clk_regs		= peric0_clk_regs,
	.nr_clk_regs		= ARRAY_SIZE(peric0_clk_regs),
	.clk_name		= "bus",
};

static void __init exynos2100_enable_qch(struct device_node *np,
					 const unsigned long *offs, size_t cnt)
{
	void __iomem *base;
	size_t i;

	base = of_iomap(np, 0);
	if (!base)
		return;

	for (i = 0; i < cnt; i++) {
		u32 val = readl(base + offs[i]);

		val &= ~QCH_ENABLE;
		val |= QCH_CLOCK_REQ;
		writel(val, base + offs[i]);
	}

	iounmap(base);
}

static int __init exynos2100_cmu_probe(struct platform_device *pdev)
{
	const struct samsung_cmu_info *info;
	struct device *dev = &pdev->dev;

	info = of_device_get_match_data(dev);
	exynos_arm64_register_cmu(dev, dev->of_node, info);

	if (info == &peric0_cmu_info)
		exynos2100_enable_qch(dev->of_node, peric0_qch_regs,
				      ARRAY_SIZE(peric0_qch_regs));
	else if (info == &hsi0_cmu_info)
		exynos2100_enable_qch(dev->of_node, hsi0_qch_regs,
				      ARRAY_SIZE(hsi0_qch_regs));
	else if (info == &hsi1_cmu_info)
		exynos2100_enable_qch(dev->of_node, hsi1_qch_regs,
				      ARRAY_SIZE(hsi1_qch_regs));

	return 0;
}

static const struct of_device_id exynos2100_cmu_of_match[] = {
	{
		.compatible = "samsung,exynos2100-cmu-peric0",
		.data = &peric0_cmu_info,
	},
	{
		.compatible = "samsung,exynos2100-cmu-hsi0",
		.data = &hsi0_cmu_info,
	},
	{
		.compatible = "samsung,exynos2100-cmu-hsi1",
		.data = &hsi1_cmu_info,
	},
	{ }
};

static struct platform_driver exynos2100_cmu_driver __refdata = {
	.driver = {
		.name = "exynos2100-cmu",
		.of_match_table = exynos2100_cmu_of_match,
		.suppress_bind_attrs = true,
	},
	.probe = exynos2100_cmu_probe,
};

static int __init exynos2100_cmu_init(void)
{
	return platform_driver_register(&exynos2100_cmu_driver);
}
core_initcall(exynos2100_cmu_init);
