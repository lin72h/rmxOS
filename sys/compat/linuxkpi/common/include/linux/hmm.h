/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 Defenso
 */

#ifndef _LINUXKPI_LINUX_HMM_H_
#define	_LINUXKPI_LINUX_HMM_H_

#include <linux/kernel.h>
#include <linux/mm.h>
#include <linux/mmu_notifier.h>

/*
 * Provides the <linux/hmm.h> mirror-side API on FreeBSD.
 * hmm_range_fault() resolves the pages backing a user virtual address range;
 * see <linux/mmu_notifier.h> for FreeBSD semantics (pages remain held until
 * the associated interval notifier is invalidated or removed).
 */
enum hmm_pfn_flags {
	/* Output fields and flags. */
	HMM_PFN_VALID = 1UL << (BITS_PER_LONG - 1),
	HMM_PFN_WRITE = 1UL << (BITS_PER_LONG - 2),
	HMM_PFN_ERROR = 1UL << (BITS_PER_LONG - 3),
	HMM_PFN_ORDER_SHIFT = (BITS_PER_LONG - 8),

	/* Input flags. */
	HMM_PFN_REQ_FAULT = HMM_PFN_VALID,
	HMM_PFN_REQ_WRITE = HMM_PFN_WRITE,

	HMM_PFN_FLAGS = 0xFFUL << HMM_PFN_ORDER_SHIFT,
};

static inline struct page *
hmm_pfn_to_page(unsigned long hmm_pfn)
{
	return (pfn_to_page(hmm_pfn & ~HMM_PFN_FLAGS));
}

static inline unsigned int
hmm_pfn_to_map_order(unsigned long hmm_pfn)
{
	return ((hmm_pfn >> HMM_PFN_ORDER_SHIFT) & 0x1F);
}

struct hmm_range {
	struct mmu_interval_notifier *notifier;
	unsigned long notifier_seq;
	unsigned long start;
	unsigned long end;
	unsigned long *hmm_pfns;
	unsigned long default_flags;
	unsigned long pfn_flags_mask;
	void *dev_private_owner;
};

int hmm_range_fault(struct hmm_range *range);

#define	HMM_RANGE_DEFAULT_TIMEOUT	1000

#endif /* _LINUXKPI_LINUX_HMM_H_ */
