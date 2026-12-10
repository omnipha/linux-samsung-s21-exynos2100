// SPDX-License-Identifier: GPL-2.0-only
/*
 * MIPI-DSI DCS 0x51 (WRDISBV), display-off/on (0x28/0x29), sleep-in/out
 * (0x10/0x11), DCS readback, and TX journal driver for Exynos 2100 DSIM0.
 *
 * Assumes boot firmware and simpledrm have already initialized DSIM0, DECON0,
 * and the panel (Samsung s6e3had on p3s) in Command Mode. Sends DCS packets
 * inside the inter-frame blanking/StopState window with bounded waits and
 * optional DECON0 HW TE trigger masking for safe BTA/readback and sleep-in.
 */

#include <linux/backlight.h>
#include <linux/clk.h>
#include <linux/debugfs.h>
#include <linux/delay.h>
#include <linux/err.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/kstrtox.h>
#include <linux/ktime.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/platform_device.h>
#include <linux/pm_runtime.h>
#include <linux/seq_file.h>
#include <linux/uaccess.h>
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
#define EXYNOS_DSIM_ESC_PRESCALER_MASK		GENMASK(7, 0)

#define EXYNOS_DSIM_ESCMODE			0x002c
#define EXYNOS_DSIM_ESCMODE_CMD_LPDT		BIT(7)
#define EXYNOS_DSIM_ESCMODE_TX_LPDT		BIT(6)

#define EXYNOS_DSIM_CONFIG			0x004c
#define EXYNOS_DSIM_CONFIG_VIDEO_MODE		BIT(18)
#define EXYNOS_DSIM_CONFIG_LANES_MASK		GENMASK(4, 0)

#define EXYNOS_DSIM_INTSRC			0x0050
#define EXYNOS_DSIM_INTSRC_PL_EMPTY		BIT(29)
#define EXYNOS_DSIM_INTSRC_PH_EMPTY		BIT(28)
#define EXYNOS_DSIM_INTSRC_BTA			BIT(25)
#define EXYNOS_DSIM_INTSRC_FRAME_DONE		BIT(24)
#define EXYNOS_DSIM_INTSRC_INVALID_SFR		BIT(23)
#define EXYNOS_DSIM_INTSRC_ABNORMAL_CMD		BIT(22)
#define EXYNOS_DSIM_INTSRC_RX_TIMEOUT		BIT(21)
#define EXYNOS_DSIM_INTSRC_BTA_TIMEOUT		BIT(20)
#define EXYNOS_DSIM_INTSRC_RX_DONE		BIT(18)
#define EXYNOS_DSIM_INTSRC_RX_TE		BIT(17)
#define EXYNOS_DSIM_INTSRC_RX_ACK		BIT(16)
#define EXYNOS_DSIM_INTSRC_RX_ECC_ERR		BIT(15)
#define EXYNOS_DSIM_INTSRC_RX_CRC_ERR		BIT(14)
#define EXYNOS_DSIM_INTSRC_CMD_MASK		(EXYNOS_DSIM_INTSRC_PL_EMPTY | \
						 EXYNOS_DSIM_INTSRC_PH_EMPTY | \
						 EXYNOS_DSIM_INTSRC_INVALID_SFR | \
						 EXYNOS_DSIM_INTSRC_ABNORMAL_CMD)
#define EXYNOS_DSIM_INTSRC_ALL_MASK		0x33ff0000U
#define EXYNOS_DSIM_INTSRC_RX_WAIT_MASK		(EXYNOS_DSIM_INTSRC_RX_DONE | \
						 EXYNOS_DSIM_INTSRC_RX_ACK | \
						 EXYNOS_DSIM_INTSRC_BTA_TIMEOUT | \
						 EXYNOS_DSIM_INTSRC_RX_TIMEOUT | \
						 EXYNOS_DSIM_INTSRC_RX_ECC_ERR | \
						 EXYNOS_DSIM_INTSRC_RX_CRC_ERR)

#define EXYNOS_DSIM_PKTHDR			0x0058
#define EXYNOS_DSIM_PKTHDR_BTA			BIT(24)
#define EXYNOS_DSIM_PAYLOAD			0x005c
#define EXYNOS_DSIM_RXFIFO			0x0060
#define EXYNOS_DSIM_RXFIFO_EMPTY_VAL		0x30800002U

#define EXYNOS_DSIM_FIFOCTRL			0x0068
#define EXYNOS_DSIM_FIFO_EMPTY_RX		BIT(12)
#define EXYNOS_DSIM_FIFO_EMPTY_PH_SFR		BIT(10)
#define EXYNOS_DSIM_FIFO_EMPTY_PL_SFR		BIT(8)
#define EXYNOS_DSIM_FIFO_TX_EMPTY		(EXYNOS_DSIM_FIFO_EMPTY_PH_SFR | \
						 EXYNOS_DSIM_FIFO_EMPTY_PL_SFR)

