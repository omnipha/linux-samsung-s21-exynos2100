// SPDX-License-Identifier: ISC
/*
 * Exynos2100 PCIE_GEN2 (HSI1) S2MPU Stage-2 access permission wrapper for
 * BCM4389 (14e4:4441).
 *
 * Exynos2100 stock HARX EL2 protects HSI1 PCIe Gen2 DMA via S2MPU (subsystem
 * index 7 "PCIE_GEN2" in stock exynos2100.dts; HVC_FID_SET_S2MPU = 0xC6000100,
 * 32 KiB granules, ATTR_RW=3 / ATTR_NO_ACCESS=0). Upstream brcmfmac DMA API
 * calls do not issue these vendor HVC calls, so firmware traps on its first
 * host-memory access without Stage-2 RW grants.
 */

#include <linux/arm-smccc.h>
#include <linux/dma-mapping.h>
#include <linux/kernel.h>
#include <linux/overflow.h>
#include <linux/pci.h>
#include <linux/sizes.h>
#include <linux/spinlock.h>

#define BRCMFMAC_S2MPU_IMPLEMENTATION
#include "s2mpu.h"

#define BCM4389_VENDOR_ID		0x14e4
#define BCM4389_PCIE_DEVICE_ID		0x4441

#define EXYNOS_HVC_SET_S2MPU		0xc6000100UL
#define EXYNOS_S2MPU_PCIE_GEN2_IDX	7UL

#define EXYNOS_S2MPU_NO_ACCESS		0UL
#define EXYNOS_S2MPU_READ_WRITE		3UL
#define EXYNOS_S2MPU_GRANULE		SZ_32K
#define EXYNOS_S2MPU_LOW_RAM_BASE	0x80000000ULL
#define EXYNOS_S2MPU_LOW_RAM_END	0x100000000ULL
#define EXYNOS_S2MPU_LOW_RAM_PAGES	((EXYNOS_S2MPU_LOW_RAM_END - \
					  EXYNOS_S2MPU_LOW_RAM_BASE) / \
					 EXYNOS_S2MPU_GRANULE)
#define EXYNOS_S2MPU_HIGH_RAM_BASE	0x880000000ULL
#define EXYNOS_S2MPU_HIGH_RAM_END	0xc00000000ULL
#define EXYNOS_S2MPU_HIGH_RAM_PAGES	((EXYNOS_S2MPU_HIGH_RAM_END - \
					  EXYNOS_S2MPU_HIGH_RAM_BASE) / \
					 EXYNOS_S2MPU_GRANULE)

static DEFINE_SPINLOCK(brcmf_s2mpu_lock);
static u16 brcmf_s2mpu_low_refs[EXYNOS_S2MPU_LOW_RAM_PAGES];
static u16 brcmf_s2mpu_high_refs[EXYNOS_S2MPU_HIGH_RAM_PAGES];

static bool brcmf_s2mpu_required(struct device *dev)
{
	struct pci_dev *pdev;

	if (!dev_is_pci(dev))
		return false;

	pdev = to_pci_dev(dev);
	return pdev->vendor == BCM4389_VENDOR_ID &&
	       pdev->device == BCM4389_PCIE_DEVICE_ID;
}

static unsigned long brcmf_s2mpu_hvc(dma_addr_t base,
				     unsigned long permission)
{
	struct arm_smccc_res res = {};

	mb();
	arm_smccc_hvc(EXYNOS_HVC_SET_S2MPU,
		      EXYNOS_S2MPU_PCIE_GEN2_IDX, base, EXYNOS_S2MPU_GRANULE,
		      permission, 0, 0, 0, &res);
	mb();

	return res.a0;
}

static int brcmf_s2mpu_bounds(dma_addr_t dma_addr, size_t size,
			      dma_addr_t *first, dma_addr_t *last)
{
	u64 end;

	if (!size)
		return -EINVAL;
	if (check_add_overflow((u64)dma_addr, (u64)size, &end))
		return -EOVERFLOW;

	*first = round_down(dma_addr, (dma_addr_t)EXYNOS_S2MPU_GRANULE);
	*last = round_up(end, (u64)EXYNOS_S2MPU_GRANULE);

	if ((*first >= EXYNOS_S2MPU_LOW_RAM_BASE &&
	     *last <= EXYNOS_S2MPU_LOW_RAM_END) ||
	    (*first >= EXYNOS_S2MPU_HIGH_RAM_BASE &&
	     *last <= EXYNOS_S2MPU_HIGH_RAM_END))
		return 0;

	return -ERANGE;
}

static u16 *brcmf_s2mpu_ref(dma_addr_t addr)
{
	if (addr >= EXYNOS_S2MPU_LOW_RAM_BASE && addr < EXYNOS_S2MPU_LOW_RAM_END)
		return &brcmf_s2mpu_low_refs[(addr - EXYNOS_S2MPU_LOW_RAM_BASE) /
					     EXYNOS_S2MPU_GRANULE];

	return &brcmf_s2mpu_high_refs[(addr - EXYNOS_S2MPU_HIGH_RAM_BASE) /
				      EXYNOS_S2MPU_GRANULE];
}

