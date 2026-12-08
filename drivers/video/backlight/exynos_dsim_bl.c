// SPDX-License-Identifier: GPL-2.0-only
/*
 * Minimal MIPI-DSI DCS 0x51 (WRDISBV) brightness driver for Exynos 2100 DSIM0.
 *
 * Assumes boot firmware and simpledrm have already initialized DSIM0, DECON0,
 * and the panel (Samsung s6e3had on p3s) in Command Mode. Only writes 11-bit
 * DBV via DCS Long Write (0x39: [0x51, MSB, LSB]) inside the inter-frame
 * blanking/StopState window with bounded waits and never modifies clocks,
 * PLL, DPHY, power domains, or panel regulators.
 */

#include <linux/backlight.h>
#include <linux/clk.h>
#include <linux/delay.h>
#include <linux/err.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/ktime.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/pm_runtime.h>
#include <video/mipi_display.h>

#define EXYNOS_DSIM_VERSION			0x0000
#define EXYNOS_DSIM_VERSION_2100		0x02060000

#define EXYNOS_DSIM_MIPI_STATUS			0x0018
#define EXYNOS_DSIM_MIPI_FRM_PROCESSING		BIT(29)

#define EXYNOS_DSIM_DPHY_STATUS			0x001c
#define EXYNOS_DSIM_DPHY_STOPSTATE_ALL		(BIT(8) | GENMASK(3, 0))

#define EXYNOS_DSIM_CLK_CTRL			0x0020
#define EXYNOS_DSIM_CLK_WORDCLK_EN		BIT(17)
#define EXYNOS_DSIM_CLK_ESCCLK_EN		BIT(16)

#define EXYNOS_DSIM_ESCMODE			0x002c
#define EXYNOS_DSIM_ESCMODE_CMD_LPDT		BIT(7)

#define EXYNOS_DSIM_CONFIG			0x004c
#define EXYNOS_DSIM_CONFIG_VIDEO_MODE		BIT(18)
#define EXYNOS_DSIM_CONFIG_LANES_MASK		GENMASK(4, 0)

#define EXYNOS_DSIM_INTSRC			0x0050
#define EXYNOS_DSIM_INTSRC_PL_EMPTY		BIT(29)
#define EXYNOS_DSIM_INTSRC_PH_EMPTY		BIT(28)
#define EXYNOS_DSIM_INTSRC_INVALID_SFR		BIT(23)
#define EXYNOS_DSIM_INTSRC_ABNORMAL_CMD		BIT(22)
#define EXYNOS_DSIM_INTSRC_CMD_MASK		(EXYNOS_DSIM_INTSRC_PL_EMPTY | \
						 EXYNOS_DSIM_INTSRC_PH_EMPTY | \
						 EXYNOS_DSIM_INTSRC_INVALID_SFR | \
						 EXYNOS_DSIM_INTSRC_ABNORMAL_CMD)

#define EXYNOS_DSIM_PKTHDR			0x0058
#define EXYNOS_DSIM_PAYLOAD			0x005c

#define EXYNOS_DSIM_FIFOCTRL			0x0068
#define EXYNOS_DSIM_FIFO_EMPTY_PH_SFR		BIT(10)
#define EXYNOS_DSIM_FIFO_EMPTY_PL_SFR		BIT(8)
#define EXYNOS_DSIM_FIFO_TX_EMPTY		(EXYNOS_DSIM_FIFO_EMPTY_PH_SFR | \
						 EXYNOS_DSIM_FIFO_EMPTY_PL_SFR)

#define EXYNOS_DSIM_CMD_CONFIG			0x0080
#define EXYNOS_DSIM_CMD_PKT_GO_EN		BIT(16)