#define EXYNOS_DSIM_CMD_CONFIG			0x0080
#define EXYNOS_DSIM_CMD_PKT_GO_EN		BIT(16)

#define EXYNOS_DECON_TRIG_MASK			BIT(4)
#define EXYNOS_DECON_TRIG_TE_CNT_OFF		0x0038

#define EXYNOS_DSIM_BL_BLANK_TIMEOUT_MS		50
#define EXYNOS_DSIM_BL_FIFO_TIMEOUT_US		10000
#define EXYNOS_DSIM_BL_RX_TIMEOUT_US		50000
#define EXYNOS_DSIM_BL_DEFAULT_MIN		8
#define EXYNOS_DSIM_BL_DEFAULT_MAX		2047
#define EXYNOS_DSIM_BL_DEFAULT_LEVEL		1023
#define EXYNOS_DSIM_BL_JOURNAL_LEN		64
#define EXYNOS_DSIM_BL_MAX_RX_WORDS		16

enum exynos_dsim_bl_off_mode {
	DSIM_BL_OFF_28_ONLY = 0,
	DSIM_BL_OFF_KEY_28 = 1,
	DSIM_BL_OFF_28_10 = 2,
	DSIM_BL_OFF_KEY_28_10 = 3,
};

static bool enable = true;
module_param(enable, bool, 0644);
MODULE_PARM_DESC(enable, "Enable DSIM0 DCS backlight writes (default true)");

static int off_mode = DSIM_BL_OFF_KEY_28_10;
module_param(off_mode, int, 0644);
MODULE_PARM_DESC(off_mode,
		 "Blank off/on sequence: 0=0x28/0x29, 1=0x9f+0x28/0x29, 2=0x28+0x10/0x11+0x29, 3=0x9f+0x28+0x10/0x11+0x29 (default 3)");

static bool mask_decon = true;
module_param(mask_decon, bool, 0644);
MODULE_PARM_DESC(mask_decon,
		 "Mask DECON0 HW TE trigger while panel is blanked (default true)");

static bool read_lp = true;
module_param(read_lp, bool, 0644);
MODULE_PARM_DESC(read_lp, "Use LP CMD_LPDT mode for DCS readback (default true)");

static bool read_tx_lp;
module_param(read_tx_lp, bool, 0644);
MODULE_PARM_DESC(read_tx_lp, "Also set TX_LPDT during LP DCS readback (default false)");

static bool read_pkt_go = true;
module_param(read_pkt_go, bool, 0644);
MODULE_PARM_DESC(read_pkt_go, "Use CMD_PKT_GO_EN bracket during DCS readback (default true)");

static unsigned int read_prescaler;
module_param(read_prescaler, uint, 0644);
MODULE_PARM_DESC(read_prescaler,
		 "Temporary DSIM CLK_CTRL[7:0] prescaler during LP readback (0=keep bootloader)");

struct exynos_dsim_bl_tx_entry {
	u32 seq;
	u64 ktime_ms;
	s32 bl_power;
	s32 brightness;
	u8 want_blank;
	u8 mode;
	char cmd[12];
	u32 hdr;
	u32 payload;
	u32 fifo_pre;
	u32 fifo_post;
	u32 isrc;
	s32 ret;
};

struct exynos_dsim_bl_read_res {
	u8 reg;
	u8 max_len;
	u32 isrc;
	u32 fifo;
	u32 clk_ctrl;
	u32 words[EXYNOS_DSIM_BL_MAX_RX_WORDS];
	u8 word_cnt;
	u8 di;
	u8 ecc_pkt;
	u8 ecc_calc;
	bool ecc_ok;
	u16 err_report;
	u8 data[16];
	u8 data_len;
	int ret;
};

struct exynos_dsim_bl {
	struct device *dev;
	void __iomem *regs;
	void __iomem *decon_regs;
	u32 decon_trig_off;
	bool decon_held_masked;
	struct clk_bulk_data *clks;
	int num_clks;
	struct backlight_device *bd;
	struct dentry *dbg_dir;
	struct mutex lock; /* serializes DSIM0 TX/RX and blank/DBV state */
	u32 min_dbv;
	u32 max_dbv;
	u32 current_dbv;
	bool blanked;
	u8 blank_mode;
	u8 probe_reg;
	u8 probe_len;
	struct exynos_dsim_bl_tx_entry journal[EXYNOS_DSIM_BL_JOURNAL_LEN];
	u32 journal_seq;
};

static u8 exynos_dsim_bl_calc_ecc(u8 d0, u8 d1, u8 d2)
{
	u32 p = (u32)d0 | ((u32)d1 << 8) | ((u32)d2 << 16);
	static const u32 masks[6] = {
		0x00f12cb7U,
		0x00f2555bU,
		0x00749a6dU,
		0x00b8e38eU,
		0x00df03f0U,
		0x00effc00U,
	};
	u8 ecc = 0;
	int i;

	for (i = 0; i < 6; i++) {
		if (hweight32(p & masks[i]) & 1)
			ecc |= BIT(i);
	}

	return ecc;
}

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

