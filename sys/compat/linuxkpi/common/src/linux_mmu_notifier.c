/*-
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 The FreeBSD Foundation
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
 * OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 * HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
 * LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
 * OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */

/*
 * MMU notifiers and HMM for LinuxKPI, built on vm_map notifiers.
 *
 * The notifier state of an mm_struct, struct mmu_notifier_subscriptions,
 * is allocated on first use and bound to the vmspace of the subscribing
 * process by registering a vm_map notifier on its map.  The binding holds
 * a reference on the mm_struct and lasts until the address space is torn
 * down: when the last reference to the vmspace is dropped (exit(2), or an
 * exec(2) that replaces the vmspace), or when exec(2) keeps the vmspace
 * for the new image (exec_new_vmspace() calls vm_map_notify_release()
 * before it removes the old mappings).  The release callback then
 * invalidates all interval notifiers with MMU_NOTIFY_RELEASE, runs the
 * release() methods of the classic notifiers, and drops the reference,
 * as Linux does when exec(2) or exit(2) puts the old mm.  The state is
 * never bound again: after exec(2) the process gets a new mm_struct
 * (linuxkpi_process_exec() drops the exec'ing thread's task and retires
 * the old mm, so that no thread that allocates a task later is given it,
 * see find_other_mm()), and lkpi_mn_subscribe() refuses subscriptions that
 * were released.  The old mm lives only as long as its notifiers, and the
 * other threads of the old image until they exit, hold it.
 *
 * Invalidations follow the sequence scheme of Linux mm/mmu_notifier.c:
 * invalidate_seq is odd while at least one invalidation is active.  While
 * any invalidation is active the interval tree and the list of classic
 * notifiers are not modified, so that they can be walked without holding
 * the subscription lock while calling methods that sleep; insertions and
 * removals are deferred until the last active invalidation ends, at which
 * point invalidate_seq becomes even again and waiters are woken up.
 *
 * A release walk ends its interval invalidation before it calls the
 * release() methods of the classic notifiers, as Linux
 * __mmu_notifier_release() does: a release() may wait for a thread that
 * is in mmu_interval_read_begin().  The list of classic notifiers then
 * stays unmodified, as while an invalidation is active, until the walk
 * ends (releasing).
 *
 * Locking: (l) subscription lock.  (a) Only modified with the subscription
 * lock held and no invalidation active; the classic list also not while a
 * release walk calls release() methods.  (r) Written with the subscription
 * lock held, read without it.
 *
 * Lock order: the subscription lock ("lkpimmu") is a leaf among sleep
 * locks.  No other sleep lock is taken while it is held: pages held for
 * devices are given back after it is dropped (lkpi_mni_hold_put() takes the
 * VM object lock), and lkpi_mn_subscribe() evaluates current, which may
 * allocate a task and take the process lock, before it takes it.  Nor is it
 * taken under the process lock: linux_mmu_notifier_released(), which
 * find_other_mm() calls with that lock held, reads without it.  Otherwise
 * WITNESS sees the cycle process lock -> lkpimmu -> vm object -> process
 * lock, whose last edge is vm_object_coalesce() charging swap with racct
 * enabled (swap_reserve_by_cred()).
 */

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/kernel.h>
#include <sys/lock.h>
#include <sys/malloc.h>
#include <sys/mutex.h>
#include <sys/proc.h>
#include <sys/refcount.h>
#include <sys/rwlock.h>
#include <sys/sysctl.h>

#include <vm/vm.h>
#include <vm/pmap.h>
#include <vm/vm_extern.h>
#include <vm/vm_map.h>
#include <vm/vm_object.h>
#include <vm/vm_page.h>

#include <linux/hmm.h>
#include <linux/mm.h>
#include <linux/mmu_notifier.h>
#include <linux/rcupdate.h>
#include <linux/sched.h>

#define	LKPI_MNI_DEFER_NONE	0
#define	LKPI_MNI_DEFER_INSERT	1
#define	LKPI_MNI_DEFER_REMOVE	2

/*
 * A thread running methods of the notifiers of an mm, from the start to
 * the end of one walk.  Kept with INVARIANTS only, to catch
 * mmu_notifier_unregister() called from such a method.
 */
struct lkpi_mn_walker {
	SLIST_ENTRY(lkpi_mn_walker) link;
	struct thread		*td;
};

struct mmu_notifier_subscriptions {
	struct mtx		lock;
	struct mm_struct	*mm;		/* (c) */
	struct vm_map_notifier	vmn;
	struct vmspace		*vm;		/* (l) bound vmspace */
	bool			binding;	/* (l) */
	uint8_t			released;	/* (r) never bound again */
	bool			releasing;	/* (l) release() methods running */
	u_int			active;		/* (l) active invalidations */
	unsigned long		invalidate_seq;	/* (l) odd while active */
	struct rb_root_cached	itree;		/* (a) interval notifiers */
	struct hlist_head	deferred;	/* (l) deferred itree changes */
	struct hlist_head	list;		/* (a) classic notifiers */
	struct hlist_head	pending;	/* (l) classic, unlisted */
	SLIST_HEAD(, lkpi_mn_walker) walkers;	/* (l) INVARIANTS only */
};

