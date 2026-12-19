/*-
 * Copyright (c) 2017 Hans Petter Selasky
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

#include <sys/cdefs.h>
#ifdef __amd64__
#define	DEV_APIC
#elif defined(__i386__)
#include "opt_apic.h"
#endif

#include <linux/compat.h>
#include <linux/completion.h>
#include <linux/mm.h>
#include <linux/mmu_notifier.h>
#include <linux/kthread.h>
#include <linux/moduleparam.h>
#include <linux/uaccess.h>

#include <sys/kernel.h>
#include <sys/eventhandler.h>
#include <sys/lock.h>
#include <sys/malloc.h>
#include <sys/mutex.h>
#include <sys/queue.h>
#include <sys/resourcevar.h>
#include <sys/sysctl.h>
#include <sys/taskqueue.h>
#include <sys/time.h>
#include <vm/vm.h>
#include <vm/pmap.h>
#include <vm/uma.h>
#include <vm/vm_extern.h>
#include <vm/vm_map.h>
#include <vm/vm_page.h>

#ifdef DEV_APIC
extern u_int first_msi_irq, num_msi_irqs;
#endif

static eventhandler_tag linuxkpi_thread_dtor_tag;
static eventhandler_tag linuxkpi_process_exit_tag;
static eventhandler_tag linuxkpi_process_exec_tag;

static uma_zone_t linux_current_zone;
static uma_zone_t linux_mm_zone;
static uma_zone_t lkpi_mm_entry_zone;
static uma_zone_t lkpi_kmm_zone;

static MALLOC_DEFINE(M_LKPI_PEEK, "lkpipeek",
    "LinuxKPI deferred vmspace releases");

/*
 * Side tables for kthread_use_mm() / kthread_unuse_mm().
 *
 * Neither struct mm_struct nor struct task_struct can grow without breaking
 * module ABI, so two internal tables map:
 *  - each user process's struct mm_struct to its (pid, p_start, vmspace)
 *    identity (no reference is held on vmspace, avoiding reference cycles
 *    on process exit; entries are invalidated on process_exit/process_exec
 *    and freed in linux_mm_dtor());
 *  - each kernel thread currently inside kthread_use_mm() to the borrowed
 *    struct mm_struct.
 */
#define	LKPI_MM_HASH_SIZE	64
#define	LKPI_KMM_HASH_SIZE	32
#define	LKPI_KMM_CHUNK_PAGES	16

struct lkpi_mm_entry {
	TAILQ_ENTRY(lkpi_mm_entry)	link;
	struct mm_struct		*mm;
	pid_t				pid;
	struct timeval			pstart;
	struct vmspace			*vmspace; /* identity only, no ref */
};

struct lkpi_kthread_mm {
	TAILQ_ENTRY(lkpi_kthread_mm)	link;
	struct thread			*td;
	struct mm_struct		*mm;
	u_int				depth;
};

enum lkpi_kmm_op {
	LKPI_KMM_COPYIN = 0,
	LKPI_KMM_COPYOUT,
	LKPI_KMM_CLEAR,
};

static TAILQ_HEAD(lkpi_mm_list, lkpi_mm_entry) lkpi_mm_hash[LKPI_MM_HASH_SIZE];
static struct mtx lkpi_mm_mtx;

static TAILQ_HEAD(lkpi_kmm_list, lkpi_kthread_mm)
    lkpi_kmm_hash[LKPI_KMM_HASH_SIZE];
static struct mtx lkpi_kmm_mtx;
static volatile u_int lkpi_kmm_active;

static u_int
lkpi_mm_hash_of(const struct mm_struct *mm)
{
	return (((uintptr_t)mm >> 6) % LKPI_MM_HASH_SIZE);
}

static u_int
lkpi_kmm_hash_of(const struct thread *td)
{
	return (((uintptr_t)td >> 6) % LKPI_KMM_HASH_SIZE);
}

/*
 * Whether mm stood for an address space that is gone: its identity entry
 * was invalidated by lkpi_mm_invalidate_proc() at exec(2) or exit, or its
 * MMU notifier subscriptions were released.  The second covers an mm that
 * never got an identity entry (its allocation may fail where the thread
 * cannot sleep), whose release is the fact the entry stands for
 * (validator1 op-070 F3-070).
 */