static void exynos_dsim_bl_decon_set_mask(struct exynos_dsim_bl *dsim_bl, bool mask)
{
	u32 trig;

	if (!dsim_bl->decon_regs)
		return;

	trig = readl(dsim_bl->decon_regs + dsim_bl->decon_trig_off);
	if (mask)
		trig |= EXYNOS_DECON_TRIG_MASK;
	else
		trig &= ~EXYNOS_DECON_TRIG_MASK;
	writel(trig, dsim_bl->decon_regs + dsim_bl->decon_trig_off);
}

static void exynos_dsim_bl_record_tx(struct exynos_dsim_bl *dsim_bl,
				     const char *cmd_name, u32 hdr, u32 payload,
				     u32 fifo_pre, u32 fifo_post, u32 isrc, int ret)
{
	struct exynos_dsim_bl_tx_entry *ent;
	u32 idx = dsim_bl->journal_seq % EXYNOS_DSIM_BL_JOURNAL_LEN;

	ent = &dsim_bl->journal[idx];
	ent->seq = dsim_bl->journal_seq++;
	ent->ktime_ms = div_u64(ktime_to_ns(ktime_get()), 1000000ULL);
	if (dsim_bl->bd) {
		ent->bl_power = dsim_bl->bd->props.power;
		ent->brightness = dsim_bl->bd->props.brightness;
		ent->want_blank = backlight_is_blank(dsim_bl->bd) ||
				  dsim_bl->bd->props.brightness <= 0;
	} else {
		ent->bl_power = -1;
		ent->brightness = -1;
		ent->want_blank = 0;
	}
	ent->mode = (u8)clamp_t(int, READ_ONCE(off_mode), 0, 3);
	strscpy(ent->cmd, cmd_name, sizeof(ent->cmd));
	ent->hdr = hdr;
	ent->payload = payload;
	ent->fifo_pre = fifo_pre;
	ent->fifo_post = fifo_post;
	ent->isrc = isrc;
	ent->ret = ret;
}

static int exynos_dsim_bl_send_pkt(struct exynos_dsim_bl *dsim_bl, u32 hdr,
				   bool has_payload, u32 payload,
				   const char *cmd_name)
{
	u32 esc, orig_esc, fifo_pre, fifo, isrc;
	int ret;

	if (!exynos_dsim_bl_hw_ready(dsim_bl)) {
		exynos_dsim_bl_record_tx(dsim_bl, cmd_name, hdr, payload,
					 0, 0, 0, -ENODEV);
		return -ENODEV;
	}

	ret = exynos_dsim_bl_wait_blanking(dsim_bl);
	if (ret) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "timed out waiting for DSIM0 blanking window (%s)\n",
				     cmd_name);
		exynos_dsim_bl_record_tx(dsim_bl, cmd_name, hdr, payload,
					 readl(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL),
					 0, readl(dsim_bl->regs + EXYNOS_DSIM_INTSRC),
					 ret);
		return ret;
	}

	fifo_pre = readl(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL);
	orig_esc = readl(dsim_bl->regs + EXYNOS_DSIM_ESCMODE);
	esc = orig_esc & ~EXYNOS_DSIM_ESCMODE_CMD_LPDT;
	if (esc != orig_esc)
		writel(esc, dsim_bl->regs + EXYNOS_DSIM_ESCMODE);

	writel(EXYNOS_DSIM_INTSRC_CMD_MASK, dsim_bl->regs + EXYNOS_DSIM_INTSRC);

	writel(EXYNOS_DSIM_CMD_PKT_GO_EN, dsim_bl->regs + EXYNOS_DSIM_CMD_CONFIG);
	if (has_payload)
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
				     "DSIM0 FIFO drain timeout (%s, FIFOCTRL=0x%08x INTSRC=0x%08x)\n",
				     cmd_name, fifo, isrc);
		exynos_dsim_bl_record_tx(dsim_bl, cmd_name, hdr, payload,
					 fifo_pre, fifo, isrc, ret);
		return ret;
	}

	if (isrc & (EXYNOS_DSIM_INTSRC_ABNORMAL_CMD | EXYNOS_DSIM_INTSRC_INVALID_SFR)) {
		dev_warn_ratelimited(dsim_bl->dev,
				     "DSIM0 %s error (INTSRC=0x%08x)\n",
				     cmd_name, isrc);
		exynos_dsim_bl_record_tx(dsim_bl, cmd_name, hdr, payload,
					 fifo_pre, fifo, isrc, -EIO);
		return -EIO;
	}

	exynos_dsim_bl_record_tx(dsim_bl, cmd_name, hdr, payload,
				 fifo_pre, fifo, isrc, 0);
	return 0;
}

