#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# test-exynos-dsim-bl.sh — Host C unit test compiling and exercising the real
# drivers/video/backlight/exynos_dsim_bl.c driver against mocked DSIM0 MMIO (#129).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(cd -- "${SCRIPT_DIR}/../.." && pwd)
DRIVER_C="${REPO_ROOT}/drivers/video/backlight/exynos_dsim_bl.c"

if [ ! -f "${DRIVER_C}" ]; then
	echo "FAIL: missing ${DRIVER_C}" >&2
	exit 1
fi

TMPDIR_HOST=$(mktemp -d /tmp/p3s-dsim-bl-test.XXXXXX)
trap 'rm -rf "${TMPDIR_HOST}"' EXIT
INC_DIR="${TMPDIR_HOST}/include"
mkdir -p "${INC_DIR}/linux" "${INC_DIR}/video"

cat > "${INC_DIR}/linux/types.h" <<'EOF'
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int32_t s32;
typedef int64_t s64;
EOF

cat > "${INC_DIR}/linux/kernel.h" <<'EOF'
#pragma once
#include <linux/types.h>
#define BIT(nr) (1UL << (nr))
#define GENMASK(h, l) (((~0UL) - (1UL << (l)) + 1) & (~0UL >> (64 - 1 - (h))))
#define clamp_t(type, val, lo, hi) \
	((type)(val) < (type)(lo) ? (type)(lo) : \
	 ((type)(val) > (type)(hi) ? (type)(hi) : (type)(val)))
#define READ_ONCE(x) (x)
#ifndef __iomem
#define __iomem
#endif
#ifndef __init
#define __init
#endif
EOF

cat > "${INC_DIR}/linux/err.h" <<'EOF'
#pragma once
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#define MAX_ERRNO 4095
#define IS_ERR(ptr) ((uintptr_t)(ptr) >= (uintptr_t)-MAX_ERRNO)
#define PTR_ERR(ptr) ((long)(intptr_t)(ptr))
#define ERR_PTR(err) ((void *)(intptr_t)(err))
EOF

cat > "${INC_DIR}/linux/errno.h" <<'EOF'
#pragma once
#include_next <linux/errno.h>
EOF

cat > "${INC_DIR}/linux/ktime.h" <<'EOF'
#pragma once
#include <linux/types.h>
typedef s64 ktime_t;
ktime_t mock_ktime_get(void);
#define ktime_get() mock_ktime_get()
static inline ktime_t ktime_add_ms(ktime_t kt, u64 msec) { return kt + (s64)msec * 1000000LL; }
static inline bool ktime_before(ktime_t a, ktime_t b) { return a < b; }
EOF

cat > "${INC_DIR}/linux/delay.h" <<'EOF'
#pragma once
void mock_advance_ns(long ns);
static inline void usleep_range(unsigned long min, unsigned long max)
{
	(void)max;
	mock_advance_ns((long)min * 1000L);
}
EOF

cat > "${INC_DIR}/linux/io.h" <<'EOF'
#pragma once
#include <linux/kernel.h>
u32 mock_readl(const volatile void *addr);
void mock_writel(u32 val, volatile void *addr);
#define readl(addr) mock_readl((const volatile void *)(addr))
#define writel(val, addr) mock_writel((u32)(val), (volatile void *)(addr))
EOF

cat > "${INC_DIR}/linux/iopoll.h" <<'EOF'
#pragma once
#include <linux/io.h>
#include <linux/delay.h>
#include <linux/errno.h>
#define readl_poll_timeout(addr, val, cond, sleep_us, timeout_us) \
({ \
	unsigned long _elapsed = 0; \
	int _rc = 0; \
	for (;;) { \
		(val) = readl(addr); \
		if (cond) \
			break; \
		if (_elapsed >= (unsigned long)(timeout_us)) { \
			_rc = -ETIMEDOUT; \
			break; \
		} \
		usleep_range((sleep_us), (sleep_us)); \
		_elapsed += (sleep_us); \
	} \
	_rc; \
})
EOF

