/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 Defenso
 */

/*
 * MMU interval notifiers and hmm_range_fault() (Linux mm/mmu_notifier.c,
 * mm/hmm.c), for drivers that let a device access user memory (drm/xe and
 * amdgpu userptr). See <linux/mmu_notifier.h>: the only invalidation is
 * MMU_NOTIFY_RELEASE when the address space of the inserting process goes
 * away (process_exit and process_exec event handlers), and the pages given
 * by hmm_range_fault() stay held until then or until the notifier is
 * removed.
 *
 * Sequence numbers follow Linux: invalidate() gets an odd cur_seq and
 * stores it with mmu_interval_set_seq(); mmu_interval_read_begin() waits
 * for a running invalidate() of the notifier and returns the stored value.
 */

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/eventhandler.h>
#include <sys/kernel.h>
#include <sys/lock.h>
#include <sys/malloc.h>
#include <sys/mutex.h>
#include <sys/proc.h>
#include <sys/resourcevar.h>
#include <sys/sysctl.h>

#include <vm/vm.h>
#include <vm/pmap.h>
#include <vm/vm_extern.h>
#include <vm/vm_map.h>
#include <vm/vm_page.h>

#include <linux/hmm.h>
#include <linux/mm.h>
#include <linux/mmu_notifier.h>
#include <linux/sched.h>

static MALLOC_DEFINE(M_LKPI_HMM, "lkpi_hmm", "LinuxKPI hmm_range_fault holds");

/* Pages held by one hmm_range_fault(). */
struct lkpi_hmm_hold {
	struct list_head	entry;
	int			npages;
	bool			write;
	vm_page_t		ma[];
};

static struct mtx lkpi_mn_mtx;
MTX_SYSINIT(lkpi_mn_mtx, &lkpi_mn_mtx, "lkpi mmu notifiers", MTX_DEF);
static LIST_HEAD(lkpi_mn_list);		/* under lkpi_mn_mtx */
static unsigned long lkpi_mn_seq = 2;	/* even; odd during invalidations */
static u_long lkpi_hmm_held;		/* pages held, atomic */
static eventhandler_tag lkpi_mn_exit_tag, lkpi_mn_exec_tag;

SYSCTL_DECL(_compat_linuxkpi);
SYSCTL_ULONG(_compat_linuxkpi, OID_AUTO, hmm_held_pages, CTLFLAG_RD,
    &lkpi_hmm_held, 0, "Pages held for devices by hmm_range_fault()");

/* Give back the pages held for a notifier. */
static void
lkpi_hmm_release_holds(struct mmu_interval_notifier *mni)
{
	struct lkpi_hmm_hold *h, *t;
	LIST_HEAD(holds);
	int i;

	mtx_lock(&lkpi_mn_mtx);
	list_splice_init(&mni->lkpi_holds, &holds);
	mtx_unlock(&lkpi_mn_mtx);
	list_for_each_entry_safe(h, t, &holds, entry) {
		/* A device may have written them by DMA. */
		if (h->write) {
			for (i = 0; i < h->npages; i++)
				vm_page_dirty(h->ma[i]);
		}
		vm_page_unhold_pages(h->ma, h->npages);
		atomic_subtract_long(&lkpi_hmm_held, h->npages);
		free(h, M_LKPI_HMM);
	}
}

int
mmu_interval_notifier_insert(struct mmu_interval_notifier *mni,
    struct mm_struct *mm, unsigned long start, unsigned long length,
    const struct mmu_interval_notifier_ops *ops)
{
	struct proc *p = curproc;

	if (length == 0 || start + (length - 1) < start)
		return (-EOVERFLOW);
	/*
	 * Linux accepts any mm. Here the notifier must know the process
	 * behind it, and an mm_struct does not lead to one: only the
	 * current address space can be watched, as all callers do.
	 */
	if (mm == NULL || mm != current->mm)
		return (-EINVAL);
	mni->ops = ops;
	mni->mm = mm;
	mmgrab(mm);
	mni->lkpi_start = start;
	mni->lkpi_last = start + (length - 1);
	INIT_LIST_HEAD(&mni->lkpi_holds);
	mni->lkpi_busy = 0;
	PROC_LOCK(p);
	mni->lkpi_pid = p->p_pid;
	mni->lkpi_pstart = p->p_stats->p_start;
	mni->lkpi_vmspace = p->p_vmspace;
	PROC_UNLOCK(p);
	mtx_lock(&lkpi_mn_mtx);
	/*
	 * Odd and different from any cur_seq to come, as Linux
	 * (__mmu_interval_notifier_insert(): invalidate_seq - 1).
	 */
	mni->invalidate_seq = lkpi_mn_seq - 1;
	list_add_tail(&mni->lkpi_entry, &lkpi_mn_list);
	mtx_unlock(&lkpi_mn_mtx);
	return (0);
}