static int exynos_dsim_bl_send_dbv(struct exynos_dsim_bl *dsim_bl, u32 dbv)
{
	u8 msb = (dbv >> 8) & 0x07;
	u8 lsb = dbv & 0xff;
	u32 payload = MIPI_DCS_SET_DISPLAY_BRIGHTNESS | ((u32)msb << 8) |
		      ((u32)lsb << 16);
	u32 hdr = (3U << 8) | MIPI_DSI_DCS_LONG_WRITE;

	return exynos_dsim_bl_send_pkt(dsim_bl, hdr, true, payload, "DCS 0x51");
}

static int exynos_dsim_bl_send_dcs(struct exynos_dsim_bl *dsim_bl, u8 cmd)
{
	u32 hdr = ((u32)cmd << 8) | MIPI_DSI_DCS_SHORT_WRITE;
	const char *cmd_name;

	switch (cmd) {
	case MIPI_DCS_SET_DISPLAY_OFF:
		cmd_name = "DCS 0x28";
		break;
	case MIPI_DCS_SET_DISPLAY_ON:
		cmd_name = "DCS 0x29";
		break;
	case MIPI_DCS_ENTER_SLEEP_MODE:
		cmd_name = "DCS 0x10";
		break;
	case MIPI_DCS_EXIT_SLEEP_MODE:
		cmd_name = "DCS 0x11";
		break;
	default:
		cmd_name = "DCS short";
		break;
	}

	return exynos_dsim_bl_send_pkt(dsim_bl, hdr, false, 0, cmd_name);
}

static int exynos_dsim_bl_send_test_key_lvl1(struct exynos_dsim_bl *dsim_bl,
					     bool unlock)
{
	u8 val = unlock ? 0xa5 : 0x5a;
	u32 payload = 0x9fU | ((u32)val << 8) | ((u32)val << 16);
	u32 hdr = (3U << 8) | MIPI_DSI_DCS_LONG_WRITE;

	return exynos_dsim_bl_send_pkt(dsim_bl, hdr, true, payload,
				       unlock ? "KEY1 ON" : "KEY1 OFF");
}

static void exynos_dsim_bl_drain_rxfifo(struct exynos_dsim_bl *dsim_bl)
{
	int i;

	for (i = 0; i < 64; i++) {
		if (readl(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL) & EXYNOS_DSIM_FIFO_EMPTY_RX)
			break;
		if (readl(dsim_bl->regs + EXYNOS_DSIM_RXFIFO) == EXYNOS_DSIM_RXFIFO_EMPTY_VAL)
			break;
	}
}

static void exynos_dsim_bl_parse_rx(struct exynos_dsim_bl_read_res *res)
{
	u32 hdr;
	u16 len, idx, pos;

	if (!res->word_cnt)
		return;

	hdr = res->words[0];
	res->di = hdr & 0x3f;
	res->ecc_pkt = (hdr >> 24) & 0x3f;
	res->ecc_calc = exynos_dsim_bl_calc_ecc(hdr & 0xff, (hdr >> 8) & 0xff,
						(hdr >> 16) & 0xff);
	res->ecc_ok = (res->ecc_pkt == res->ecc_calc);

	switch (res->di) {
	case MIPI_DSI_RX_GENERIC_SHORT_READ_RESPONSE_1BYTE:
	case MIPI_DSI_RX_DCS_SHORT_READ_RESPONSE_1BYTE:
		res->data[0] = (hdr >> 8) & 0xff;
		res->data_len = 1;
		break;
	case MIPI_DSI_RX_GENERIC_SHORT_READ_RESPONSE_2BYTE:
	case MIPI_DSI_RX_DCS_SHORT_READ_RESPONSE_2BYTE:
		res->data[0] = (hdr >> 8) & 0xff;
		res->data[1] = (hdr >> 16) & 0xff;
		res->data_len = 2;
		break;
	case MIPI_DSI_RX_GENERIC_LONG_READ_RESPONSE:
	case MIPI_DSI_RX_DCS_LONG_READ_RESPONSE:
		len = (hdr >> 8) & 0xffff;
		if (len > sizeof(res->data))
			len = sizeof(res->data);
		pos = 0;
		for (idx = 1; idx < res->word_cnt && pos < len; idx++) {
			u32 w = res->words[idx];
			int b;

			for (b = 0; b < 4 && pos < len; b++)
				res->data[pos++] = (w >> (b * 8)) & 0xff;
		}
		res->data_len = pos;
		break;
	case MIPI_DSI_RX_ACKNOWLEDGE_AND_ERROR_REPORT:
		res->err_report = (hdr >> 8) & 0xffff;
		break;
	default:
		break;
	}
}

static void exynos_dsim_bl_read_dcs_locked(struct exynos_dsim_bl *dsim_bl,
					   u8 reg, u8 max_len,
					   struct exynos_dsim_bl_read_res *res)
{
	u32 orig_clk, orig_esc, esc, fifo, isrc, hdr;
	bool use_lp = READ_ONCE(read_lp);
	bool use_tx_lp = READ_ONCE(read_tx_lp);
	bool use_pkt_go = READ_ONCE(read_pkt_go);
	unsigned int presc = READ_ONCE(read_prescaler);
	int ret;