cat > "${INC_DIR}/linux/mutex.h" <<'EOF'
#pragma once
struct mutex { int locked; };
void mock_mutex_lock(struct mutex *m);
void mock_mutex_unlock(struct mutex *m);
static inline void mutex_init(struct mutex *m) { m->locked = 0; }
#define mutex_lock(m) mock_mutex_lock(m)
#define mutex_unlock(m) mock_mutex_unlock(m)
EOF

cat > "${INC_DIR}/linux/module.h" <<'EOF'
#pragma once
#define module_param(name, type, perm)
#define MODULE_PARM_DESC(parm, desc)
#define MODULE_DEVICE_TABLE(type, name)
#define MODULE_DESCRIPTION(d)
#define MODULE_LICENSE(l)
EOF

cat > "${INC_DIR}/linux/of.h" <<'EOF'
#pragma once
#include <linux/types.h>
struct device_node { int dummy; };
struct of_device_id { const char *compatible; };
static inline int of_property_read_u32(const struct device_node *np, const char *p, u32 *out)
{
	(void)np; (void)p; (void)out;
	return -1;
}
EOF

cat > "${INC_DIR}/linux/clk.h" <<'EOF'
#pragma once
struct device;
struct clk_bulk_data { int dummy; };
static inline int devm_clk_bulk_get_all_enabled(struct device *dev, struct clk_bulk_data **clks)
{
	(void)dev; (void)clks;
	return 0;
}
EOF

cat > "${INC_DIR}/linux/platform_device.h" <<'EOF'
#pragma once
#include <linux/of.h>
struct device {
	struct device_node *of_node;
	void *drvdata;
};
struct platform_device {
	struct device dev;
};
struct platform_driver {
	struct {
		const char *name;
		const struct of_device_id *of_match_table;
	} driver;
	int (*probe)(struct platform_device *);
	void (*remove)(struct platform_device *);
};
#define module_platform_driver(drv) \
	static const void *const __attribute__((unused)) _used_##drv = &(drv)
static inline void platform_set_drvdata(struct platform_device *pdev, void *data) { pdev->dev.drvdata = data; }
static inline void *devm_kzalloc(struct device *dev, size_t size, int gfp) { (void)dev; (void)size; (void)gfp; return NULL; }
static inline void *devm_platform_ioremap_resource(struct platform_device *pdev, unsigned int idx) { (void)pdev; (void)idx; return NULL; }
static inline int dev_err_probe(struct device *dev, int err, const char *fmt, ...) { (void)dev; (void)fmt; return err; }
#define GFP_KERNEL 0
void mock_dev_warn(struct device *dev, const char *fmt, ...);
#define dev_warn_ratelimited mock_dev_warn
#define dev_info(dev, fmt, ...) ((void)0)
EOF

cat > "${INC_DIR}/linux/pm_runtime.h" <<'EOF'
#pragma once
struct device;
static inline int devm_pm_runtime_enable(struct device *dev) { (void)dev; return 0; }
static inline int pm_runtime_resume_and_get(struct device *dev) { (void)dev; return 0; }
static inline int pm_runtime_put_sync(struct device *dev) { (void)dev; return 0; }
EOF

