/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef __LINUX_P3S_DIAG_H
#define __LINUX_P3S_DIAG_H

#include <linux/init.h>
#include <linux/types.h>

#ifdef CONFIG_P3S_DIAG

/*
 * Boot-ladder milestone bands for SM-G998B (p3s / Exynos 2100).
 *
 * Rows 0..639 are painted by head.S (M1..M4). C-level bands continue at
 * rows 640..1151 (above the center logo) and 2304..2815 (below the center
 * logo), painting into the 1440x3200 a8r8g8b8 bootloader splash buffer at
 * 0xfa000000 and triggering DECON0 (0x19f00000).
 */
void __init p3s_mark_idmap_gone(void);
void __init p3s_mark_linear_ready(void);
void __init p3s_band_early(u32 row, u32 colour);
void __init p3s_late_init(void);
void p3s_band(u32 row, u32 colour);

#else /* CONFIG_P3S_DIAG */

static inline void p3s_mark_idmap_gone(void) { }
static inline void p3s_mark_linear_ready(void) { }
static inline void p3s_band_early(u32 row, u32 colour) { }
static inline void p3s_late_init(void) { }
static inline void p3s_band(u32 row, u32 colour) { }

#endif /* CONFIG_P3S_DIAG */

#endif /* __LINUX_P3S_DIAG_H */