#define EXYNOS_DSIM_BL_BLANK_TIMEOUT_MS		50
#define EXYNOS_DSIM_BL_FIFO_TIMEOUT_US		10000
#define EXYNOS_DSIM_BL_DEFAULT_MIN		8
#define EXYNOS_DSIM_BL_DEFAULT_MAX		2047
#define EXYNOS_DSIM_BL_DEFAULT_LEVEL		1023

static bool enable = true;
module_param(enable, bool, 0644);
MODULE_PARM_DESC(enable, "Enable DSIM0 DCS 0x51 brightness writes (default true)");

struct exynos_dsim_bl {
	struct device *dev;
	void __iomem *regs;
	struct clk_bulk_data *clks;
	int num_clks;
	struct backlight_device *bd;
	struct mutex lock;
	u32 min_dbv;
	u32 max_dbv;
	u32 current_dbv;
};

static bool exynos_dsim_bl_hw_ready(struct exynos_dsim_bl *dsim_bl)
{
	u32 ver, cfg, clk;

	ver = readl(dsim_bl->regs + EXYNOS_DSIM_VERSION);
	if (ver != EXYNOS_DSIM_VERSION_2100) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "unexpected DSIM version 0x%08x\n", ver);
		return false;
	}

	cfg = readl(dsim_bl->regs + EXYNOS_DSIM_CONFIG);
	if ((cfg & EXYNOS_DSIM_CONFIG_VIDEO_MODE) ||
	    !(cfg & EXYNOS_DSIM_CONFIG_LANES_MASK)) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "DSIM0 not active in command mode (CONFIG=0x%08x)\n",
				     cfg);
		return false;
	}

	clk = readl(dsim_bl->regs + EXYNOS_DSIM_CLK_CTRL);
	if ((clk & (EXYNOS_DSIM_CLK_WORDCLK_EN | EXYNOS_DSIM_CLK_ESCCLK_EN)) !=
	    (EXYNOS_DSIM_CLK_WORDCLK_EN | EXYNOS_DSIM_CLK_ESCCLK_EN)) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "DSIM0 clocks not enabled (CLK_CTRL=0x%08x)\n",
				     clk);
		return false;
	}

	return true;
}

static bool exynos_dsim_bl_is_idle(struct exynos_dsim_bl *dsim_bl)
{
	u32 mipi_st = readl(dsim_bl->regs + EXYNOS_DSIM_MIPI_STATUS);
	u32 dphy_st = readl(dsim_bl->regs + EXYNOS_DSIM_DPHY_STATUS);
	u32 fifo_st = readl(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL);

	return !(mipi_st & EXYNOS_DSIM_MIPI_FRM_PROCESSING) &&
	       (dphy_st & EXYNOS_DSIM_DPHY_STOPSTATE_ALL) == EXYNOS_DSIM_DPHY_STOPSTATE_ALL &&
	       (fifo_st & EXYNOS_DSIM_FIFO_TX_EMPTY) == EXYNOS_DSIM_FIFO_TX_EMPTY;
}

static int exynos_dsim_bl_wait_blanking(struct exynos_dsim_bl *dsim_bl)
{
	ktime_t deadline = ktime_add_ms(ktime_get(), EXYNOS_DSIM_BL_BLANK_TIMEOUT_MS);

	while (ktime_before(ktime_get(), deadline)) {
		if (exynos_dsim_bl_is_idle(dsim_bl))
			return 0;
		usleep_range(50, 150);
	}

	return -ETIMEDOUT;
}