cat > "${INC_DIR}/linux/backlight.h" <<'EOF'
#pragma once
#include <linux/types.h>
struct device;
struct backlight_device;
enum backlight_type { BACKLIGHT_RAW = 1 };
enum backlight_scale { BACKLIGHT_SCALE_LINEAR = 1 };
#define FB_BLANK_UNBLANK 0
#define FB_BLANK_POWERDOWN 4
#define BL_CORE_SUSPENDED (1U << 0)
struct backlight_properties {
	int brightness;
	int max_brightness;
	int power;
	int fb_blank;
	unsigned int state;
	enum backlight_type type;
	enum backlight_scale scale;
};
struct backlight_ops {
	int (*update_status)(struct backlight_device *);
	int (*get_brightness)(struct backlight_device *);
};
struct backlight_device {
	struct backlight_properties props;
	const struct backlight_ops *ops;
	void *data;
};
static inline void *bl_get_data(struct backlight_device *bd) { return bd->data; }
static inline bool backlight_is_blank(const struct backlight_device *bd)
{
	return bd->props.power != FB_BLANK_UNBLANK ||
	       bd->props.fb_blank != FB_BLANK_UNBLANK ||
	       (bd->props.state & BL_CORE_SUSPENDED);
}
static inline int backlight_get_brightness(const struct backlight_device *bd)
{
	return backlight_is_blank(bd) ? 0 : bd->props.brightness;
}
static inline struct backlight_device *devm_backlight_device_register(
	struct device *dev, const char *name, struct device *parent, void *devdata,
	const struct backlight_ops *ops, const struct backlight_properties *props)
{
	(void)dev; (void)name; (void)parent; (void)devdata; (void)ops; (void)props;
	return NULL;
}
EOF

cat > "${INC_DIR}/video/mipi_display.h" <<'EOF'
#pragma once
enum {
	MIPI_DSI_DCS_SHORT_WRITE = 0x05,
	MIPI_DSI_DCS_LONG_WRITE = 0x39,
};
enum {
	MIPI_DCS_ENTER_SLEEP_MODE = 0x10,
	MIPI_DCS_EXIT_SLEEP_MODE = 0x11,
	MIPI_DCS_SET_DISPLAY_OFF = 0x28,
	MIPI_DCS_SET_DISPLAY_ON = 0x29,
	MIPI_DCS_SET_DISPLAY_BRIGHTNESS = 0x51,
};
EOF

TEST_C="${TMPDIR_HOST}/test_runner.c"
cat > "${TEST_C}" <<'EOF'
#include <assert.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include "drivers/video/backlight/exynos_dsim_bl.c"

enum pkt_kind {
	PKT_DCS_SHORT,
	PKT_DCS_LONG_DBV,
	PKT_OTHER,
};

struct sent_pkt {
	enum pkt_kind kind;
	u8 dtype;
	u8 dcs_cmd;
	u32 hdr;
	u32 payload;
	bool wrote_payload;
};

static struct {
	u8 mmio[0x300];
	s64 now_ns;
	int warn_count;
	int mutex_depth;
	bool cmd_pkt_go;
	bool cur_wrote_payload;
	u32 cur_payload;
	struct sent_pkt pkts[256];
	int num_pkts;
	/* Failure injection */
	int fail_intsrc_on_tx_idx;     /* 1-based tx index */
	int fail_fifo_on_tx_idx;       /* 1-based tx index */
	int fail_wait_blank_on_call;   /* 1-based wait_blank call index */
	int tx_attempts;
	int wait_blank_calls;
	int fifo_reads_in_tx;
	bool in_fifo_wait;
	u32 initial_escmode;
} g_hw;

static void reset_hw(void)
{
	memset(&g_hw, 0, sizeof(g_hw));
	g_hw.initial_escmode = EXYNOS_DSIM_ESCMODE_CMD_LPDT;
	*(u32 *)(g_hw.mmio + EXYNOS_DSIM_VERSION) = EXYNOS_DSIM_VERSION_2100;
	*(u32 *)(g_hw.mmio + EXYNOS_DSIM_CONFIG) = 0x0f; /* command mode, 4 lanes */
	*(u32 *)(g_hw.mmio + EXYNOS_DSIM_CLK_CTRL) =
		EXYNOS_DSIM_CLK_WORDCLK_EN | EXYNOS_DSIM_CLK_ESCCLK_EN;
	*(u32 *)(g_hw.mmio + EXYNOS_DSIM_DPHY_STATUS) = EXYNOS_DSIM_DPHY_STOPSTATE_ALL;
	*(u32 *)(g_hw.mmio + EXYNOS_DSIM_FIFOCTRL) = EXYNOS_DSIM_FIFO_TX_EMPTY;
	*(u32 *)(g_hw.mmio + EXYNOS_DSIM_ESCMODE) = g_hw.initial_escmode;
}