static bool
lkpi_mm_retired(struct mm_struct *mm)
{
	struct lkpi_mm_entry *me;
	bool retired;

	retired = false;
	mtx_lock(&lkpi_mm_mtx);
	TAILQ_FOREACH(me, &lkpi_mm_hash[lkpi_mm_hash_of(mm)], link) {
		if (me->mm == mm) {
			retired = me->vmspace == NULL;
			break;
		}
	}
	mtx_unlock(&lkpi_mm_mtx);
	return (retired || linux_mmu_notifier_released(mm));
}

/*
 * Check if another thread already has a mm_struct.  At exec(2) the other
 * threads of the old image keep their tasks, and the old mm, until they
 * exit in post_execve(); the new image must not be given that mm, whose
 * MMU notifier subscriptions were released with the old address space.
 */
static struct mm_struct *
find_other_mm(struct proc *p)
{
	struct thread *td;
	struct task_struct *ts;
	struct mm_struct *mm;

	PROC_LOCK_ASSERT(p, MA_OWNED);
	FOREACH_THREAD_IN_PROC(p, td) {
		ts = td->td_lkpi_task;
		if (ts == NULL)
			continue;
		mm = ts->mm;
		if (mm == NULL || lkpi_mm_retired(mm))
			continue;
		/* try to share other mm_struct */
		if (atomic_inc_not_zero(&mm->mm_users))
			return (mm);
	}
	return (NULL);
}

/*
 * The process's own mm, from its identity entry (same pid, start time and
 * vmspace; exit and exec invalidate it), with an mm_users reference.  On
 * Linux the mm is per process; here a thread's task holds it, so once every
 * thread that held it has exited, find_other_mm() no longer sees it, while
 * a driver (KFD) still knows the process by it.  Such an mm can be at
 * mm_users 0 and alive through mm_count: it gets its users back.
 */
static struct mm_struct *
find_proc_mm(struct proc *p)
{
	struct lkpi_mm_entry *me;
	struct mm_struct *mm;
	struct timeval pstart;
	int users;
	u_int i;

	PROC_LOCK_ASSERT(p, MA_OWNED);
	if ((p->p_flag & (P_KPROC | P_WEXIT)) != 0 || p->p_stats == NULL ||
	    p->p_vmspace == NULL || p->p_vmspace == &vmspace0)
		return (NULL);
	pstart = p->p_stats->p_start;

	mm = NULL;
	mtx_lock(&lkpi_mm_mtx);
	for (i = 0; i < LKPI_MM_HASH_SIZE && mm == NULL; i++) {
		TAILQ_FOREACH(me, &lkpi_mm_hash[i], link) {
			if (me->vmspace != p->p_vmspace ||
			    me->pid != p->p_pid ||
			    !timevalcmp(&me->pstart, &pstart, ==))
				continue;
			/*
			 * linux_mm_dtor() takes lkpi_mm_mtx before it frees
			 * the mm, so the mm is still there; one at mm_count
			 * 0 is on its way out.
			 */
			if (!atomic_inc_not_zero(&me->mm->mm_count))
				continue;
			mm = me->mm;
			break;
		}
	}
	mtx_unlock(&lkpi_mm_mtx);
	if (mm == NULL)
		return (NULL);

	/*
	 * mm_users > 0 holds one mm_count for all users: keep ours as that
	 * one when the users come back from 0, else give it back (it cannot
	 * be the last one, users hold another).
	 */
	for (;;) {
		users = atomic_read(&mm->mm_users);
		if (users == 0) {
			if (atomic_cmpxchg(&mm->mm_users, 0, 1) == 0)
				return (mm);
		} else if (atomic_cmpxchg(&mm->mm_users, users, users + 1) ==
		    users) {
			atomic_dec(&mm->mm_count);
			return (mm);
		}
	}
}