void
mmu_interval_notifier_remove(struct mmu_interval_notifier *mni)
{
	/* As Linux: wait for a running invalidate() of this notifier. */
	mtx_lock(&lkpi_mn_mtx);
	while (mni->lkpi_busy != 0)
		msleep(&mni->lkpi_busy, &lkpi_mn_mtx, 0, "lkpimnr", 0);
	list_del(&mni->lkpi_entry);
	mni->lkpi_vmspace = NULL;
	mtx_unlock(&lkpi_mn_mtx);
	lkpi_hmm_release_holds(mni);
	mmdrop(mni->mm);
}

unsigned long
mmu_interval_read_begin(struct mmu_interval_notifier *mni)
{
	unsigned long seq;

	mtx_lock(&lkpi_mn_mtx);
	while (mni->lkpi_busy != 0)
		msleep(&mni->lkpi_busy, &lkpi_mn_mtx, 0, "lkpimnb", 0);
	seq = mni->invalidate_seq;
	mtx_unlock(&lkpi_mn_mtx);
	return (seq);
}

/*
 * The address space of p goes away: MMU_NOTIFY_RELEASE over [0, ULONG_MAX)
 * for each notifier it inserted (Linux mn_itree_release()), then its pages
 * are given back. Called before the vmspace is destroyed or replaced.
 */
static void
lkpi_mn_release(struct proc *p)
{
	struct mmu_interval_notifier *mni;
	struct mmu_notifier_range range;
	unsigned long cur_seq;

	if (list_empty_careful(&lkpi_mn_list))
		return;
	mtx_lock(&lkpi_mn_mtx);
	cur_seq = lkpi_mn_seq + 1;
	lkpi_mn_seq += 2;
	list_for_each_entry(mni, &lkpi_mn_list, lkpi_entry) {
		if (mni->lkpi_vmspace == NULL || mni->lkpi_pid != p->p_pid ||
		    mni->lkpi_vmspace != p->p_vmspace ||
		    !timevalcmp(&mni->lkpi_pstart, &p->p_stats->p_start, ==))
			continue;
		/* No new hold from now on; remove() waits for us. */
		mni->lkpi_vmspace = NULL;
		mni->lkpi_busy = 1;
		mtx_unlock(&lkpi_mn_mtx);
		range = (struct mmu_notifier_range) {
			.mm = mni->mm,
			.start = 0,
			.end = ULONG_MAX,
			.flags = MMU_NOTIFIER_RANGE_BLOCKABLE,
			.event = MMU_NOTIFY_RELEASE,
		};
		/* A blockable invalidate() cannot fail (Linux: WARN_ON). */
		WARN_ON(!mni->ops->invalidate(mni, &range, cur_seq));
		lkpi_hmm_release_holds(mni);
		mtx_lock(&lkpi_mn_mtx);
		/* Still listed: remove() waited for lkpi_busy. */
		mni->lkpi_busy = 0;
		wakeup(&mni->lkpi_busy);
	}
	mtx_unlock(&lkpi_mn_mtx);
}

static void
lkpi_mn_process_exit(void *arg __unused, struct proc *p)
{
	lkpi_mn_release(p);
}

static void
lkpi_mn_process_exec(void *arg __unused, struct proc *p,
    struct image_params *imgp __unused)
{
	lkpi_mn_release(p);
}