ktime_t mock_ktime_get(void)
{
	return g_hw.now_ns;
}

void mock_advance_ns(long ns)
{
	g_hw.now_ns += ns;
}

void mock_dev_warn(struct device *dev, const char *fmt, ...)
{
	(void)dev;
	(void)fmt;
	g_hw.warn_count++;
}

void mock_mutex_lock(struct mutex *m)
{
	assert(m->locked == 0);
	m->locked = 1;
	g_hw.mutex_depth++;
}

void mock_mutex_unlock(struct mutex *m)
{
	assert(m->locked == 1);
	m->locked = 0;
	g_hw.mutex_depth--;
}

u32 mock_readl(const volatile void *addr)
{
	uintptr_t off = (const u8 *)addr - g_hw.mmio;
	assert(off + 4 <= sizeof(g_hw.mmio));

	if (off == EXYNOS_DSIM_MIPI_STATUS) {
		g_hw.wait_blank_calls++;
		if (g_hw.fail_wait_blank_on_call == g_hw.wait_blank_calls) {
			g_hw.now_ns += 60LL * 1000000LL; /* jump past 50ms window */
			return EXYNOS_DSIM_MIPI_FRM_PROCESSING;
		}
		return 0;
	}

	if (off == EXYNOS_DSIM_FIFOCTRL && g_hw.in_fifo_wait) {
		g_hw.fifo_reads_in_tx++;
		if (g_hw.fail_fifo_on_tx_idx == g_hw.tx_attempts)
			return 0; /* stay non-empty until poll timeout */
		return EXYNOS_DSIM_FIFO_TX_EMPTY;
	}

	if (off == EXYNOS_DSIM_INTSRC) {
		if (g_hw.fail_intsrc_on_tx_idx == g_hw.tx_attempts)
			return EXYNOS_DSIM_INTSRC_ABNORMAL_CMD;
		return EXYNOS_DSIM_INTSRC_PL_EMPTY | EXYNOS_DSIM_INTSRC_PH_EMPTY;
	}

	return *(u32 *)(g_hw.mmio + off);
}

void mock_writel(u32 val, volatile void *addr)
{
	uintptr_t off = (const u8 *)addr - g_hw.mmio;
	assert(off + 4 <= sizeof(g_hw.mmio));
	*(u32 *)(g_hw.mmio + off) = val;

	if (off == EXYNOS_DSIM_CMD_CONFIG) {
		if (val & EXYNOS_DSIM_CMD_PKT_GO_EN) {
			g_hw.cmd_pkt_go = true;
			g_hw.cur_wrote_payload = false;
			g_hw.cur_payload = 0;
		} else {
			g_hw.cmd_pkt_go = false;
			g_hw.in_fifo_wait = true;
			g_hw.fifo_reads_in_tx = 0;
		}
		return;
	}

	if (off == EXYNOS_DSIM_PAYLOAD) {
		assert(g_hw.cmd_pkt_go);
		g_hw.cur_wrote_payload = true;
		g_hw.cur_payload = val;
		return;
	}

	if (off == EXYNOS_DSIM_PKTHDR) {
		struct sent_pkt p = {};
		assert(g_hw.cmd_pkt_go);
		g_hw.tx_attempts++;
		p.dtype = val & 0xff;
		p.hdr = val;
		p.wrote_payload = g_hw.cur_wrote_payload;
		p.payload = g_hw.cur_payload;
		if (p.dtype == MIPI_DSI_DCS_SHORT_WRITE) {
			assert(!p.wrote_payload);
			p.kind = PKT_DCS_SHORT;
			p.dcs_cmd = (val >> 8) & 0xff;
		} else if (p.dtype == MIPI_DSI_DCS_LONG_WRITE) {
			assert(p.wrote_payload);
			p.kind = PKT_DCS_LONG_DBV;
			p.dcs_cmd = p.payload & 0xff;
		} else {
			p.kind = PKT_OTHER;
		}
		assert(p.dcs_cmd != MIPI_DCS_ENTER_SLEEP_MODE &&
		       p.dcs_cmd != MIPI_DCS_EXIT_SLEEP_MODE);
		assert(g_hw.num_pkts < (int)(sizeof(g_hw.pkts) / sizeof(g_hw.pkts[0])));
		g_hw.pkts[g_hw.num_pkts++] = p;
		return;
	}

	if (off == EXYNOS_DSIM_ESCMODE && val == g_hw.initial_escmode)
		g_hw.in_fifo_wait = false;
}