int
linux_alloc_current(struct thread *td, int flags)
{
	struct proc *proc;
	struct task_struct *ts;
	struct mm_struct *mm, *mm_other;
	struct lkpi_mm_entry *me;

	MPASS(td->td_lkpi_task == NULL);

	if ((td->td_pflags & TDP_ITHREAD) != 0 || !THREAD_CAN_SLEEP()) {
		flags &= ~M_WAITOK;
		flags |= M_NOWAIT | M_USE_RESERVE;
	}

	ts = uma_zalloc(linux_current_zone, flags | M_ZERO);
	if (ts == NULL)
		return (ENOMEM);
	mm = NULL;
	me = NULL;

	/* setup new task structure */
	atomic_set(&ts->kthread_flags, 0);
	ts->task_thread = td;
	ts->comm = td->td_name;
	ts->pid = td->td_tid;
	ts->group_leader = ts;
	atomic_set(&ts->usage, 1);
	atomic_set(&ts->state, TASK_RUNNING);
	init_completion(&ts->parked);
	init_completion(&ts->exited);

	proc = td->td_proc;

	PROC_LOCK(proc);
	mm_other = find_other_mm(proc);
	if (mm_other == NULL)
		mm_other = find_proc_mm(proc);

	/* use allocated mm_struct as a fallback */
	if (mm_other == NULL) {
		bool is_user = (proc->p_flag & P_KPROC) == 0;

		PROC_UNLOCK(proc);
		mm = uma_zalloc(linux_mm_zone, flags | M_ZERO);
		if (mm == NULL) {
			uma_zfree(linux_current_zone, ts);
			return (ENOMEM);
		}
		if (is_user) {
			me = uma_zalloc(lkpi_mm_entry_zone, flags | M_ZERO);
			if (me == NULL) {
				uma_zfree(linux_mm_zone, mm);
				uma_zfree(linux_current_zone, ts);
				return (ENOMEM);
			}
		}

		PROC_LOCK(proc);
		mm_other = find_other_mm(proc);
		if (mm_other == NULL)
			mm_other = find_proc_mm(proc);
		if (mm_other == NULL) {
			/* setup new mm_struct */
			init_rwsem(&mm->mmap_sem);
			atomic_set(&mm->mm_count, 1);
			atomic_set(&mm->mm_users, 1);
			if (me != NULL &&
			    (proc->p_flag & (P_KPROC | P_WEXIT)) == 0 &&
			    proc->p_stats != NULL &&
			    proc->p_vmspace != NULL &&
			    proc->p_vmspace != &vmspace0) {
				me->mm = mm;
				me->pid = proc->p_pid;
				me->pstart = proc->p_stats->p_start;
				me->vmspace = proc->p_vmspace;
				mtx_lock(&lkpi_mm_mtx);
				TAILQ_INSERT_HEAD(
				    &lkpi_mm_hash[lkpi_mm_hash_of(mm)],
				    me, link);
				mtx_unlock(&lkpi_mm_mtx);
				me = NULL;
			}
			/* set mm_struct pointer */
			ts->mm = mm;
			/* clear pointer to not free memory */
			mm = NULL;
		} else {
			ts->mm = mm_other;
		}
	} else {
		ts->mm = mm_other;
	}

	/* store pointer to task struct */
	td->td_lkpi_task = ts;
	PROC_UNLOCK(proc);

	/* free unused allocations, if any */
	uma_zfree(linux_mm_zone, mm);
	if (me != NULL)
		uma_zfree(lkpi_mm_entry_zone, me);

	return (0);
}

struct mm_struct *
linux_get_task_mm(struct task_struct *task)
{
	struct mm_struct *mm;

	/*
	 * Linux clears task->mm in exit_mm(), early in do_exit(), so
	 * get_task_mm() fails once the task has started to exit.  Mirror
	 * that for a process that is exiting.
	 */
	if (linux_task_exiting(task))
		return (NULL);
	mm = task->mm;
	if (mm != NULL) {
		atomic_inc(&mm->mm_users);
		return (mm);
	}
	return (NULL);
}

void
linux_mm_dtor(struct mm_struct *mm)
{
	struct lkpi_mm_entry *me;

	/*
	 * Before mm goes back to UMA: free its MMU notifier subscriptions
	 * (unbound, nothing registered: each binding and each notifier
	 * holds an mm_count reference), then remove its identity entry
	 * from the borrowed-mm side table, so no kthread_use_mm() lookup
	 * can find a freed mm.
	 */
	linux_mmu_notifier_subscriptions_destroy(mm);
	mtx_lock(&lkpi_mm_mtx);
	TAILQ_FOREACH(me, &lkpi_mm_hash[lkpi_mm_hash_of(mm)], link) {
		if (me->mm == mm) {
			TAILQ_REMOVE(&lkpi_mm_hash[lkpi_mm_hash_of(mm)],
			    me, link);
			break;
		}
	}
	mtx_unlock(&lkpi_mm_mtx);
	if (me != NULL)
		uma_zfree(lkpi_mm_entry_zone, me);
	uma_zfree(linux_mm_zone, mm);
}