static MALLOC_DEFINE(M_LKPI_MMU, "lkpimmu", "LinuxKPI MMU notifiers");

/* A page wired by hmm_range_fault() for a device. */
struct lkpi_mni_hold {
	vm_page_t		m;
	bool			write;	/* the device may write it */
};

/*
 * Pages that hmm_range_fault() holds for devices: published in an interval
 * notifier's lkpi_held[] and not yet given back.  The same count that
 * linux_hmm.c, the provider this file replaces, reported.
 */
static u_long lkpi_hmm_held;		/* atomic */
SYSCTL_DECL(_compat_linuxkpi);
SYSCTL_ULONG(_compat_linuxkpi, OID_AUTO, hmm_held_pages, CTLFLAG_RD,
    &lkpi_hmm_held, 0, "Pages held for devices by hmm_range_fault()");

static void lkpi_mn_vm_invalidate_start(struct vm_map_notifier *, vm_map_t,
    vm_offset_t, vm_offset_t, enum vm_map_notify_event);
static void lkpi_mn_vm_invalidate_end(struct vm_map_notifier *, vm_map_t,
    vm_offset_t, vm_offset_t, enum vm_map_notify_event);
static void lkpi_mn_vm_release(struct vm_map_notifier *, vm_map_t);

static const struct vm_map_notifier_ops lkpi_mn_vm_ops = {
	.invalidate_start = lkpi_mn_vm_invalidate_start,
	.invalidate_end = lkpi_mn_vm_invalidate_end,
	.release = lkpi_mn_vm_release,
};

static struct mmu_notifier_subscriptions *
lkpi_mn_subscriptions(struct mm_struct *mm)
{
	struct mmu_notifier_subscriptions *subs;

	subs = (void *)atomic_load_acq_ptr(
	    (volatile uintptr_t *)&mm->notifier_subscriptions);
	KASSERT(subs != NULL, ("%s: mm %p has no subscriptions", __func__,
	    mm));
	return (subs);
}

/*
 * Return the subscriptions of mm, allocating them if needed, and make sure
 * that they are bound to a vmspace.  Binding is only possible from a thread
 * of the process that owns mm.
 */
static int
lkpi_mn_subscribe(struct mm_struct *mm,
    struct mmu_notifier_subscriptions **subsp)
{
	struct mmu_notifier_subscriptions *subs;
	struct task_struct *task;
	struct vmspace *vm;
	struct proc *p;

	subs = (void *)atomic_load_acq_ptr(
	    (volatile uintptr_t *)&mm->notifier_subscriptions);
	if (subs == NULL) {
		subs = malloc(sizeof(*subs), M_LKPI_MMU, M_WAITOK | M_ZERO);
		mtx_init(&subs->lock, "lkpimmu", NULL, MTX_DEF);
		subs->mm = mm;
		subs->vmn.ops = &lkpi_mn_vm_ops;
		subs->itree = RB_ROOT_CACHED;
		INIT_HLIST_HEAD(&subs->deferred);
		INIT_HLIST_HEAD(&subs->list);
		INIT_HLIST_HEAD(&subs->pending);
		SLIST_INIT(&subs->walkers);
		if (atomic_cmpset_rel_ptr(
		    (volatile uintptr_t *)&mm->notifier_subscriptions,
		    (uintptr_t)NULL, (uintptr_t)subs) == 0) {
			mtx_destroy(&subs->lock);
			free(subs, M_LKPI_MMU);
			subs = lkpi_mn_subscriptions(mm);
		}
	}

	/*
	 * Before the subscription lock: for a thread without a task, current
	 * allocates one (M_WAITOK) and takes the process lock.
	 */
	task = current;
	p = curproc;
	mtx_lock(&subs->lock);
	while (subs->binding)
		mtx_sleep(&subs->binding, &subs->lock, 0, "lkpimnb", 0);
	if (subs->vm != NULL) {
		mtx_unlock(&subs->lock);
		*subsp = subs;
		return (0);
	}
	if (subs->released) {
		/* The address space of mm was torn down. */
		mtx_unlock(&subs->lock);
		return (-EINVAL);
	}
	if (task->mm != mm || (p->p_flag & P_SYSTEM) != 0) {
		mtx_unlock(&subs->lock);
		return (-EINVAL);
	}
	subs->binding = true;
	mtx_unlock(&subs->lock);

	/* The process cannot drop its own vmspace reference under us. */
	vm = p->p_vmspace;
	mmgrab(mm);
	vm_map_notifier_register(&vm->vm_map, &subs->vmn);

	mtx_lock(&subs->lock);
	subs->vm = vm;
	subs->binding = false;
	wakeup(&subs->binding);
	mtx_unlock(&subs->lock);
	*subsp = subs;
	return (0);
}

/*
 * Return a reference on the vmspace of mm, or NULL if there is none: mm
 * belongs to the calling process, or is bound to a vmspace by MMU notifier
 * subscriptions.
 */