static void init_bl_dev(struct exynos_dsim_bl *priv, struct backlight_device *bd,
			struct device *dev)
{
	memset(priv, 0, sizeof(*priv));
	memset(bd, 0, sizeof(*bd));
	memset(dev, 0, sizeof(*dev));
	priv->dev = dev;
	priv->regs = g_hw.mmio;
	mutex_init(&priv->lock);
	priv->min_dbv = EXYNOS_DSIM_BL_DEFAULT_MIN;
	priv->max_dbv = EXYNOS_DSIM_BL_DEFAULT_MAX;
	priv->current_dbv = EXYNOS_DSIM_BL_DEFAULT_LEVEL;
	priv->blanked = false;
	bd->ops = &exynos_dsim_bl_ops;
	bd->data = priv;
	bd->props.brightness = 466;
	bd->props.max_brightness = priv->max_dbv;
	bd->props.power = FB_BLANK_UNBLANK;
	bd->props.fb_blank = FB_BLANK_UNBLANK;
}

static u32 expected_dbv_payload(u32 dbv)
{
	u8 msb = (dbv >> 8) & 0x07;
	u8 lsb = dbv & 0xff;
	return MIPI_DCS_SET_DISPLAY_BRIGHTNESS | ((u32)msb << 8) | ((u32)lsb << 16);
}