static int exynos_dsim_bl_send_dbv(struct exynos_dsim_bl *dsim_bl, u32 dbv)
{
	u32 esc, orig_esc, fifo, isrc, payload, hdr;
	u8 msb = (dbv >> 8) & 0x07;
	u8 lsb = dbv & 0xff;
	int ret;

	if (!exynos_dsim_bl_hw_ready(dsim_bl))
		return -ENODEV;

	ret = exynos_dsim_bl_wait_blanking(dsim_bl);
	if (ret) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "timed out waiting for DSIM0 blanking window\n");
		return ret;
	}

	orig_esc = readl(dsim_bl->regs + EXYNOS_DSIM_ESCMODE);
	esc = orig_esc & ~EXYNOS_DSIM_ESCMODE_CMD_LPDT;
	if (esc != orig_esc)
		writel(esc, dsim_bl->regs + EXYNOS_DSIM_ESCMODE);

	writel(EXYNOS_DSIM_INTSRC_CMD_MASK, dsim_bl->regs + EXYNOS_DSIM_INTSRC);

	payload = MIPI_DCS_SET_DISPLAY_BRIGHTNESS | ((u32)msb << 8) | ((u32)lsb << 16);
	hdr = (3U << 8) | MIPI_DSI_DCS_LONG_WRITE;

	writel(EXYNOS_DSIM_CMD_PKT_GO_EN, dsim_bl->regs + EXYNOS_DSIM_CMD_CONFIG);
	writel(payload, dsim_bl->regs + EXYNOS_DSIM_PAYLOAD);
	writel(hdr, dsim_bl->regs + EXYNOS_DSIM_PKTHDR);
	writel(0, dsim_bl->regs + EXYNOS_DSIM_CMD_CONFIG);

	ret = readl_poll_timeout(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL, fifo,
				 (fifo & EXYNOS_DSIM_FIFO_TX_EMPTY) == EXYNOS_DSIM_FIFO_TX_EMPTY,
				 10, EXYNOS_DSIM_BL_FIFO_TIMEOUT_US);
	isrc = readl(dsim_bl->regs + EXYNOS_DSIM_INTSRC);

	if (esc != orig_esc)
		writel(orig_esc, dsim_bl->regs + EXYNOS_DSIM_ESCMODE);

	if (ret) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "DSIM0 FIFO drain timeout (FIFOCTRL=0x%08x INTSRC=0x%08x)\n",
				     fifo, isrc);
		return ret;
	}

	if (isrc & (EXYNOS_DSIM_INTSRC_ABNORMAL_CMD | EXYNOS_DSIM_INTSRC_INVALID_SFR)) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "DSIM0 DCS 0x51 error (INTSRC=0x%08x)\n", isrc);
		return -EIO;
	}

	return 0;
}

static int exynos_dsim_bl_update_status(struct backlight_device *bd)
{
	struct exynos_dsim_bl *dsim_bl = bl_get_data(bd);
	int brightness = backlight_get_brightness(bd);
	u32 dbv;
	int ret = 0;

	mutex_lock(&dsim_bl->lock);

	if (!READ_ONCE(enable))
		goto out_unlock;

	/*
	 * Never power off the DDIC (sleep-in / display-off cannot be recovered
	 * while simpledrm owns scanout); send DBV 0 (DCS 0x51 0x0000) on
	 * blank/zero requests while keeping positive brightness floored at min_dbv.
	 */
	if (backlight_is_blank(bd) || brightness <= 0)
		dbv = 0;
	else
		dbv = clamp_t(u32, brightness, dsim_bl->min_dbv, dsim_bl->max_dbv);

	ret = exynos_dsim_bl_send_dbv(dsim_bl, dbv);
	if (!ret)
		dsim_bl->current_dbv = dbv;

out_unlock:
	mutex_unlock(&dsim_bl->lock);
	return ret;
}

static int exynos_dsim_bl_get_brightness(struct backlight_device *bd)
{
	struct exynos_dsim_bl *dsim_bl = bl_get_data(bd);
	u32 dbv;

	mutex_lock(&dsim_bl->lock);
	dbv = dsim_bl->current_dbv;
	mutex_unlock(&dsim_bl->lock);

	return dbv;
}

static const struct backlight_ops exynos_dsim_bl_ops = {
	.update_status = exynos_dsim_bl_update_status,
	.get_brightness = exynos_dsim_bl_get_brightness,
};

