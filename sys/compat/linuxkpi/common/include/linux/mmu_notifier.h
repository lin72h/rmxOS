/*-
 * Copyright (c) 2017 Mark Johnston <markj@FreeBSD.org>
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice unmodified, this list of conditions, and the following
 *    disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
 * IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
 * OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
 * IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT, INDIRECT,
 * INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT
 * NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 * DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 * THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF
 * THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#ifndef _LINUXKPI_LINUX_MMU_NOTIFIER_H_
#define	_LINUXKPI_LINUX_MMU_NOTIFIER_H_

#include <sys/types.h>
#include <sys/time.h>

#include <linux/compiler.h>
#include <linux/list.h>
#include <linux/types.h>

struct mm_struct;

struct mmu_notifier {
};

/*
 * Provides the <linux/mmu_notifier.h> MMU interval notifier API on FreeBSD.
 *
 * FreeBSD has no VM hook for per-mapping address-space changes (munmap(),
 * mprotect(), copy-on-write, page reclaim).  The only invalidation delivered
 * is MMU_NOTIFY_RELEASE over [0, ULONG_MAX) when the owning process's address
 * space exits or is replaced by exec (last mm reference).  To remain safe,
 * hmm_range_fault() holds the returned pages until the notifier is invalidated
 * or removed: a device may continue observing the previous pages after an
 * munmap(), but never memory that has been freed and reused.
 */
enum mmu_notifier_event {
	MMU_NOTIFY_UNMAP = 0,
	MMU_NOTIFY_CLEAR,
	MMU_NOTIFY_PROTECTION_VMA,
	MMU_NOTIFY_PROTECTION_PAGE,
	MMU_NOTIFY_SOFT_DIRTY,
	MMU_NOTIFY_RELEASE,
	MMU_NOTIFY_MIGRATE,
	MMU_NOTIFY_EXCLUSIVE,
};

#define	MMU_NOTIFIER_RANGE_BLOCKABLE	(1 << 0)

struct mmu_notifier_range {
	struct mm_struct *mm;
	unsigned long start;
	unsigned long end;
	unsigned flags;
	enum mmu_notifier_event event;
	void *owner;
};

struct mmu_interval_notifier;

struct mmu_interval_notifier_ops {
	bool (*invalidate)(struct mmu_interval_notifier *interval_sub,
	    const struct mmu_notifier_range *range, unsigned long cur_seq);
};

struct mmu_interval_notifier {
	const struct mmu_interval_notifier_ops *ops;
	struct mm_struct *mm;
	unsigned long invalidate_seq;
	/* LinuxKPI private. */
	unsigned long lkpi_start;
	unsigned long lkpi_last;
	struct list_head lkpi_entry;	/* all notifiers */
	struct list_head lkpi_holds;	/* pages held by hmm_range_fault() */
	/* The process that inserted it; vmspace for identity only. */
	void *lkpi_vmspace;		/* NULL once released or removed */
	pid_t lkpi_pid;
	struct timeval lkpi_pstart;
	int lkpi_busy;			/* invalidate() running */
};

static inline bool
mmu_notifier_range_blockable(const struct mmu_notifier_range *range)
{
	return ((range->flags & MMU_NOTIFIER_RANGE_BLOCKABLE) != 0);
}

int mmu_interval_notifier_insert(struct mmu_interval_notifier *interval_sub,
    struct mm_struct *mm, unsigned long start, unsigned long length,
    const struct mmu_interval_notifier_ops *ops);
void mmu_interval_notifier_remove(struct mmu_interval_notifier *interval_sub);
unsigned long mmu_interval_read_begin(
    struct mmu_interval_notifier *interval_sub);

/* Under the lock that also serializes mmu_interval_read_retry(). */
static inline void
mmu_interval_set_seq(struct mmu_interval_notifier *interval_sub,
    unsigned long cur_seq)
{
	WRITE_ONCE(interval_sub->invalidate_seq, cur_seq);
}

static inline bool
mmu_interval_read_retry(struct mmu_interval_notifier *interval_sub,
    unsigned long seq)
{
	return (interval_sub->invalidate_seq != seq);
}

static inline bool
mmu_interval_check_retry(struct mmu_interval_notifier *interval_sub,
    unsigned long seq)
{
	return (READ_ONCE(interval_sub->invalidate_seq) != seq);
}

#endif /* _LINUXKPI_LINUX_MMU_NOTIFIER_H_ */