	memset(res, 0, sizeof(*res));
	res->reg = reg;
	res->max_len = max_len ? max_len : 1;

	if (!exynos_dsim_bl_hw_ready(dsim_bl)) {
		res->ret = -ENODEV;
		return;
	}

	if (!dsim_bl->decon_held_masked)
		exynos_dsim_bl_decon_set_mask(dsim_bl, true);

	ret = exynos_dsim_bl_wait_blanking(dsim_bl);
	if (ret) {
		res->ret = ret;
		goto out_unmask;
	}

	exynos_dsim_bl_drain_rxfifo(dsim_bl);

	orig_clk = readl(dsim_bl->regs + EXYNOS_DSIM_CLK_CTRL);
	orig_esc = readl(dsim_bl->regs + EXYNOS_DSIM_ESCMODE);

	if (presc > 0 && presc <= 255) {
		writel((orig_clk & ~EXYNOS_DSIM_ESC_PRESCALER_MASK) | presc,
		       dsim_bl->regs + EXYNOS_DSIM_CLK_CTRL);
	}
	res->clk_ctrl = readl(dsim_bl->regs + EXYNOS_DSIM_CLK_CTRL);

	esc = orig_esc & ~(EXYNOS_DSIM_ESCMODE_CMD_LPDT | EXYNOS_DSIM_ESCMODE_TX_LPDT);
	if (use_lp)
		esc |= EXYNOS_DSIM_ESCMODE_CMD_LPDT;
	if (use_lp && use_tx_lp)
		esc |= EXYNOS_DSIM_ESCMODE_TX_LPDT;
	if (esc != orig_esc)
		writel(esc, dsim_bl->regs + EXYNOS_DSIM_ESCMODE);

	/* Set Maximum Return Packet Size (0x37) */
	writel(EXYNOS_DSIM_INTSRC_ALL_MASK, dsim_bl->regs + EXYNOS_DSIM_INTSRC);
	hdr = ((u32)res->max_len << 8) | MIPI_DSI_SET_MAXIMUM_RETURN_PACKET_SIZE;
	if (use_pkt_go)
		writel(EXYNOS_DSIM_CMD_PKT_GO_EN, dsim_bl->regs + EXYNOS_DSIM_CMD_CONFIG);
	writel(hdr, dsim_bl->regs + EXYNOS_DSIM_PKTHDR);
	if (use_pkt_go)
		writel(0, dsim_bl->regs + EXYNOS_DSIM_CMD_CONFIG);

	ret = readl_poll_timeout(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL, fifo,
				 (fifo & EXYNOS_DSIM_FIFO_TX_EMPTY) == EXYNOS_DSIM_FIFO_TX_EMPTY,
				 10, EXYNOS_DSIM_BL_FIFO_TIMEOUT_US);
	if (ret) {
		res->fifo = fifo;
		res->isrc = readl(dsim_bl->regs + EXYNOS_DSIM_INTSRC);
		res->ret = ret;
		goto out_restore;
	}

	usleep_range(50, 100);

	/* Issue DCS Read (0x06) with BTA */
	writel(EXYNOS_DSIM_INTSRC_ALL_MASK, dsim_bl->regs + EXYNOS_DSIM_INTSRC);
	hdr = EXYNOS_DSIM_PKTHDR_BTA | ((u32)reg << 8) | MIPI_DSI_DCS_READ;
	if (use_pkt_go)
		writel(EXYNOS_DSIM_CMD_PKT_GO_EN, dsim_bl->regs + EXYNOS_DSIM_CMD_CONFIG);
	writel(hdr, dsim_bl->regs + EXYNOS_DSIM_PKTHDR);
	if (use_pkt_go)
		writel(0, dsim_bl->regs + EXYNOS_DSIM_CMD_CONFIG);

	ret = readl_poll_timeout(dsim_bl->regs + EXYNOS_DSIM_INTSRC, isrc,
				 (isrc & EXYNOS_DSIM_INTSRC_RX_WAIT_MASK) != 0,
				 50, EXYNOS_DSIM_BL_RX_TIMEOUT_US);
	usleep_range(200, 400);

	res->isrc = readl(dsim_bl->regs + EXYNOS_DSIM_INTSRC);
	res->fifo = readl(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL);

	while (res->word_cnt < EXYNOS_DSIM_BL_MAX_RX_WORDS) {
		u32 f = readl(dsim_bl->regs + EXYNOS_DSIM_FIFOCTRL);
		u32 w;

		if (f & EXYNOS_DSIM_FIFO_EMPTY_RX)
			break;
		w = readl(dsim_bl->regs + EXYNOS_DSIM_RXFIFO);
		if (w == EXYNOS_DSIM_RXFIFO_EMPTY_VAL)
			break;
		res->words[res->word_cnt++] = w;
	}