static int exynos_dsim_bl_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct backlight_properties props = {};
	struct exynos_dsim_bl *dsim_bl;
	u32 def_level = EXYNOS_DSIM_BL_DEFAULT_LEVEL;
	int ret;

	dsim_bl = devm_kzalloc(dev, sizeof(*dsim_bl), GFP_KERNEL);
	if (!dsim_bl)
		return -ENOMEM;

	dsim_bl->dev = dev;
	mutex_init(&dsim_bl->lock);
	platform_set_drvdata(pdev, dsim_bl);

	dsim_bl->regs = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(dsim_bl->regs))
		return PTR_ERR(dsim_bl->regs);

	dsim_bl->num_clks = devm_clk_bulk_get_all_enabled(dev, &dsim_bl->clks);
	if (dsim_bl->num_clks < 0)
		return dev_err_probe(dev, dsim_bl->num_clks,
				     "failed to enable DSIM0 clocks\n");

	ret = devm_pm_runtime_enable(dev);
	if (ret)
		return ret;

	ret = pm_runtime_resume_and_get(dev);
	if (ret < 0)
		return dev_err_probe(dev, ret, "failed to get DSIM0 runtime PM\n");

	if (!exynos_dsim_bl_hw_ready(dsim_bl)) {
		ret = -ENODEV;
		goto err_pm;
	}

	dsim_bl->min_dbv = EXYNOS_DSIM_BL_DEFAULT_MIN;
	dsim_bl->max_dbv = EXYNOS_DSIM_BL_DEFAULT_MAX;
	of_property_read_u32(dev->of_node, "min-brightness", &dsim_bl->min_dbv);
	of_property_read_u32(dev->of_node, "max-brightness", &dsim_bl->max_dbv);
	of_property_read_u32(dev->of_node, "default-brightness-level", &def_level);

	if (dsim_bl->min_dbv > dsim_bl->max_dbv || dsim_bl->max_dbv > 0x07ff) {
		ret = -EINVAL;
		goto err_pm;
	}

	def_level = clamp_t(u32, def_level, dsim_bl->min_dbv, dsim_bl->max_dbv);
	dsim_bl->current_dbv = def_level;

	props.type = BACKLIGHT_RAW;
	props.max_brightness = dsim_bl->max_dbv;
	props.brightness = def_level;
	props.scale = BACKLIGHT_SCALE_LINEAR;

	dsim_bl->bd = devm_backlight_device_register(dev, "s6e3had-backlight",
						     dev, dsim_bl,
						     &exynos_dsim_bl_ops, &props);
	if (IS_ERR(dsim_bl->bd)) {
		ret = PTR_ERR(dsim_bl->bd);
		goto err_pm;
	}

	dev_info(dev, "Exynos DSIM0 DCS 0x51 backlight ready (dbv %u..%u, default %u, enable=%u)\n",
		 dsim_bl->min_dbv, dsim_bl->max_dbv, def_level, enable);
	return 0;

err_pm:
	pm_runtime_put_sync(dev);
	return ret;
}

static void exynos_dsim_bl_remove(struct platform_device *pdev)
{
	pm_runtime_put_sync(&pdev->dev);
}

static const struct of_device_id exynos_dsim_bl_of_match[] = {
	{ .compatible = "samsung,exynos2100-dsim-backlight" },
	{ }
};
MODULE_DEVICE_TABLE(of, exynos_dsim_bl_of_match);

static struct platform_driver exynos_dsim_bl_driver = {
	.driver = {
		.name = "exynos-dsim-backlight",
		.of_match_table = exynos_dsim_bl_of_match,
	},
	.probe = exynos_dsim_bl_probe,
	.remove = exynos_dsim_bl_remove,
};
module_platform_driver(exynos_dsim_bl_driver);

MODULE_DESCRIPTION("Minimal Exynos 2100 DSIM0 DCS 0x51 backlight driver");
MODULE_LICENSE("GPL");