static void
lkpi_mm_invalidate_proc(struct proc *p)
{
	struct lkpi_mm_entry *me;
	struct timeval pstart;
	struct vmspace *vm;
	pid_t pid;
	u_int i;

	if ((p->p_flag & P_KPROC) != 0)
		return;
	PROC_LOCK(p);
	pid = p->p_pid;
	vm = p->p_vmspace;
	if (p->p_stats != NULL)
		pstart = p->p_stats->p_start;
	else
		memset(&pstart, 0, sizeof(pstart));
	PROC_UNLOCK(p);

	if (vm == NULL || vm == &vmspace0)
		return;

	mtx_lock(&lkpi_mm_mtx);
	for (i = 0; i < LKPI_MM_HASH_SIZE; i++) {
		TAILQ_FOREACH(me, &lkpi_mm_hash[i], link) {
			if (me->vmspace != NULL &&
			    me->pid == pid &&
			    me->vmspace == vm &&
			    timevalcmp(&me->pstart, &pstart, ==))
				me->vmspace = NULL;
		}
	}
	mtx_unlock(&lkpi_mm_mtx);
}

static void
linuxkpi_process_exit(void *arg __unused, struct proc *p)
{
	lkpi_mm_invalidate_proc(p);
}

static void
linuxkpi_process_exec(void *arg __unused, struct proc *p,
    struct image_params *imgp __unused)
{
	struct thread *td = curthread;
	struct task_struct *ts = NULL;

	lkpi_mm_invalidate_proc(p);
	if (td->td_proc == p) {
		PROC_LOCK(p);
		ts = td->td_lkpi_task;
		td->td_lkpi_task = NULL;
		PROC_UNLOCK(p);
		if (ts != NULL)
			put_task_struct(ts);
	}
}

void
linux_kthread_use_mm(struct mm_struct *mm)
{
	struct thread *td = curthread;
	struct lkpi_kthread_mm *km, *entry;
	u_int bucket;

	if (mm == NULL || (curproc->p_flag & P_KPROC) == 0)
		return;

	km = uma_zalloc(lkpi_kmm_zone, M_WAITOK | M_ZERO);
	bucket = lkpi_kmm_hash_of(td);

	mtx_lock(&lkpi_kmm_mtx);
	TAILQ_FOREACH(entry, &lkpi_kmm_hash[bucket], link) {
		if (entry->td == td) {
			entry->mm = mm;
			entry->depth++;
			mtx_unlock(&lkpi_kmm_mtx);
			uma_zfree(lkpi_kmm_zone, km);
			return;
		}
	}
	km->td = td;
	km->mm = mm;
	km->depth = 1;
	TAILQ_INSERT_HEAD(&lkpi_kmm_hash[bucket], km, link);
	atomic_add_int(&lkpi_kmm_active, 1);
	mtx_unlock(&lkpi_kmm_mtx);
}

void
linux_kthread_unuse_mm(struct mm_struct *mm)
{
	struct thread *td = curthread;
	struct lkpi_kthread_mm *entry;
	u_int bucket;

	if (mm == NULL || (curproc->p_flag & P_KPROC) == 0)
		return;

	bucket = lkpi_kmm_hash_of(td);
	mtx_lock(&lkpi_kmm_mtx);
	TAILQ_FOREACH(entry, &lkpi_kmm_hash[bucket], link) {
		if (entry->td == td) {
			if (--entry->depth == 0) {
				TAILQ_REMOVE(&lkpi_kmm_hash[bucket],
				    entry, link);
				atomic_subtract_int(&lkpi_kmm_active, 1);
			} else {
				entry = NULL;
			}
			break;
		}
	}
	mtx_unlock(&lkpi_kmm_mtx);
	if (entry != NULL)
		uma_zfree(lkpi_kmm_zone, entry);
}

static struct mm_struct *
lkpi_kthread_current_mm(struct thread *td)
{
	struct lkpi_kthread_mm *entry;
	struct mm_struct *mm = NULL;
	u_int bucket;

	if (atomic_load_int(&lkpi_kmm_active) == 0)
		return (NULL);

	bucket = lkpi_kmm_hash_of(td);
	mtx_lock(&lkpi_kmm_mtx);
	TAILQ_FOREACH(entry, &lkpi_kmm_hash[bucket], link) {
		if (entry->td == td) {
			mm = entry->mm;
			break;
		}
	}
	mtx_unlock(&lkpi_kmm_mtx);
	return (mm);
}