struct vmspace *
linux_mm_vmspace_acquire(struct mm_struct *mm)
{
	struct mmu_notifier_subscriptions *subs;
	struct vmspace *vm;
	struct proc *p;

	p = curproc;
	if (current->mm == mm && (p->p_flag & P_SYSTEM) == 0)
		return (vmspace_acquire_ref(p));
	subs = (void *)atomic_load_acq_ptr(
	    (volatile uintptr_t *)&mm->notifier_subscriptions);
	if (subs == NULL)
		return (NULL);
	mtx_lock(&subs->lock);
	vm = subs->vm;
	if (vm != NULL && !refcount_acquire_if_not_zero(&vm->vm_refcnt))
		vm = NULL;
	mtx_unlock(&subs->lock);
	return (vm);
}

/*
 * Whether the address space of mm was torn down (its subscriptions were
 * released at exit or exec), for an mm that has subscriptions.  Without the
 * subscription lock: find_other_mm() calls this with the process lock held
 * (see the lock order at the top of this file).  released only goes from 0
 * to 1, and the subscriptions live as long as mm.
 */
bool
linux_mmu_notifier_released(struct mm_struct *mm)
{
	struct mmu_notifier_subscriptions *subs;

	subs = (void *)atomic_load_acq_ptr(
	    (volatile uintptr_t *)&mm->notifier_subscriptions);
	if (subs == NULL)
		return (false);
	return (atomic_load_acq_8(&subs->released) != 0);
}

/* Called from linux_mm_dtor() when the last reference to mm is dropped. */
void
linux_mmu_notifier_subscriptions_destroy(struct mm_struct *mm)
{
	struct mmu_notifier_subscriptions *subs;

	subs = mm->notifier_subscriptions;
	if (subs == NULL)
		return;
	KASSERT(subs->vm == NULL && !subs->binding && subs->active == 0 &&
	    !subs->releasing,
	    ("%s: subscriptions %p of mm %p in use", __func__, subs, mm));
	KASSERT(RB_EMPTY_ROOT(&subs->itree.rb_root) &&
	    hlist_empty(&subs->deferred) && hlist_empty(&subs->list) &&
	    hlist_empty(&subs->pending) && SLIST_EMPTY(&subs->walkers),
	    ("%s: subscriptions %p of mm %p not empty", __func__, subs, mm));
	mtx_destroy(&subs->lock);
	free(subs, M_LKPI_MMU);
	mm->notifier_subscriptions = NULL;
}

/*
 * Give back a page that hmm_range_fault() wired for a device.
 *
 * A page the device may have written (held with HMM_PFN_WRITE) is marked
 * dirty by lkpi_page_dirty_held() before vm_page_unwire(); that function
 * states the rule.  Every path that unwires a hold comes through here:
 * lkpi_mni_unhold() for invalidations, mmu_interval_notifier_remove(), and
 * the cleanup of hmm_range_fault().  It takes the VM object lock, so it is
 * called without the subscription lock: the holds are taken out of
 * lkpi_held[] under the lock and put after it is dropped.
 */
static void
lkpi_mni_hold_put(struct lkpi_mni_hold *h)
{
	if (h->write)
		lkpi_page_dirty_held(h->m);
	vm_page_unwire(h->m, PQ_ACTIVE);
	h->m = NULL;
}

/* Holds taken out of lkpi_held[] per subscription lock hold. */
#define	LKPI_MNI_UNHOLD_BATCH	16

/*
 * Drop the pages held by hmm_range_fault() for [start, end) of mni, for an
 * invalidation of that range.  Called without the subscription lock; takes
 * the holds out in batches under it and puts them after each unlock.
 * lkpi_held[] stays: mmu_interval_notifier_remove() waits for the end of
 * the invalidation, and hmm_range_fault() publishes no hold in the range,
 * whose sequence invalidate() changed.
 */
static void
lkpi_mni_unhold(struct mmu_notifier_subscriptions *subs,
    struct mmu_interval_notifier *mni, unsigned long start, unsigned long end)
{
	struct lkpi_mni_hold batch[LKPI_MNI_UNHOLD_BATCH];
	unsigned long base, i, first, last;
	u_int j, n;

	mtx_lock(&subs->lock);
	if (mni->lkpi_held == NULL) {
		mtx_unlock(&subs->lock);
		return;
	}
	base = trunc_page(mni->interval_tree.start);
	first = atop(trunc_page(MAX(start, mni->interval_tree.start)) - base);
	last = atop(MIN(end - 1, mni->interval_tree.last) - base);
	for (i = first;;) {
		MPASS(mni->lkpi_held != NULL);
		for (n = 0; i <= last && n < nitems(batch); i++) {
			if (mni->lkpi_held[i].m != NULL) {
				batch[n++] = mni->lkpi_held[i];
				mni->lkpi_held[i].m = NULL;
			}
		}
		mtx_unlock(&subs->lock);
		for (j = 0; j < n; j++)
			lkpi_mni_hold_put(&batch[j]);
		if (n != 0)
			atomic_subtract_long(&lkpi_hmm_held, n);
		if (i > last)
			return;
		mtx_lock(&subs->lock);
	}
}

