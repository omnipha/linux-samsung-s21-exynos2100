// SPDX-License-Identifier: GPL-2.0-only
/*
 * C-level boot milestone bands for p3s (SM-G998B / Exynos 2100).
 *
 * Rows 0..639 are painted by arch/arm64/kernel/head.S (M1, M2, M1b, M3, M4).
 * C-level bands continue the ladder in non-overlapping 128-row stripes above
 * and below the bootloader center logo area:
 *
 *   640..767    Yellow       start_kernel() entry (boot ID map)
 *   768..895    Cyan         setup_arch() returned (early_memremap)
 *   896..1023   Orange       console_init() returned (early_memremap)
 *   1024..1151  Chartreuse   do_basic_setup() returned (post-initcalls)
 *   2304..2431  Teal         usb_add_gadget() registered UDC
 *   2432..2559  Violet       gadget_bind_driver() bound gadget (Dark Red on fail)
 *   2560..2687  SpringGreen  gether_connect() USB carrier on
 *   2688..2815  Pink         /init exec attempted (Dark Red on exec fail)
 *
 * The bootloader splash framebuffer on p3s (0xfa000000, 1440x3200x4) is
 * reserved with no-map in DT, so early_memremap() and ioremap_wc() map it
 * safely across every phase.
 */

#include <linux/p3s_diag.h>
#include <linux/bitops.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/minmax.h>
#include <linux/sizes.h>
#include <linux/workqueue.h>
#include <asm/cacheflush.h>
#include <asm/early_ioremap.h>
#include <asm/memory.h>
#include <asm/page.h>

#define P3S_FB_PHYS		0xfa000000UL
#define P3S_FB_STRIDE		5760U
#define P3S_FB_SIZE		(1440U * 3200U * 4U)	/* 0x1194000 */
#define P3S_BAND_ROWS		128U
#define P3S_BAND_BYTES		(P3S_BAND_ROWS * P3S_FB_STRIDE)
#define P3S_MAP_CHUNK		SZ_256K

/* Exynos 2100 DECON0 SFRs (cal_2100/regs-decon.h) */
#define P3S_DECON_PHYS		0x19f00000UL
#define P3S_DECON_GLOBAL_CON	0x0020U
#define P3S_DECON_TRIG_CON	0x0030U
#define P3S_DECON_SHD_UP_REQ	0x0050U
#define P3S_DECON_POLL_MAX	16384

static bool p3s_idmap_removed;
static bool p3s_linear_ready_flag;
static void __iomem *p3s_fb_map;
static void __iomem *p3s_decon_map;
static struct work_struct p3s_kick_work;

void __init p3s_mark_idmap_gone(void)
{
	p3s_idmap_removed = true;
}

void __init p3s_mark_linear_ready(void)
{
	p3s_linear_ready_flag = true;
}

static bool __init p3s_idmap_alive(void)
{
	return !p3s_idmap_removed && memstart_addr < 0;
}

static void p3s_fill_band(void *addr, unsigned long bytes, u32 colour)
{
	u32 *q = addr;
	unsigned long i;

	for (i = 0; i < bytes / sizeof(u32); i++)
		q[i] = colour;
}

static void p3s_decon_kick(void __iomem *decon)
{
	u32 orig_trig, v;
	bool unmasked;
	int i;

	orig_trig = readl(decon + P3S_DECON_TRIG_CON);
	unmasked = (orig_trig & (BIT(4) | BIT(0))) == BIT(0);

	v = readl(decon + P3S_DECON_SHD_UP_REQ);
	writel(v | 0x3fU, decon + P3S_DECON_SHD_UP_REQ);

	v = readl(decon + P3S_DECON_GLOBAL_CON);
	writel(v | 0x3U, decon + P3S_DECON_GLOBAL_CON);

	v = readl(decon + P3S_DECON_SHD_UP_REQ);
	writel(v | BIT(31), decon + P3S_DECON_SHD_UP_REQ);

	for (i = 0; i < P3S_DECON_POLL_MAX; i++)
		if (readl(decon + P3S_DECON_GLOBAL_CON) & BIT(4))
			break;

	if (!unmasked)
		writel((orig_trig & ~BIT(4)) | BIT(0), decon + P3S_DECON_TRIG_CON);

	for (i = 0; i < P3S_DECON_POLL_MAX; i++)
		if (!readl(decon + P3S_DECON_SHD_UP_REQ))
			break;

	if (!unmasked)
		writel(orig_trig, decon + P3S_DECON_TRIG_CON);
}

static void p3s_kick_work_fn(struct work_struct *work)
{
	if (p3s_decon_map)
		p3s_decon_kick(p3s_decon_map);
}

static void __init p3s_kick_early(bool idmap)
{
	void *vaddr;

	if (idmap)
		vaddr = (void *)P3S_DECON_PHYS;
	else
		vaddr = early_ioremap(P3S_DECON_PHYS, PAGE_SIZE);

	if (vaddr) {
		p3s_decon_kick((void __iomem *)vaddr);
		if (!idmap)
			early_iounmap(vaddr, PAGE_SIZE);
	}
}

void __init p3s_band_early(u32 row, u32 colour)
{
	unsigned long band_off = (unsigned long)row * P3S_FB_STRIDE;
	bool idmap = p3s_idmap_alive();
	unsigned long pos = 0;

	if (band_off + P3S_BAND_BYTES > P3S_FB_SIZE)
		return;

	if (!idmap && !p3s_linear_ready_flag)
		return;

	while (pos < P3S_BAND_BYTES) {
		unsigned long phys = P3S_FB_PHYS + band_off + pos;
		unsigned long align_off = offset_in_page(phys);
		unsigned long paint = min(P3S_BAND_BYTES - pos,
					  P3S_MAP_CHUNK - align_off);
		unsigned long map_len = ALIGN(align_off + paint, PAGE_SIZE);
		void *p;

		if (idmap)
			p = (void *)(phys & PAGE_MASK);
		else
			p = early_memremap(phys & PAGE_MASK, map_len);

		if (!p) {
			pr_err("p3s: early_memremap failed at row %u\n", row);
			return;
		}

		p3s_fill_band((u8 *)p + align_off, paint, colour);
		dcache_clean_inval_poc((unsigned long)p + align_off,
				       (unsigned long)p + align_off + paint);

		if (!idmap)
			early_memunmap(p, map_len);

		pos += paint;
	}

	p3s_kick_early(idmap);
}

void __init p3s_late_init(void)
{
	if (p3s_fb_map)
		return;

	INIT_WORK(&p3s_kick_work, p3s_kick_work_fn);
	p3s_fb_map = ioremap_wc(P3S_FB_PHYS, P3S_FB_SIZE);
	p3s_decon_map = ioremap(P3S_DECON_PHYS, PAGE_SIZE);
	if (!p3s_fb_map || !p3s_decon_map)
		pr_err("p3s: diag ioremap failed (fb=%p decon=%p)\n",
		       p3s_fb_map, p3s_decon_map);
}

void p3s_band(u32 row, u32 colour)
{
	unsigned long band_off = (unsigned long)row * P3S_FB_STRIDE;
	void *p;

	if (!p3s_fb_map || band_off + P3S_BAND_BYTES > P3S_FB_SIZE)
		return;

	p = (void *)((u8 __force *)p3s_fb_map + band_off);
	p3s_fill_band(p, P3S_BAND_BYTES, colour);
	mb();

	if (!p3s_decon_map)
		return;

	if (irqs_disabled() && system_percpu_wq)
		schedule_work(&p3s_kick_work);
	else
		p3s_decon_kick(p3s_decon_map);
}