	if (!res->word_cnt && (res->isrc & EXYNOS_DSIM_INTSRC_RX_DONE)) {
		u32 w = readl(dsim_bl->regs + EXYNOS_DSIM_RXFIFO);

		if (w != EXYNOS_DSIM_RXFIFO_EMPTY_VAL)
			res->words[res->word_cnt++] = w;
	}

	exynos_dsim_bl_parse_rx(res);
	res->ret = ret;

out_restore:
	if (esc != orig_esc)
		writel(orig_esc, dsim_bl->regs + EXYNOS_DSIM_ESCMODE);
	if (presc > 0 && presc <= 255)
		writel(orig_clk, dsim_bl->regs + EXYNOS_DSIM_CLK_CTRL);
out_unmask:
	if (!dsim_bl->decon_held_masked)
		exynos_dsim_bl_decon_set_mask(dsim_bl, false);
}

static int exynos_dsim_bl_blank_off(struct exynos_dsim_bl *dsim_bl, int mode)
{
	int ret = 0;
	int r;

	if (mode == DSIM_BL_OFF_KEY_28 || mode == DSIM_BL_OFF_KEY_28_10) {
		r = exynos_dsim_bl_send_test_key_lvl1(dsim_bl, true);
		if (r)
			ret = r;
	}

	r = exynos_dsim_bl_send_dcs(dsim_bl, MIPI_DCS_SET_DISPLAY_OFF);
	if (r)
		ret = r;

	if (mode == DSIM_BL_OFF_28_10 || mode == DSIM_BL_OFF_KEY_28_10) {
		msleep(20);
		r = exynos_dsim_bl_send_dcs(dsim_bl, MIPI_DCS_ENTER_SLEEP_MODE);
		if (r)
			ret = r;
		msleep(120);
	}

	if (mode == DSIM_BL_OFF_KEY_28 || mode == DSIM_BL_OFF_KEY_28_10) {
		r = exynos_dsim_bl_send_test_key_lvl1(dsim_bl, false);
		if (r)
			ret = r;
	}

	return ret;
}

static int exynos_dsim_bl_wake_on(struct exynos_dsim_bl *dsim_bl, int mode)
{
	int ret = 0;
	int r;

	if (mode == DSIM_BL_OFF_KEY_28 || mode == DSIM_BL_OFF_KEY_28_10) {
		r = exynos_dsim_bl_send_test_key_lvl1(dsim_bl, true);
		if (r)
			ret = r;
	}

	if (mode == DSIM_BL_OFF_28_10 || mode == DSIM_BL_OFF_KEY_28_10) {
		r = exynos_dsim_bl_send_dcs(dsim_bl, MIPI_DCS_EXIT_SLEEP_MODE);
		if (r)
			ret = r;
		msleep(120);
	}

	r = exynos_dsim_bl_send_dcs(dsim_bl, MIPI_DCS_SET_DISPLAY_ON);
	if (r)
		ret = r;

	if (mode == DSIM_BL_OFF_KEY_28 || mode == DSIM_BL_OFF_KEY_28_10) {
		r = exynos_dsim_bl_send_test_key_lvl1(dsim_bl, false);
		if (r)
			ret = r;
	}

	return ret;
}