static struct vmspace *
lkpi_mm_acquire_vmspace(struct mm_struct *mm)
{
	struct lkpi_mm_entry *me;
	struct vmspace *ident, *vm;
	struct timeval pstart;
	struct proc *p;
	pid_t pid;
	u_int bucket;
	bool valid;

	if (mm == NULL)
		return (NULL);

	bucket = lkpi_mm_hash_of(mm);
	ident = NULL;
	pid = 0;
	mtx_lock(&lkpi_mm_mtx);
	TAILQ_FOREACH(me, &lkpi_mm_hash[bucket], link) {
		if (me->mm == mm) {
			ident = me->vmspace;
			pid = me->pid;
			pstart = me->pstart;
			break;
		}
	}
	mtx_unlock(&lkpi_mm_mtx);

	if (ident == NULL)
		return (NULL);

	vm = NULL;
	p = pfind(pid);
	if (p != NULL) {
		if ((p->p_flag & (P_KPROC | P_WEXIT)) == 0 &&
		    p->p_stats != NULL &&
		    timevalcmp(&p->p_stats->p_start, &pstart, ==) &&
		    p->p_vmspace == ident)
			vm = vmspace_acquire_ref(p);
		PROC_UNLOCK(p);
	}
	if (vm == NULL)
		return (NULL);
	if (vm != ident) {
		vmspace_free(vm);
		return (NULL);
	}

	/*
	 * Re-verify the entry after pinning vm_refcnt so a concurrent
	 * exec_new_vmspace() reusing the same vmspace pointer cannot race
	 * with us.
	 */
	valid = false;
	mtx_lock(&lkpi_mm_mtx);
	TAILQ_FOREACH(me, &lkpi_mm_hash[bucket], link) {
		if (me->mm == mm) {
			valid = (me->vmspace == ident);
			break;
		}
	}
	mtx_unlock(&lkpi_mm_mtx);
	if (!valid) {
		vmspace_free(vm);
		return (NULL);
	}
	return (vm);
}

static int
lkpi_vmspace_xfer(struct vmspace *vm, vm_offset_t uaddr, void *kaddr,
    size_t len, enum lkpi_kmm_op op)
{
	vm_page_t ma[LKPI_KMM_CHUNK_PAGES];
	vm_offset_t cur_va;
	vm_prot_t prot;
	uint8_t *kptr;
	size_t rem;

	if (len == 0)
		return (0);
	if (uaddr + len < uaddr || uaddr + len > VM_MAXUSER_ADDRESS)
		return (-EFAULT);

	prot = (op == LKPI_KMM_COPYIN) ? VM_PROT_READ : VM_PROT_WRITE;
	cur_va = uaddr;
	kptr = kaddr;
	rem = len;

	while (rem > 0) {
		size_t first_off, max_chunk, chunk, chunk_rem;
		int i, npages;

		first_off = offset_in_page(cur_va);
		max_chunk = (PAGE_SIZE - first_off) +
		    (LKPI_KMM_CHUNK_PAGES - 1) * (size_t)PAGE_SIZE;
		chunk = MIN(rem, max_chunk);

		npages = vm_fault_quick_hold_pages(&vm->vm_map, cur_va, chunk,
		    prot, ma, LKPI_KMM_CHUNK_PAGES);
		if (npages < 0)
			return (-EFAULT);

		chunk_rem = chunk;
		for (i = 0; i < npages; i++) {
			size_t page_off, n;
			void *kva;

			page_off = (i == 0) ? first_off : 0;
			n = MIN(chunk_rem, (size_t)PAGE_SIZE - page_off);

			/* dr1: pmap_quick_*_page() take an integer address. */
			kva = (void *)pmap_quick_enter_page(ma[i]);
			if (op == LKPI_KMM_COPYIN)
				memcpy(kptr, (char *)kva + page_off, n);
			else if (op == LKPI_KMM_COPYOUT)
				memcpy((char *)kva + page_off, kptr, n);
			else
				memset((char *)kva + page_off, 0, n);
			pmap_quick_remove_page((vm_offset_t)kva);

			if ((prot & VM_PROT_WRITE) != 0)
				vm_page_dirty(ma[i]);
			vm_page_unwire(ma[i], PQ_ACTIVE);

			if (kptr != NULL)
				kptr += n;
			chunk_rem -= n;
		}
		cur_va += chunk;
		rem -= chunk;
	}
	return (0);
}

/*
 * lkpi_mm_peek_user_nofault() must not drop the last reference of a
 * vmspace, because vmspace_dofree() sleeps; that release is deferred to
 * taskqueue_thread with a record allocated before the reference is taken.
 */