static unsigned long
lkpi_mn_invalidate_begin(struct mmu_notifier_subscriptions *subs)
{
	unsigned long seq;

	mtx_lock(&subs->lock);
	if (subs->active++ == 0)
		subs->invalidate_seq++;
	seq = subs->invalidate_seq;
	mtx_unlock(&subs->lock);
	MPASS((seq & 1) != 0);
	return (seq);
}

static void
lkpi_mn_walk_enter(struct mmu_notifier_subscriptions *subs __unused,
    struct lkpi_mn_walker *w __unused)
{
#ifdef INVARIANTS
	w->td = curthread;
	mtx_lock(&subs->lock);
	SLIST_INSERT_HEAD(&subs->walkers, w, link);
	mtx_unlock(&subs->lock);
#endif
}

static void
lkpi_mn_walk_exit(struct mmu_notifier_subscriptions *subs __unused,
    struct lkpi_mn_walker *w __unused)
{
#ifdef INVARIANTS
	mtx_lock(&subs->lock);
	SLIST_REMOVE(&subs->walkers, w, lkpi_mn_walker, link);
	mtx_unlock(&subs->lock);
#endif
}

#ifdef INVARIANTS
/* Whether the calling thread is running methods of the notifiers of subs. */
static bool
lkpi_mn_walking(struct mmu_notifier_subscriptions *subs)
{
	struct lkpi_mn_walker *w;

	mtx_assert(&subs->lock, MA_OWNED);
	SLIST_FOREACH(w, &subs->walkers, link) {
		if (w->td == curthread)
			return (true);
	}
	return (false);
}
#endif

static void
lkpi_mn_free_rcu(struct rcu_head *rcu)
{
	struct mmu_notifier *mn;
	struct mm_struct *mm;

	mn = container_of(rcu, struct mmu_notifier, rcu);
	mm = mn->mm;
	mn->ops->free_notifier(mn);
	mmdrop(mm);
}

/* Whether the list of classic notifiers may change now. */
static bool
lkpi_mn_list_busy(struct mmu_notifier_subscriptions *subs)
{
	mtx_assert(&subs->lock, MA_OWNED);
	return (subs->active > 0 || subs->releasing);
}

/*
 * Apply the deferred changes to the list of classic notifiers: remove the
 * ones that were put (or all of them, once the address space is released)
 * onto freelist, and list the pending ones.
 */
static void
lkpi_mn_settle_list(struct mmu_notifier_subscriptions *subs,
    struct hlist_head *freelist)
{
	struct mmu_notifier *mn;
	struct hlist_node *tmp;

	mtx_assert(&subs->lock, MA_OWNED);
	MPASS(!lkpi_mn_list_busy(subs));
	hlist_for_each_entry_safe(mn, tmp, &subs->list, hlist) {
		if (mn->users == 0 || subs->released) {
			hlist_del_init(&mn->hlist);
			if (mn->users == 0)
				hlist_add_head(&mn->hlist, freelist);
		}
	}
	hlist_for_each_entry_safe(mn, tmp, &subs->pending, hlist) {
		hlist_del(&mn->hlist);
		if (mn->users == 0)
			hlist_add_head(&mn->hlist, freelist);
		else
			hlist_add_head(&mn->hlist, &subs->list);
	}
}

static void
lkpi_mn_free_list(struct hlist_head *freelist)
{
	struct mmu_notifier *mn;
	struct hlist_node *tmp;

	hlist_for_each_entry_safe(mn, tmp, freelist, hlist) {
		hlist_del_init(&mn->hlist);
		call_rcu(&mn->rcu, lkpi_mn_free_rcu);
	}
}

/*
 * End an invalidation.  The last active one applies the deferred interval
 * tree changes and, unless a release walk is calling release() methods,
 * those of the classic list, and wakes up waiters.
 */
static void
lkpi_mn_invalidate_end(struct mmu_notifier_subscriptions *subs)
{
	HLIST_HEAD(freelist);
	struct mmu_interval_notifier *mni;
	struct hlist_node *tmp;

	mtx_lock(&subs->lock);
	KASSERT(subs->active > 0, ("%s: no active invalidation", __func__));
	if (--subs->active > 0) {
		mtx_unlock(&subs->lock);
		return;
	}
	hlist_for_each_entry_safe(mni, tmp, &subs->deferred, deferred_item) {
		if (mni->lkpi_deferred_op == LKPI_MNI_DEFER_INSERT)
			interval_tree_insert(&mni->interval_tree, &subs->itree);
		else
			interval_tree_remove(&mni->interval_tree, &subs->itree);
		mni->lkpi_deferred_op = LKPI_MNI_DEFER_NONE;
		hlist_del(&mni->deferred_item);
	}
	if (!subs->releasing)
		lkpi_mn_settle_list(subs, &freelist);
	subs->invalidate_seq++;
	wakeup(subs);
	mtx_unlock(&subs->lock);

	lkpi_mn_free_list(&freelist);
}