static int brcmf_s2mpu_grant(struct device *dev, dma_addr_t dma_addr,
			     size_t size)
{
	dma_addr_t first;
	dma_addr_t last;
	dma_addr_t addr;
	unsigned long flags;
	unsigned long hvc_ret;
	u16 *ref;
	int ret;

	ret = brcmf_s2mpu_bounds(dma_addr, size, &first, &last);
	if (ret) {
		dev_err(dev, "S2MPU cannot cover DMA %pad+%zu: %d\n",
			&dma_addr, size, ret);
		return ret;
	}

	spin_lock_irqsave(&brcmf_s2mpu_lock, flags);
	for (addr = first; addr < last; addr += EXYNOS_S2MPU_GRANULE) {
		ref = brcmf_s2mpu_ref(addr);
		if (*ref == U16_MAX) {
			ret = -EOVERFLOW;
			goto rollback;
		}
		if (!*ref) {
			hvc_ret = brcmf_s2mpu_hvc(addr,
						  EXYNOS_S2MPU_READ_WRITE);
			if (hvc_ret) {
				dev_err(dev,
					"S2MPU grant failed for %pad (PCIE_GEN2 idx %lu): 0x%lx\n",
					&addr, EXYNOS_S2MPU_PCIE_GEN2_IDX,
					hvc_ret);
				ret = -EIO;
				goto rollback;
			}
		}
		(*ref)++;
	}
	spin_unlock_irqrestore(&brcmf_s2mpu_lock, flags);

	pr_info_once("brcmfmac: Exynos2100 PCIE_GEN2 S2MPU DMA grants enabled\n");
	return 0;

rollback:
	while (addr > first) {
		addr -= EXYNOS_S2MPU_GRANULE;
		ref = brcmf_s2mpu_ref(addr);
		(*ref)--;
		if (!*ref)
			brcmf_s2mpu_hvc(addr, EXYNOS_S2MPU_NO_ACCESS);
	}
	spin_unlock_irqrestore(&brcmf_s2mpu_lock, flags);
	return ret;
}

static void brcmf_s2mpu_revoke(struct device *dev, dma_addr_t dma_addr,
			       size_t size)
{
	dma_addr_t first;
	dma_addr_t last;
	dma_addr_t addr;
	unsigned long flags;
	unsigned long hvc_ret;
	u16 *ref;
	int ret;

	ret = brcmf_s2mpu_bounds(dma_addr, size, &first, &last);
	if (ret) {
		dev_err(dev, "S2MPU cannot revoke DMA %pad+%zu: %d\n",
			&dma_addr, size, ret);
		return;
	}

	spin_lock_irqsave(&brcmf_s2mpu_lock, flags);
	for (addr = first; addr < last; addr += EXYNOS_S2MPU_GRANULE) {
		ref = brcmf_s2mpu_ref(addr);
		if (!*ref) {
			dev_warn(dev, "unbalanced S2MPU revoke for %pad\n",
				 &addr);
			continue;
		}

		(*ref)--;
		if (!*ref) {
			hvc_ret = brcmf_s2mpu_hvc(addr,
						  EXYNOS_S2MPU_NO_ACCESS);
			if (hvc_ret) {
				dev_err(dev,
					"S2MPU revoke failed for %pad: 0x%lx\n",
					&addr, hvc_ret);
				(*ref)++;
			}
		}
	}
	spin_unlock_irqrestore(&brcmf_s2mpu_lock, flags);
}

void *brcmf_dma_alloc_coherent(struct device *dev, size_t size,
			       dma_addr_t *dma_handle, gfp_t gfp)
{
	void *cpu_addr;

	cpu_addr = dma_alloc_attrs(dev, size, dma_handle, gfp, 0);
	if (!cpu_addr || !brcmf_s2mpu_required(dev))
		return cpu_addr;

	if (brcmf_s2mpu_grant(dev, *dma_handle, size)) {
		dma_free_attrs(dev, size, cpu_addr, *dma_handle, 0);
		return NULL;
	}

	return cpu_addr;
}

void brcmf_dma_free_coherent(struct device *dev, size_t size,
			     void *cpu_addr, dma_addr_t dma_handle)
{
	if (brcmf_s2mpu_required(dev))
		brcmf_s2mpu_revoke(dev, dma_handle, size);
	dma_free_attrs(dev, size, cpu_addr, dma_handle, 0);
}

dma_addr_t brcmf_dma_map_single(struct device *dev, void *cpu_addr,
				size_t size,
				enum dma_data_direction direction)
{
	dma_addr_t dma_addr;

	dma_addr = dma_map_single_attrs(dev, cpu_addr, size, direction, 0);
	if (dma_mapping_error(dev, dma_addr) || !brcmf_s2mpu_required(dev))
		return dma_addr;

	if (brcmf_s2mpu_grant(dev, dma_addr, size)) {
		dma_unmap_single_attrs(dev, dma_addr, size, direction, 0);
		return DMA_MAPPING_ERROR;
	}

	return dma_addr;
}

void brcmf_dma_unmap_single(struct device *dev, dma_addr_t dma_addr,
			    size_t size,
			    enum dma_data_direction direction)
{
	if (brcmf_s2mpu_required(dev))
		brcmf_s2mpu_revoke(dev, dma_addr, size);
	dma_unmap_single_attrs(dev, dma_addr, size, direction, 0);
}