int main(void)
{
	struct exynos_dsim_bl priv;
	struct backlight_device bd;
	struct device dev;
	int i, rc;

	/* 1. Blank transition: exactly one 0x28 then DBV 0 */
	reset_hw();
	init_bl_dev(&priv, &bd, &dev);
	bd.props.power = FB_BLANK_POWERDOWN;
	rc = exynos_dsim_bl_update_status(&bd);
	assert(rc == 0);
	assert(g_hw.mutex_depth == 0);
	assert(priv.blanked == true);
	assert(exynos_dsim_bl_get_brightness(&bd) == 0);
	assert(g_hw.num_pkts == 2);
	assert(g_hw.pkts[0].dtype == MIPI_DSI_DCS_SHORT_WRITE &&
	       g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_OFF &&
	       !g_hw.pkts[0].wrote_payload);
	assert(g_hw.pkts[1].dtype == MIPI_DSI_DCS_LONG_WRITE &&
	       g_hw.pkts[1].payload == expected_dbv_payload(0));
	assert(*(u32 *)(g_hw.mmio + EXYNOS_DSIM_ESCMODE) == g_hw.initial_escmode);
	printf("PASS: blank transition emits 0x28 (no payload) then DBV 0\n");

	/* 2. Repeated updates while staying blanked do NOT resend 0x28 */
	g_hw.num_pkts = 0;
	bd.props.brightness = 200;
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	bd.props.brightness = 0;
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	bd.props.brightness = 1500;
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	assert(g_hw.num_pkts == 3);
	for (i = 0; i < 3; i++) {
		assert(g_hw.pkts[i].dtype == MIPI_DSI_DCS_LONG_WRITE);
		assert(g_hw.pkts[i].payload == expected_dbv_payload(0));
	}
	assert(g_hw.mutex_depth == 0);
	printf("PASS: repeated updates while blanked never resend 0x28 and keep DBV 0\n");

	/* 3. Unblank transition: exactly one 0x29 then requested DBV */
	g_hw.num_pkts = 0;
	bd.props.power = FB_BLANK_UNBLANK;
	bd.props.brightness = 466;
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	assert(priv.blanked == false);
	assert(exynos_dsim_bl_get_brightness(&bd) == 466);
	assert(g_hw.num_pkts == 2);
	assert(g_hw.pkts[0].dtype == MIPI_DSI_DCS_SHORT_WRITE &&
	       g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_ON &&
	       !g_hw.pkts[0].wrote_payload);
	assert(g_hw.pkts[1].dtype == MIPI_DSI_DCS_LONG_WRITE &&
	       g_hw.pkts[1].payload == expected_dbv_payload(466));
	printf("PASS: unblank transition emits 0x29 (no payload) then requested DBV 466\n");

	/* 4. Brightness change while awake does NOT emit 0x29 or 0x28 */
	g_hw.num_pkts = 0;
	bd.props.brightness = 1200;
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	assert(g_hw.num_pkts == 1);
	assert(g_hw.pkts[0].dtype == MIPI_DSI_DCS_LONG_WRITE &&
	       g_hw.pkts[0].payload == expected_dbv_payload(1200));
	printf("PASS: brightness change while awake emits only 0x51 DBV\n");

	/* 5. Zero brightness with bl_power=0 also sends 0x28->DBV 0, restore sends 0x29->min_dbv clamped */
	g_hw.num_pkts = 0;
	bd.props.brightness = 0;
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	assert(priv.blanked == true);
	assert(g_hw.num_pkts == 2 && g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_OFF &&
	       g_hw.pkts[1].payload == expected_dbv_payload(0));
	g_hw.num_pkts = 0;
	bd.props.brightness = 1; /* clamped to min_dbv=8 */
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	assert(priv.blanked == false);
	assert(g_hw.num_pkts == 2 && g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_ON &&
	       g_hw.pkts[1].payload == expected_dbv_payload(8));
	printf("PASS: brightness=0 -> 1 path transitions 0x28/0 and 0x29/min_dbv cleanly\n");

	/* 6. 20 blank/wake cycles stay exact and lock-balanced */
	for (i = 0; i < 20; i++) {
		g_hw.num_pkts = 0;
		bd.props.power = FB_BLANK_POWERDOWN;
		assert(exynos_dsim_bl_update_status(&bd) == 0);
		assert(g_hw.num_pkts == 2 && g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_OFF &&
		       g_hw.pkts[1].payload == expected_dbv_payload(0));

		g_hw.num_pkts = 0;
		bd.props.power = FB_BLANK_UNBLANK;
		bd.props.brightness = 466;
		assert(exynos_dsim_bl_update_status(&bd) == 0);
		assert(g_hw.num_pkts == 2 && g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_ON &&
		       g_hw.pkts[1].payload == expected_dbv_payload(466));
	}
	assert(g_hw.mutex_depth == 0);
	printf("PASS: 20 consecutive blank/wake cycles emit exact [0x28,0] and [0x29,466]\n");

	/* 7a. TX INTSRC error on 0x28 logs warning, still runs DBV 0 write, unlocks mutex */
	reset_hw();
	init_bl_dev(&priv, &bd, &dev);
	g_hw.fail_intsrc_on_tx_idx = 1;
	bd.props.power = FB_BLANK_POWERDOWN;
	rc = exynos_dsim_bl_update_status(&bd);
	assert(rc == -EIO);
	assert(g_hw.warn_count >= 1);
	assert(g_hw.mutex_depth == 0);
	assert(g_hw.num_pkts == 2);
	assert(g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_OFF);
	assert(g_hw.pkts[1].dtype == MIPI_DSI_DCS_LONG_WRITE &&
	       g_hw.pkts[1].payload == expected_dbv_payload(0));
	assert(priv.current_dbv == 0);
	printf("PASS: 0x28 INTSRC error logs warning, still writes DBV 0, and releases mutex\n");

	/* 7b. FIFO drain timeout on 0x28 still executes DBV 0 without hang */
	reset_hw();
	init_bl_dev(&priv, &bd, &dev);
	g_hw.fail_fifo_on_tx_idx = 1;
	bd.props.power = FB_BLANK_POWERDOWN;
	rc = exynos_dsim_bl_update_status(&bd);
	assert(rc == -ETIMEDOUT);
	assert(g_hw.warn_count >= 1);
	assert(g_hw.mutex_depth == 0);
	assert(g_hw.num_pkts == 2);
	assert(g_hw.pkts[0].dcs_cmd == MIPI_DCS_SET_DISPLAY_OFF);
	assert(g_hw.pkts[1].payload == expected_dbv_payload(0));
	assert(*(u32 *)(g_hw.mmio + EXYNOS_DSIM_ESCMODE) == g_hw.initial_escmode);
	printf("PASS: 0x28 FIFO timeout still writes DBV 0 without hang and restores ESCMODE\n");

	/* 7c. Wait-blanking timeout on 0x29 during wake still executes requested DBV without hang */
	reset_hw();
	init_bl_dev(&priv, &bd, &dev);
	priv.blanked = true;
	priv.current_dbv = 0;
	g_hw.fail_wait_blank_on_call = 1; /* first call (0x29) times out, second (0x51) succeeds */
	bd.props.power = FB_BLANK_UNBLANK;
	bd.props.brightness = 466;
	rc = exynos_dsim_bl_update_status(&bd);
	assert(rc == -ETIMEDOUT);
	assert(g_hw.warn_count >= 1);
	assert(g_hw.mutex_depth == 0);
	assert(g_hw.num_pkts == 1); /* 0x29 timed out in wait_blanking, 0x51 still sent cleanly */
	assert(g_hw.pkts[0].dtype == MIPI_DSI_DCS_LONG_WRITE &&
	       g_hw.pkts[0].payload == expected_dbv_payload(466));
	assert(priv.current_dbv == 466);
	printf("PASS: 0x29 blanking-wait timeout still writes requested DBV 466 without wedging\n");

	/* 7d. If 0x28 and 0x51 both fail, mutex is still released and current_dbv preserved */
	reset_hw();
	init_bl_dev(&priv, &bd, &dev);
	g_hw.fail_intsrc_on_tx_idx = 1;
	g_hw.fail_fifo_on_tx_idx = 2;
	bd.props.power = FB_BLANK_POWERDOWN;
	rc = exynos_dsim_bl_update_status(&bd);
	assert(rc == -ETIMEDOUT);
	assert(g_hw.mutex_depth == 0);
	assert(priv.current_dbv == EXYNOS_DSIM_BL_DEFAULT_LEVEL);
	printf("PASS: double TX failure releases mutex cleanly and preserves current_dbv\n");

	/* 8. enable=0 skips hardware writes cleanly and keeps mutex unlocked */
	reset_hw();
	init_bl_dev(&priv, &bd, &dev);
	enable = false;
	bd.props.power = FB_BLANK_POWERDOWN;
	assert(exynos_dsim_bl_update_status(&bd) == 0);
	assert(g_hw.num_pkts == 0);
	assert(g_hw.mutex_depth == 0);
	printf("PASS: module enable=0 skips DSIM0 writes cleanly\n");

	printf("ALL_TESTS_PASSED (11)\n");
	return 0;
}
EOF

cc -Wall -Wextra -Werror -O2 -I"${INC_DIR}" -I"${REPO_ROOT}" "${TEST_C}" -o "${TMPDIR_HOST}/test_runner"
"${TMPDIR_HOST}/test_runner"