static void
lkpi_mn_invalidate_itree(struct mmu_notifier_subscriptions *subs,
    const struct mmu_notifier_range *range, unsigned long seq)
{
	struct interval_tree_node *node;
	struct mmu_interval_notifier *mni;
	bool ret;

	for (node = interval_tree_iter_first(&subs->itree, range->start,
	    range->end - 1); node != NULL;
	    node = interval_tree_iter_next(node, range->start,
	    range->end - 1)) {
		mni = container_of(node, struct mmu_interval_notifier,
		    interval_tree);
		ret = mni->ops->invalidate(mni, range, seq);
		/* Can only fail for non-blockable ranges. */
		WARN_ON_ONCE(!ret);
		lkpi_mni_unhold(subs, mni, range->start, range->end);
	}
}

static enum mmu_notifier_event
lkpi_mn_event(enum vm_map_notify_event event)
{
	switch (event) {
	case VM_MAP_NOTIFY_UNMAP:
		return (MMU_NOTIFY_UNMAP);
	case VM_MAP_NOTIFY_PROTECT:
		return (MMU_NOTIFY_PROTECTION_VMA);
	case VM_MAP_NOTIFY_CLEAR:
	default:
		return (MMU_NOTIFY_CLEAR);
	}
}

static void
lkpi_mn_vm_invalidate_start(struct vm_map_notifier *n, vm_map_t map __unused,
    vm_offset_t start, vm_offset_t end, enum vm_map_notify_event event)
{
	struct mmu_notifier_subscriptions *subs;
	struct mmu_notifier_range range;
	struct lkpi_mn_walker w;
	struct mmu_notifier *mn;
	unsigned long seq;
	int error;

	subs = __containerof(n, struct mmu_notifier_subscriptions, vmn);
	range = (struct mmu_notifier_range){
		.mm = subs->mm,
		.start = start,
		.end = end,
		.flags = MMU_NOTIFIER_RANGE_BLOCKABLE,
		.event = lkpi_mn_event(event),
	};
	seq = lkpi_mn_invalidate_begin(subs);
	lkpi_mn_walk_enter(subs, &w);
	hlist_for_each_entry(mn, &subs->list, hlist) {
		if (mn->ops->invalidate_range_start != NULL) {
			error = mn->ops->invalidate_range_start(mn, &range);
			/* Can only fail for non-blockable ranges. */
			WARN_ON_ONCE(error != 0);
		}
	}
	lkpi_mn_invalidate_itree(subs, &range, seq);
	lkpi_mn_walk_exit(subs, &w);
}

static void
lkpi_mn_vm_invalidate_end(struct vm_map_notifier *n, vm_map_t map __unused,
    vm_offset_t start, vm_offset_t end, enum vm_map_notify_event event)
{
	struct mmu_notifier_subscriptions *subs;
	struct mmu_notifier_range range;
	struct lkpi_mn_walker w;
	struct mmu_notifier *mn;

	subs = __containerof(n, struct mmu_notifier_subscriptions, vmn);
	range = (struct mmu_notifier_range){
		.mm = subs->mm,
		.start = start,
		.end = end,
		.flags = MMU_NOTIFIER_RANGE_BLOCKABLE,
		.event = lkpi_mn_event(event),
	};
	lkpi_mn_walk_enter(subs, &w);
	hlist_for_each_entry(mn, &subs->list, hlist) {
		if (mn->ops->invalidate_range_end != NULL)
			mn->ops->invalidate_range_end(mn, &range);
	}
	lkpi_mn_walk_exit(subs, &w);
	lkpi_mn_invalidate_end(subs);
}

/*
 * The address space is being torn down, like Linux exit_mmap(): at exit,
 * when the last reference to the vmspace goes, or at an exec(2) that
 * keeps the vmspace (see the top of this file).  Invalidate everything,
 * call the release() methods and unbind.
 */
static void
lkpi_mn_vm_release(struct vm_map_notifier *n, vm_map_t map __unused)
{
	HLIST_HEAD(freelist);
	struct mmu_notifier_subscriptions *subs;
	struct mmu_notifier_range range;
	struct lkpi_mn_walker w;
	struct mmu_notifier *mn;
	struct mm_struct *mm;
	unsigned long seq;

	subs = __containerof(n, struct mmu_notifier_subscriptions, vmn);
	mm = subs->mm;
	range = (struct mmu_notifier_range){
		.mm = mm,
		.start = 0,
		.end = ULONG_MAX,
		.flags = MMU_NOTIFIER_RANGE_BLOCKABLE,
		.event = MMU_NOTIFY_RELEASE,
	};
	mtx_lock(&subs->lock);
	subs->vm = NULL;
	atomic_store_rel_8(&subs->released, 1);
	mtx_unlock(&subs->lock);
	/*
	 * As in Linux __mmu_notifier_release(), the interval notifiers are
	 * invalidated before the classic notifiers are released, so that
	 * their owners still exist when the invalidate callbacks run, and
	 * that invalidation ends (mn_itree_release()) before any release()
	 * runs: a release() may wait for a thread in
	 * mmu_interval_read_begin(), which sleeps while it is active.
	 * releasing, set before the end, keeps the classic list as it is.
	 */
	seq = lkpi_mn_invalidate_begin(subs);
	lkpi_mn_walk_enter(subs, &w);
	lkpi_mn_invalidate_itree(subs, &range, seq);
	mtx_lock(&subs->lock);
	subs->releasing = true;
	mtx_unlock(&subs->lock);
	lkpi_mn_invalidate_end(subs);
	hlist_for_each_entry(mn, &subs->list, hlist) {
		if (mn->ops->release != NULL)
			mn->ops->release(mn, mm);
	}
	lkpi_mn_walk_exit(subs, &w);

	/* Unlist them all, unless an invalidation does it at its end. */
	mtx_lock(&subs->lock);
	subs->releasing = false;
	if (!lkpi_mn_list_busy(subs))
		lkpi_mn_settle_list(subs, &freelist);
	wakeup(subs);
	mtx_unlock(&subs->lock);
	lkpi_mn_free_list(&freelist);
	mmdrop(mm);
}