static int exynos_dsim_bl_update_status(struct backlight_device *bd)
{
	struct exynos_dsim_bl *dsim_bl = bl_get_data(bd);
	int brightness = backlight_get_brightness(bd);
	bool want_blank = backlight_is_blank(bd) || brightness <= 0;
	int mode = clamp_t(int, READ_ONCE(off_mode), 0, 3);
	bool hold_decon = READ_ONCE(mask_decon);
	u32 dbv;
	int disp_ret = 0;
	int dbv_ret;

	mutex_lock(&dsim_bl->lock);

	if (!READ_ONCE(enable))
		goto out_unlock;

	if (want_blank && !dsim_bl->blanked) {
		if (mode == DSIM_BL_OFF_28_10 || mode == DSIM_BL_OFF_KEY_28_10)
			dbv_ret = exynos_dsim_bl_send_dbv(dsim_bl, 0);
		disp_ret = exynos_dsim_bl_blank_off(dsim_bl, mode);
		dsim_bl->blanked = true;
		dsim_bl->blank_mode = mode;
		if (hold_decon) {
			exynos_dsim_bl_decon_set_mask(dsim_bl, true);
			dsim_bl->decon_held_masked = true;
		}
	} else if (!want_blank && dsim_bl->blanked) {
		if (dsim_bl->decon_held_masked) {
			exynos_dsim_bl_decon_set_mask(dsim_bl, false);
			dsim_bl->decon_held_masked = false;
		}
		disp_ret = exynos_dsim_bl_wake_on(dsim_bl, dsim_bl->blank_mode);
		dsim_bl->blanked = false;
	}

	if (want_blank)
		dbv = 0;
	else
		dbv = clamp_t(u32, brightness, dsim_bl->min_dbv, dsim_bl->max_dbv);

	dbv_ret = exynos_dsim_bl_send_dbv(dsim_bl, dbv);
	if (!dbv_ret)
		dsim_bl->current_dbv = dbv;

	mutex_unlock(&dsim_bl->lock);
	return dbv_ret ? dbv_ret : disp_ret;

out_unlock:
	mutex_unlock(&dsim_bl->lock);
	return 0;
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

static void exynos_dsim_bl_fmt_res(struct seq_file *m,
				   const struct exynos_dsim_bl_read_res *res)
{
	int i;

	seq_printf(m,
		   "reg=0x%02x ret=%d isrc=0x%08x fifo=0x%08x clk=0x%08x words=%u di=0x%02x ecc=0x%02x/0x%02x(%s) err=0x%04x len=%u data=",
		   res->reg, res->ret, res->isrc, res->fifo, res->clk_ctrl,
		   res->word_cnt, res->di, res->ecc_pkt, res->ecc_calc,
		   res->ecc_ok ? "OK" : "BAD", res->err_report, res->data_len);
	if (!res->data_len) {
		seq_puts(m, "none");
	} else {
		for (i = 0; i < res->data_len; i++)
			seq_printf(m, "%02x", res->data[i]);
	}
	seq_puts(m, " raw=");
	if (!res->word_cnt) {
		seq_puts(m, "none");
	} else {
		for (i = 0; i < res->word_cnt; i++)
			seq_printf(m, "%s0x%08x", i ? "," : "", res->words[i]);
	}
	seq_putc(m, '\n');
}

static int dcs_state_show(struct seq_file *m, void *v)
{
	static const struct {
		u8 reg;
		u8 len;
	} probes[] = {
		{ MIPI_DCS_GET_POWER_MODE, 1 },
		{ MIPI_DCS_GET_DISPLAY_MODE, 1 },
		{ MIPI_DCS_GET_SIGNAL_MODE, 1 },
		{ MIPI_DCS_GET_ERROR_COUNT_ON_DSI, 1 },
		{ MIPI_DCS_GET_DISPLAY_BRIGHTNESS, 2 },
		{ MIPI_DCS_GET_CONTROL_DISPLAY, 1 },
		{ MIPI_DCS_GET_DISPLAY_ID, 3 },
	};
	struct exynos_dsim_bl *dsim_bl = m->private;
	struct exynos_dsim_bl_read_res res;
	u32 trig = 0, te_cnt = 0;
	size_t i;

	mutex_lock(&dsim_bl->lock);
	if (dsim_bl->decon_regs) {
		trig = readl(dsim_bl->decon_regs + dsim_bl->decon_trig_off);
		te_cnt = readl(dsim_bl->decon_regs + EXYNOS_DECON_TRIG_TE_CNT_OFF);
	}
	seq_printf(m,
		   "blanked=%u dbv=%u off_mode=%d mask_decon=%u decon_held=%u decon_trig=0x%08x decon_te=0x%08x lp=%u tx_lp=%u pkt_go=%u presc=%u\n",
		   dsim_bl->blanked, dsim_bl->current_dbv,
		   READ_ONCE(off_mode), READ_ONCE(mask_decon),
		   dsim_bl->decon_held_masked, trig, te_cnt,
		   READ_ONCE(read_lp), READ_ONCE(read_tx_lp),
		   READ_ONCE(read_pkt_go), READ_ONCE(read_prescaler));

	for (i = 0; i < ARRAY_SIZE(probes); i++) {
		exynos_dsim_bl_read_dcs_locked(dsim_bl, probes[i].reg,
					       probes[i].len, &res);
		exynos_dsim_bl_fmt_res(m, &res);
	}
	mutex_unlock(&dsim_bl->lock);

	return 0;
}
DEFINE_SHOW_ATTRIBUTE(dcs_state);

static int dcs_reg_show(struct seq_file *m, void *v)
{
	struct exynos_dsim_bl *dsim_bl = m->private;
	struct exynos_dsim_bl_read_res res;

	mutex_lock(&dsim_bl->lock);
	exynos_dsim_bl_read_dcs_locked(dsim_bl, dsim_bl->probe_reg,
				       dsim_bl->probe_len, &res);
	exynos_dsim_bl_fmt_res(m, &res);
	mutex_unlock(&dsim_bl->lock);

	return 0;
}

static int dcs_reg_open(struct inode *inode, struct file *file)
{
	return single_open(file, dcs_reg_show, inode->i_private);
}

static ssize_t dcs_reg_write(struct file *file, const char __user *buf,
			     size_t count, loff_t *ppos)
{
	struct exynos_dsim_bl *dsim_bl = file_inode(file)->i_private;
	char kbuf[32];
	unsigned int reg = 0, len = 4;
	int n;

	if (count >= sizeof(kbuf))
		return -EINVAL;
	if (copy_from_user(kbuf, buf, count))
		return -EFAULT;
	kbuf[count] = '\0';

	n = sscanf(kbuf, "%x %u", &reg, &len);
	if (n < 1 || reg > 0xff || len == 0 || len > 16)
		return -EINVAL;

	mutex_lock(&dsim_bl->lock);
	dsim_bl->probe_reg = (u8)reg;
	dsim_bl->probe_len = (u8)len;
	mutex_unlock(&dsim_bl->lock);

	return count;
}

static const struct file_operations dcs_reg_fops = {
	.owner = THIS_MODULE,
	.open = dcs_reg_open,
	.read = seq_read,
	.write = dcs_reg_write,
	.llseek = seq_lseek,
	.release = single_release,
};

static int tx_journal_show(struct seq_file *m, void *v)
{
	struct exynos_dsim_bl *dsim_bl = m->private;
	u32 total, start, i;

	mutex_lock(&dsim_bl->lock);
	total = dsim_bl->journal_seq;
	start = total > EXYNOS_DSIM_BL_JOURNAL_LEN ?
		total - EXYNOS_DSIM_BL_JOURNAL_LEN : 0;

	seq_printf(m, "total=%u\n", total);
	for (i = start; i < total; i++) {
		const struct exynos_dsim_bl_tx_entry *ent =
			&dsim_bl->journal[i % EXYNOS_DSIM_BL_JOURNAL_LEN];

		seq_printf(m,
			   "seq=%u t_ms=%llu bl_power=%d br=%d blank=%u mode=%u cmd=%s hdr=0x%08x payload=0x%08x fifo_pre=0x%08x fifo_post=0x%08x isrc=0x%08x ret=%d\n",
			   ent->seq, ent->ktime_ms, ent->bl_power, ent->brightness,
			   ent->want_blank, ent->mode, ent->cmd, ent->hdr,
			   ent->payload, ent->fifo_pre, ent->fifo_post,
			   ent->isrc, ent->ret);
	}
	mutex_unlock(&dsim_bl->lock);

	return 0;
}
DEFINE_SHOW_ATTRIBUTE(tx_journal);

static void exynos_dsim_bl_map_decon(struct exynos_dsim_bl *dsim_bl)
{
	struct device_node *fb_np;
	u32 vals[3];
	phys_addr_t phys;

	fb_np = of_find_compatible_node(NULL, NULL, "simple-framebuffer");
	if (!fb_np)
		return;

	if (!of_property_read_u32_array(fb_np, "samsung,decon-trig", vals, 3) &&
	    vals[2] < 0x100) {
		phys = ((phys_addr_t)vals[0] << 32) | vals[1];
		dsim_bl->decon_regs = devm_ioremap(dsim_bl->dev, phys, 0x100);
		if (dsim_bl->decon_regs)
			dsim_bl->decon_trig_off = vals[2];
	}

	of_node_put(fb_np);
}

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
	dsim_bl->probe_reg = MIPI_DCS_GET_POWER_MODE;
	dsim_bl->probe_len = 4;
	mutex_init(&dsim_bl->lock);
	platform_set_drvdata(pdev, dsim_bl);

	dsim_bl->regs = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(dsim_bl->regs))
		return PTR_ERR(dsim_bl->regs);

	exynos_dsim_bl_map_decon(dsim_bl);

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
	dsim_bl->blank_mode = (u8)clamp_t(int, READ_ONCE(off_mode), 0, 3);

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

	dsim_bl->dbg_dir = debugfs_create_dir("exynos-dsim-backlight", NULL);
	debugfs_create_file("dcs_state", 0444, dsim_bl->dbg_dir, dsim_bl,
			    &dcs_state_fops);
	debugfs_create_file("dcs_reg", 0644, dsim_bl->dbg_dir, dsim_bl,
			    &dcs_reg_fops);
	debugfs_create_file("tx_journal", 0444, dsim_bl->dbg_dir, dsim_bl,
			    &tx_journal_fops);

	dev_info(dev, "Exynos DSIM0 DCS 0x51 + 0x28/0x29 backlight ready (dbv %u..%u, default %u, enable=%u, off_mode=%d)\n",
		 dsim_bl->min_dbv, dsim_bl->max_dbv, def_level, enable, off_mode);
	return 0;

err_pm:
	pm_runtime_put_sync(dev);
	return ret;
}

static void exynos_dsim_bl_remove(struct platform_device *pdev)
{
	struct exynos_dsim_bl *dsim_bl = platform_get_drvdata(pdev);

	if (dsim_bl->decon_held_masked) {
		exynos_dsim_bl_decon_set_mask(dsim_bl, false);
		dsim_bl->decon_held_masked = false;
	}
	debugfs_remove_recursive(dsim_bl->dbg_dir);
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

MODULE_DESCRIPTION("Exynos 2100 DSIM0 DCS backlight, sleep/off, and readback driver");
MODULE_LICENSE("GPL");
