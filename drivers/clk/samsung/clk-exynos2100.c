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
	     "mout_peric0_bus_user", CLK_CON_GAT_PERIC0_TOP0_PCLK_7, 21, 0, 0),
	GATE(CLK_GOUT_PERIC0_USI01_IPCLK, "gout_peric0_usi01_ipclk",
	     "gout_peric0_rstnsync_usi01", CLK_CON_GAT_PERIC0_TOP0_IPCLK_7, 21,
	     CLK_SET_RATE_PARENT, 0),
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

	return 0;
}

static const struct of_device_id exynos2100_cmu_of_match[] = {
	{
		.compatible = "samsung,exynos2100-cmu-peric0",
		.data = &peric0_cmu_info,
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