int
__mmu_notifier_register(struct mmu_notifier *mn, struct mm_struct *mm)
{
	struct mmu_notifier_subscriptions *subs;
	int error;

	error = lkpi_mn_subscribe(mm, &subs);
	if (error != 0)
		return (error);
	mn->mm = mm;
	mn->users = 1;
	mmgrab(mm);
	mtx_lock(&subs->lock);
	if (lkpi_mn_list_busy(subs))
		hlist_add_head(&mn->hlist, &subs->pending);
	else
		hlist_add_head(&mn->hlist, &subs->list);
	mtx_unlock(&subs->lock);
	return (0);
}

int
mmu_notifier_register(struct mmu_notifier *mn, struct mm_struct *mm)
{
	int error;

	down_write(&mm->mmap_sem);
	error = __mmu_notifier_register(mn, mm);
	up_write(&mm->mmap_sem);
	return (error);
}

/*
 * Unregister a notifier registered with mmu_notifier_register().  Like on
 * Linux, release() is called unless it already was, and only once: the
 * notifier is unlisted under the subscription lock before this function
 * calls release(), so a release of the address space that starts
 * meanwhile (lkpi_mn_vm_release(), at exit or exec) does not see it.  The
 * list cannot change while an invalidation or a release walks it, so
 * while one is active this waits for its end first; a release unlists the
 * notifier after calling release(), and then it is not called again.  Upon
 * return no methods of the notifier are running.
 *
 * Must not be called from a method of a notifier of the same mm: it would
 * wait for its own walk to end, as Linux would in synchronize_srcu().
 * With INVARIANTS that is asserted.
 */
void
mmu_notifier_unregister(struct mmu_notifier *mn, struct mm_struct *mm)
{
	struct mmu_notifier_subscriptions *subs;
	bool listed;

	subs = lkpi_mn_subscriptions(mm);
	mtx_lock(&subs->lock);
	KASSERT(!lkpi_mn_walking(subs),
	    ("%s: notifier %p of mm %p unregistered from a notifier method",
	    __func__, mn, mm));
	/* Woken by the last invalidate end and by the end of a release. */
	while (!hlist_unhashed(&mn->hlist) && lkpi_mn_list_busy(subs))
		mtx_sleep(subs, &subs->lock, 0, "lkpimnu", 0);
	listed = !hlist_unhashed(&mn->hlist);
	hlist_del_init(&mn->hlist);
	mtx_unlock(&subs->lock);
	if (listed && mn->ops->release != NULL)
		mn->ops->release(mn, mm);
	mmdrop(mm);
}

struct mmu_notifier *
mmu_notifier_get_locked(const struct mmu_notifier_ops *ops,
    struct mm_struct *mm)
{
	struct mmu_notifier_subscriptions *subs;
	struct mmu_notifier *mn;
	int error;

	error = lkpi_mn_subscribe(mm, &subs);
	if (error != 0)
		return (ERR_PTR(error));
	mtx_lock(&subs->lock);
	hlist_for_each_entry(mn, &subs->list, hlist) {
		if (mn->ops == ops && mn->users > 0)
			goto found;
	}
	hlist_for_each_entry(mn, &subs->pending, hlist) {
		if (mn->ops == ops && mn->users > 0)
			goto found;
	}
	mtx_unlock(&subs->lock);

	mn = ops->alloc_notifier(mm);
	if (IS_ERR(mn))
		return (mn);
	mn->ops = ops;
	error = __mmu_notifier_register(mn, mm);
	if (error != 0) {
		ops->free_notifier(mn);
		return (ERR_PTR(error));
	}
	return (mn);
found:
	mn->users++;
	mtx_unlock(&subs->lock);
	return (mn);
}

/*
 * Drop a reference obtained with mmu_notifier_get().  The last one removes
 * the notifier and frees it asynchronously with free_notifier(); this may
 * be called from the notifier's own methods, including release().
 */