int
hmm_range_fault(struct hmm_range *range)
{
	struct mmu_interval_notifier *mni = range->notifier;
	struct lkpi_hmm_hold *h;
	struct vmspace *vm, *ident;
	struct timeval pstart;
	unsigned long i, npages;
	struct proc *p;
	vm_prot_t prot;
	pid_t pid;
	int count, error;

	/*
	 * Only what drivers use: fault every page in (HMM_PFN_REQ_FAULT),
	 * with the same flags for all (no per-page request).
	 */
	if ((range->default_flags & HMM_PFN_REQ_FAULT) == 0 ||
	    range->pfn_flags_mask != 0)
		return (-EINVAL);
	if (range->start >= range->end || !PAGE_ALIGNED(range->start) ||
	    !PAGE_ALIGNED(range->end))
		return (-EINVAL);
	npages = (range->end - range->start) >> PAGE_SHIFT;
	if (npages > INT_MAX)
		return (-EINVAL);
	if (mmu_interval_check_retry(mni, range->notifier_seq))
		return (-EBUSY);

	/* The address space of the process that inserted the notifier. */
	mtx_lock(&lkpi_mn_mtx);
	ident = mni->lkpi_vmspace;
	pid = mni->lkpi_pid;
	pstart = mni->lkpi_pstart;
	mtx_unlock(&lkpi_mn_mtx);
	if (ident == NULL)
		return (-EFAULT);
	vm = NULL;
	p = pfind(pid);
	if (p != NULL) {
		if ((p->p_flag & P_WEXIT) == 0 &&
		    timevalcmp(&p->p_stats->p_start, &pstart, ==) &&
		    p->p_vmspace == ident)
			vm = vmspace_acquire_ref(p);
		PROC_UNLOCK(p);
	}
	if (vm == NULL)
		return (-EFAULT);
	if (vm != ident) {
		vmspace_free(vm);
		return (-EFAULT);
	}

	prot = VM_PROT_READ;
	if ((range->default_flags & HMM_PFN_REQ_WRITE) != 0)
		prot |= VM_PROT_WRITE;
	h = malloc(sizeof(*h) + npages * sizeof(h->ma[0]), M_LKPI_HMM,
	    M_WAITOK);
	h->write = (prot & VM_PROT_WRITE) != 0;
	error = vm_fault_hold_pages(&vm->vm_map, range->start,
	    range->end - range->start, prot, h->ma, npages, &count);
	if (error != 0) {
		/* Linux: -EPERM for a write to a mapping without write. */
		error = -EFAULT;
		if ((prot & VM_PROT_WRITE) != 0) {
			vm_map_lock_read(&vm->vm_map);
			if (vm_map_check_protection(&vm->vm_map, range->start,
			    range->end, VM_PROT_READ))
				error = -EPERM;
			vm_map_unlock_read(&vm->vm_map);
		}
		vmspace_free(vm);
		free(h, M_LKPI_HMM);
		return (error);
	}
	vmspace_free(vm);
	h->npages = count;
	for (i = 0; i < npages; i++)
		range->hmm_pfns[i] = page_to_pfn(h->ma[i]) | HMM_PFN_VALID |
		    (h->write ? HMM_PFN_WRITE : 0);

	/* Hold them while the notifier may use them. */
	mtx_lock(&lkpi_mn_mtx);
	if (mni->lkpi_vmspace == NULL ||
	    mmu_interval_check_retry(mni, range->notifier_seq)) {
		mtx_unlock(&lkpi_mn_mtx);
		vm_page_unhold_pages(h->ma, h->npages);
		free(h, M_LKPI_HMM);
		return (-EBUSY);
	}
	list_add_tail(&h->entry, &mni->lkpi_holds);
	atomic_add_long(&lkpi_hmm_held, count);
	mtx_unlock(&lkpi_mn_mtx);
	return (0);
}

static void
lkpi_mn_init(void *arg __unused)
{
	lkpi_mn_exit_tag = EVENTHANDLER_REGISTER(process_exit,
	    lkpi_mn_process_exit, NULL, EVENTHANDLER_PRI_ANY);
	lkpi_mn_exec_tag = EVENTHANDLER_REGISTER(process_exec,
	    lkpi_mn_process_exec, NULL, EVENTHANDLER_PRI_ANY);
}
SYSINIT(lkpi_mn, SI_SUB_DRIVERS, SI_ORDER_SECOND, lkpi_mn_init, NULL);

static void
lkpi_mn_uninit(void *arg __unused)
{
	EVENTHANDLER_DEREGISTER(process_exit, lkpi_mn_exit_tag);
	EVENTHANDLER_DEREGISTER(process_exec, lkpi_mn_exec_tag);
}
SYSUNINIT(lkpi_mn, SI_SUB_DRIVERS, SI_ORDER_SECOND, lkpi_mn_uninit, NULL);