struct lkpi_vm_defer {
	struct task		task;
	struct vmspace		*vm;
};

static void
lkpi_vm_defer_free(void *arg, int pending __unused)
{
	struct lkpi_vm_defer *d;

	d = arg;
	vmspace_free(d->vm);
	free(d, M_LKPI_PEEK);
}

/*
 * Copy len bytes at uaddr in the address space of mm (any process, not
 * necessarily the caller's) to kaddr, as a driver needs under
 * pagefault_disable() (KFD's read_user_wptr() in hqd_load).  It never calls
 * vm_fault() and takes no vm_map lock and no mmap_sem.  It may wait for
 * lkpi_mm_mtx, a sleep mutex whose holders keep it briefly and never sleep
 * under it, so it must not be called inside a critical section or with a
 * spin mutex held.
 * The vmspace is found through mm's identity entry, without pfind(), and
 * each page is held through the pmap only if it is mapped there now.
 *
 * Returns 0, -EFAULT if a page of the range is not resident (not mapped in
 * the pmap) or the range is not user memory, -ESRCH if mm no longer stands
 * for a live address space (exit or exec), or -ENOMEM.
 */
int
lkpi_mm_peek_user_nofault(struct mm_struct *mm, const void *uaddr,
    void *kaddr, size_t len)
{
	struct lkpi_mm_entry *me;
	struct lkpi_vm_defer *d;
	struct vmspace *vm;
	vm_offset_t va, kva;
	vm_page_t m;
	uint8_t *kptr;
	size_t n, off;
	int error;

	if (len == 0)
		return (0);
	va = (vm_offset_t)uaddr;
	if (mm == NULL || va + len < va || va + len > VM_MAXUSER_ADDRESS)
		return (-EFAULT);
	d = malloc(sizeof(*d), M_LKPI_PEEK, M_NOWAIT);
	if (d == NULL)
		return (-ENOMEM);

	/*
	 * vmspaces are type stable (UMA_ZONE_NOFREE), and the entry names
	 * one only until process_exit or process_exec, which both come
	 * before the process gives its reference up.
	 */
	vm = NULL;
	mtx_lock(&lkpi_mm_mtx);
	TAILQ_FOREACH(me, &lkpi_mm_hash[lkpi_mm_hash_of(mm)], link) {
		if (me->mm == mm) {
			if (me->vmspace != NULL &&
			    refcount_acquire_if_not_zero(&me->vmspace->vm_refcnt))
				vm = me->vmspace;
			break;
		}
	}
	mtx_unlock(&lkpi_mm_mtx);
	if (vm == NULL) {
		free(d, M_LKPI_PEEK);
		return (-ESRCH);
	}

	error = 0;
	kptr = kaddr;
	while (len > 0) {
		off = offset_in_page(va);
		n = MIN(len, (size_t)PAGE_SIZE - off);
		m = pmap_extract_and_hold(vmspace_pmap(vm), va, VM_PROT_READ);
		if (m == NULL) {
			error = -EFAULT;
			break;
		}
		kva = pmap_quick_enter_page(m);
		memcpy(kptr, (const uint8_t *)kva + off, n);
		pmap_quick_remove_page(kva);
		vm_page_unwire(m, PQ_ACTIVE);
		kptr += n;
		va += n;
		len -= n;
	}

	if (refcount_release_if_not_last(&vm->vm_refcnt)) {
		free(d, M_LKPI_PEEK);
	} else {
		d->vm = vm;
		TASK_INIT(&d->task, 0, lkpi_vm_defer_free, d);
		taskqueue_enqueue(taskqueue_thread, &d->task);
	}
	return (error);
}

int
lkpi_kthread_copyin(const void *uaddr, void *kaddr, size_t len)
{
	struct mm_struct *mm;
	struct vmspace *vm;
	int error;

	if (len == 0)
		return (0);
	mm = lkpi_kthread_current_mm(curthread);
	vm = lkpi_mm_acquire_vmspace(mm);
	if (vm == NULL)
		return (-EFAULT);
	error = lkpi_vmspace_xfer(vm, (vm_offset_t)uaddr, kaddr, len,
	    LKPI_KMM_COPYIN);
	vmspace_free(vm);
	return (error);
}