void
mmu_notifier_put(struct mmu_notifier *mn)
{
	struct mmu_notifier_subscriptions *subs;

	subs = lkpi_mn_subscriptions(mn->mm);
	mtx_lock(&subs->lock);
	KASSERT(mn->users > 0, ("%s: notifier %p has no users", __func__, mn));
	if (--mn->users > 0) {
		mtx_unlock(&subs->lock);
		return;
	}
	if (!hlist_unhashed(&mn->hlist)) {
		if (lkpi_mn_list_busy(subs)) {
			/* The end of the walk will free it. */
			mtx_unlock(&subs->lock);
			return;
		}
		hlist_del_init(&mn->hlist);
	}
	mtx_unlock(&subs->lock);
	call_rcu(&mn->rcu, lkpi_mn_free_rcu);
}

/* Wait for all free_notifier() calls scheduled by mmu_notifier_put(). */
void
mmu_notifier_synchronize(void)
{
	rcu_barrier();
}

int
mmu_interval_notifier_insert(struct mmu_interval_notifier *mni,
    struct mm_struct *mm, unsigned long start, unsigned long length,
    const struct mmu_interval_notifier_ops *ops)
{
	struct mmu_notifier_subscriptions *subs;
	int error;

	if (length == 0 || start + length - 1 < start)
		return (-EOVERFLOW);
	error = lkpi_mn_subscribe(mm, &subs);
	if (error != 0)
		return (error);
	mni->interval_tree.start = start;
	mni->interval_tree.last = start + length - 1;
	mni->ops = ops;
	mni->mm = mm;
	mni->lkpi_held = NULL;
	mmgrab(mm);

	/*
	 * An insertion during an invalidation might overlap it, so make
	 * mmu_interval_read_begin() wait for the end of the invalidation.
	 */
	mtx_lock(&subs->lock);
	mni->invalidate_seq = subs->invalidate_seq;
	if (subs->active > 0) {
		mni->lkpi_deferred_op = LKPI_MNI_DEFER_INSERT;
		hlist_add_head(&mni->deferred_item, &subs->deferred);
	} else {
		mni->lkpi_deferred_op = LKPI_MNI_DEFER_NONE;
		interval_tree_insert(&mni->interval_tree, &subs->itree);
	}
	mtx_unlock(&subs->lock);
	return (0);
}

/* mmap_lock does not protect anything here; see mmu_notifier_get(). */
int
mmu_interval_notifier_insert_locked(struct mmu_interval_notifier *mni,
    struct mm_struct *mm, unsigned long start, unsigned long length,
    const struct mmu_interval_notifier_ops *ops)
{
	return (mmu_interval_notifier_insert(mni, mm, start, length, ops));
}

/*
 * Remove an interval notifier.  Upon return its invalidate() method is not
 * running and will not be called again.  Must not be called from
 * invalidate().
 */
void
mmu_interval_notifier_remove(struct mmu_interval_notifier *mni)
{
	struct mmu_notifier_subscriptions *subs;
	struct mm_struct *mm;
	struct lkpi_mni_hold *held;
	unsigned long i, n, nheld, seq;

	mm = mni->mm;
	subs = lkpi_mn_subscriptions(mm);
	mtx_lock(&subs->lock);
	if (mni->lkpi_deferred_op == LKPI_MNI_DEFER_INSERT) {
		hlist_del(&mni->deferred_item);
		mni->lkpi_deferred_op = LKPI_MNI_DEFER_NONE;
	} else if (subs->active > 0) {
		mni->lkpi_deferred_op = LKPI_MNI_DEFER_REMOVE;
		hlist_add_head(&mni->deferred_item, &subs->deferred);
		seq = subs->invalidate_seq;
		while (subs->invalidate_seq == seq)
			mtx_sleep(subs, &subs->lock, 0, "lkpimnr", 0);
	} else {
		interval_tree_remove(&mni->interval_tree, &subs->itree);
	}
	held = mni->lkpi_held;
	mni->lkpi_held = NULL;
	mtx_unlock(&subs->lock);

	/* Not under the subscription lock, see lkpi_mni_hold_put(). */
	if (held != NULL) {
		nheld = atop(trunc_page(mni->interval_tree.last) -
		    trunc_page(mni->interval_tree.start)) + 1;
		for (i = n = 0; i < nheld; i++) {
			if (held[i].m != NULL) {
				lkpi_mni_hold_put(&held[i]);
				n++;
			}
		}
		if (n != 0)
			atomic_subtract_long(&lkpi_hmm_held, n);
	}
	free(held, M_LKPI_MMU);
	mmdrop(mm);
}

/*
 * Begin a read side critical section: wait for an invalidation of mni in
 * progress to end and return the sequence to pass to
 * mmu_interval_read_retry().
 */
unsigned long
mmu_interval_read_begin(struct mmu_interval_notifier *mni)
{
	struct mmu_notifier_subscriptions *subs;
	unsigned long seq;

	subs = lkpi_mn_subscriptions(mni->mm);
	mtx_lock(&subs->lock);
	while (subs->active > 0 &&
	    READ_ONCE(mni->invalidate_seq) == subs->invalidate_seq)
		mtx_sleep(subs, &subs->lock, 0, "lkpimnrb", 0);
	seq = READ_ONCE(mni->invalidate_seq);
	mtx_unlock(&subs->lock);
	return (seq);
}