int
lkpi_kthread_copyout(const void *kaddr, void *uaddr, size_t len)
{
	struct mm_struct *mm;
	struct vmspace *vm;
	int error;

	if (len == 0)
		return (0);
	mm = lkpi_kthread_current_mm(curthread);
	vm = lkpi_mm_acquire_vmspace(mm);
	if (vm == NULL)
		return (-EFAULT);
	error = lkpi_vmspace_xfer(vm, (vm_offset_t)uaddr,
	    __DECONST(void *, kaddr), len, LKPI_KMM_COPYOUT);
	vmspace_free(vm);
	return (error);
}

size_t
lkpi_kthread_clear_user(void *uaddr, size_t len)
{
	struct mm_struct *mm;
	struct vmspace *vm;
	int error;

	if (len == 0)
		return (0);
	mm = lkpi_kthread_current_mm(curthread);
	vm = lkpi_mm_acquire_vmspace(mm);
	if (vm == NULL)
		return (len);
	error = lkpi_vmspace_xfer(vm, (vm_offset_t)uaddr, NULL, len,
	    LKPI_KMM_CLEAR);
	vmspace_free(vm);
	return (error != 0 ? len : 0);
}

void
linux_free_current(struct task_struct *ts)
{
	mmput(ts->mm);
	kfree(ts->bsd_vma);
	uma_zfree(linux_current_zone, ts);
}

static void
linuxkpi_thread_dtor(void *arg __unused, struct thread *td)
{
	struct task_struct *ts;

	if (__predict_false(atomic_load_int(&lkpi_kmm_active) != 0)) {
		struct lkpi_kthread_mm *entry;
		u_int bucket = lkpi_kmm_hash_of(td);

		mtx_lock(&lkpi_kmm_mtx);
		TAILQ_FOREACH(entry, &lkpi_kmm_hash[bucket], link) {
			if (entry->td == td) {
				TAILQ_REMOVE(&lkpi_kmm_hash[bucket],
				    entry, link);
				atomic_subtract_int(&lkpi_kmm_active, 1);
				break;
			}
		}
		mtx_unlock(&lkpi_kmm_mtx);
		if (entry != NULL)
			uma_zfree(lkpi_kmm_zone, entry);
	}

	ts = td->td_lkpi_task;
	if (ts == NULL)
		return;

	td->td_lkpi_task = NULL;
	put_task_struct(ts);
}

static struct task_struct *
linux_get_pid_task_int(pid_t pid, const bool do_get)
{
	struct thread *td;
	struct proc *p;
	struct task_struct *ts;

	if (pid > PID_MAX) {
		/* try to find corresponding thread */
		td = tdfind(pid, -1);
		if (td != NULL) {
			ts = td->td_lkpi_task;
			if (do_get && ts != NULL)
				get_task_struct(ts);
			PROC_UNLOCK(td->td_proc);
			return (ts);
		}
	} else {
		/* try to find corresponding procedure */
		p = pfind(pid);
		if (p != NULL) {
			FOREACH_THREAD_IN_PROC(p, td) {
				ts = td->td_lkpi_task;
				if (ts != NULL) {
					if (do_get)
						get_task_struct(ts);
					PROC_UNLOCK(p);
					return (ts);
				}
			}
			PROC_UNLOCK(p);
		}
	}
	return (NULL);
}

struct task_struct *
linux_pid_task(pid_t pid)
{
	return (linux_get_pid_task_int(pid, false));
}

struct task_struct *
linux_get_pid_task(pid_t pid)
{
	return (linux_get_pid_task_int(pid, true));
}

bool
linux_task_exiting(struct task_struct *task)
{
	struct thread *td;
	struct proc *p;
	bool ret;

	ret = false;

	/* try to find corresponding thread */
	td = tdfind(task->pid, -1);
	if (td != NULL) {
		p = td->td_proc;
	} else {
		/* try to find corresponding procedure */
		p = pfind(task->pid);
	}

	if (p != NULL) {
		if ((p->p_flag & P_WEXIT) != 0)
			ret = true;
		PROC_UNLOCK(p);
	}
	return (ret);
}

static int lkpi_task_resrv;
SYSCTL_INT(_compat_linuxkpi, OID_AUTO, task_struct_reserve,
    CTLFLAG_RDTUN | CTLFLAG_NOFETCH, &lkpi_task_resrv, 0,
    "Number of struct task and struct mm to reserve for non-sleepable "
    "allocations");

static void
linux_current_init(void *arg __unused)
{
	u_int i;

	TUNABLE_INT_FETCH("compat.linuxkpi.task_struct_reserve",
	    &lkpi_task_resrv);
	if (lkpi_task_resrv == 0) {
#ifdef DEV_APIC
		/*
		 * Number of interrupt threads plus per-cpu callout
		 * SWI threads.
		 */
		lkpi_task_resrv = first_msi_irq + num_msi_irqs + MAXCPU;
#else
		lkpi_task_resrv = 1024;		/* XXXKIB arbitrary */
#endif
	}
	mtx_init(&lkpi_mm_mtx, "lkpi_mm", NULL, MTX_DEF);
	mtx_init(&lkpi_kmm_mtx, "lkpi_kmm", NULL, MTX_DEF);
	for (i = 0; i < LKPI_MM_HASH_SIZE; i++)
		TAILQ_INIT(&lkpi_mm_hash[i]);
	for (i = 0; i < LKPI_KMM_HASH_SIZE; i++)
		TAILQ_INIT(&lkpi_kmm_hash[i]);

	linux_current_zone = uma_zcreate("lkpicurr",
	    sizeof(struct task_struct), NULL, NULL, NULL, NULL,
	    UMA_ALIGN_PTR, 0);
	uma_zone_reserve(linux_current_zone, lkpi_task_resrv);
	uma_prealloc(linux_current_zone, lkpi_task_resrv);
	linux_mm_zone = uma_zcreate("lkpimm",
	    sizeof(struct mm_struct), NULL, NULL, NULL, NULL,
	    UMA_ALIGN_PTR, 0);
	uma_zone_reserve(linux_mm_zone, lkpi_task_resrv);
	uma_prealloc(linux_mm_zone, lkpi_task_resrv);
	lkpi_mm_entry_zone = uma_zcreate("lkpimment",
	    sizeof(struct lkpi_mm_entry), NULL, NULL, NULL, NULL,
	    UMA_ALIGN_PTR, 0);
	uma_zone_reserve(lkpi_mm_entry_zone, lkpi_task_resrv);
	uma_prealloc(lkpi_mm_entry_zone, lkpi_task_resrv);
	lkpi_kmm_zone = uma_zcreate("lkpikmm",
	    sizeof(struct lkpi_kthread_mm), NULL, NULL, NULL, NULL,
	    UMA_ALIGN_PTR, 0);

	atomic_thread_fence_seq_cst();

	linuxkpi_thread_dtor_tag = EVENTHANDLER_REGISTER(thread_dtor,
	    linuxkpi_thread_dtor, NULL, EVENTHANDLER_PRI_ANY);
	linuxkpi_process_exit_tag = EVENTHANDLER_REGISTER(process_exit,
	    linuxkpi_process_exit, NULL, EVENTHANDLER_PRI_ANY);
	linuxkpi_process_exec_tag = EVENTHANDLER_REGISTER(process_exec,
	    linuxkpi_process_exec, NULL, EVENTHANDLER_PRI_ANY);
	lkpi_alloc_current = linux_alloc_current;
}
SYSINIT(linux_current, SI_SUB_EVENTHANDLER + 1, SI_ORDER_SECOND,
    linux_current_init, NULL);

static void
linux_current_uninit(void *arg __unused)
{
	struct proc *p;
	struct task_struct *ts;
	struct thread *td;

	lkpi_alloc_current = linux_alloc_current_noop;

	atomic_thread_fence_seq_cst();

	sx_slock(&allproc_lock);
	FOREACH_PROC_IN_SYSTEM(p) {
		PROC_LOCK(p);
		FOREACH_THREAD_IN_PROC(p, td) {
			if ((ts = td->td_lkpi_task) != NULL) {
				td->td_lkpi_task = NULL;
				put_task_struct(ts);
			}
		}
		PROC_UNLOCK(p);
	}
	sx_sunlock(&allproc_lock);

	thread_reap_barrier();

	EVENTHANDLER_DEREGISTER(process_exec, linuxkpi_process_exec_tag);
	EVENTHANDLER_DEREGISTER(process_exit, linuxkpi_process_exit_tag);
	EVENTHANDLER_DEREGISTER(thread_dtor, linuxkpi_thread_dtor_tag);

	uma_zdestroy(linux_current_zone);
	uma_zdestroy(linux_mm_zone);
	uma_zdestroy(lkpi_mm_entry_zone);
	uma_zdestroy(lkpi_kmm_zone);
	mtx_destroy(&lkpi_mm_mtx);
	mtx_destroy(&lkpi_kmm_mtx);
}
SYSUNINIT(linux_current, SI_SUB_EVENTHANDLER + 1, SI_ORDER_SECOND,
    linux_current_uninit, NULL);