/*
 * Fault in and report the pages of [range->start, range->end), see Linux
 * mm/hmm.c.  The range must lie within range->notifier.  Returns -EBUSY if
 * the range was invalidated since range->notifier_seq was obtained, and
 * -EFAULT if a page cannot be faulted with the requested access.  The pages
 * stay wired until they are invalidated, faulted again, or the notifier is
 * removed (see linux/hmm.h).
 */
int
hmm_range_fault(struct hmm_range *range)
{
	struct mmu_notifier_subscriptions *subs;
	struct mmu_interval_notifier *mni;
	struct vmspace *vm;
	vm_map_t map;
	struct lkpi_mni_hold *held, *pages, t;
	vm_page_t m;
	vm_offset_t va;
	vm_prot_t prot;
	unsigned long base, flags, i, npages, nheld, off, req;
	int error;

	mni = range->notifier;
	if (range->start >= range->end || offset_in_page(range->start) != 0 ||
	    offset_in_page(range->end) != 0 ||
	    range->start < mni->interval_tree.start ||
	    range->end - 1 > mni->interval_tree.last)
		return (-EINVAL);
	subs = lkpi_mn_subscriptions(mni->mm);
	base = trunc_page(mni->interval_tree.start);
	nheld = atop(trunc_page(mni->interval_tree.last) - base) + 1;
	npages = atop(range->end - range->start);
	off = atop(range->start - base);
	pages = mallocarray(npages, sizeof(*pages), M_LKPI_MMU,
	    M_WAITOK | M_ZERO);
	held = NULL;

	mtx_lock(&subs->lock);
	vm = subs->vm;
	if (vm != NULL && !refcount_acquire_if_not_zero(&vm->vm_refcnt))
		vm = NULL;
	if (vm != NULL && mni->lkpi_held == NULL) {
		mtx_unlock(&subs->lock);
		held = mallocarray(nheld, sizeof(*held), M_LKPI_MMU,
		    M_WAITOK | M_ZERO);
	} else
		mtx_unlock(&subs->lock);
	if (vm == NULL) {
		error = -EFAULT;
		goto out;
	}

	map = &vm->vm_map;
	error = 0;
	for (i = 0; i < npages; i++) {
		if (mmu_interval_check_retry(mni, range->notifier_seq)) {
			error = -EBUSY;
			break;
		}
		va = range->start + ptoa(i);
		req = (range->hmm_pfns[i] & range->pfn_flags_mask) |
		    range->default_flags;
		if ((req & HMM_PFN_REQ_FAULT) != 0) {
			prot = VM_PROT_READ;
			flags = HMM_PFN_VALID;
			if ((req & HMM_PFN_REQ_WRITE) != 0) {
				prot |= VM_PROT_WRITE;
				flags |= HMM_PFN_WRITE;
			}
			if (vm_fault_quick_hold_pages(map, va, PAGE_SIZE, prot,
			    &m, 1) == -1) {
				error = -EFAULT;
				break;
			}
		} else {
			/* Snapshot: report only what is mapped. */
			flags = HMM_PFN_VALID | HMM_PFN_WRITE;
			m = pmap_extract_and_hold(map->pmap, va, VM_PROT_WRITE);
			if (m == NULL) {
				flags = HMM_PFN_VALID;
				m = pmap_extract_and_hold(map->pmap, va,
				    VM_PROT_READ);
			}
			if (m == NULL) {
				range->hmm_pfns[i] = 0;
				continue;
			}
		}
		pages[i].m = m;
		pages[i].write = (flags & HMM_PFN_WRITE) != 0;
		range->hmm_pfns[i] = page_to_pfn(m) | flags;
	}

	/*
	 * Publish the new holds, unless the range was invalidated meanwhile;
	 * the old holds of the range are dropped below.
	 */
	if (error == 0) {
		mtx_lock(&subs->lock);
		if (mni->lkpi_held == NULL) {
			mni->lkpi_held = held;
			held = NULL;
		}
		if (mmu_interval_read_retry(mni, range->notifier_seq)) {
			error = -EBUSY;
		} else {
			for (i = 0; i < npages; i++) {
				t = mni->lkpi_held[off + i];
				mni->lkpi_held[off + i] = pages[i];
				if (pages[i].m != NULL)
					atomic_add_long(&lkpi_hmm_held, 1);
				if (t.m != NULL)
					atomic_subtract_long(&lkpi_hmm_held, 1);
				pages[i] = t;
			}
		}
		mtx_unlock(&subs->lock);
	}
	vmspace_free(vm);
out:
	/* New holds not published, or the old holds they replaced. */
	for (i = 0; i < npages; i++) {
		if (pages[i].m != NULL)
			lkpi_mni_hold_put(&pages[i]);
	}
	free(held, M_LKPI_MMU);
	free(pages, M_LKPI_MMU);
	return (error);
}
