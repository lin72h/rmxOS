/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 Defenso
 */

/*
 * Provides the <linux/pm_runtime.h> runtime power management API on FreeBSD.
 *
 * A device is "active" or "suspended", with "suspending" and "resuming" in
 * between. Users hold references (the usage count, dev->power.usage_count);
 * when the count drops to zero the driver gets an idle notification
 * (->runtime_idle()), then the device is suspended (->runtime_suspend()),
 * at once or once an autosuspend delay has elapsed since the last
 * pm_runtime_mark_last_busy(). A reference taken with pm_runtime_get*()
 * resumes it (->runtime_resume()). A parent is kept active while one of
 * its children is active.
 *
 * linuxkpi cannot grow struct device (modules built against the existing
 * layout would break), so the state of each device lives in a side table,
 * keyed by the address of the device and read-mostly (rmlock(9)). An entry
 * is created on the first call that needs to record something and freed
 * when the device is released (linux_dev_release()). A device without an
 * entry is in the default initial state: suspended, runtime PM disabled,
 * control "auto", no autosuspend.
 *
 * Hot path: pm_runtime_get_noresume(), pm_runtime_put_noidle() and every
 * put that leaves a non-zero usage count are a single atomic operation on
 * dev->power.usage_count, without lookup or lock.
 *
 * Asynchronous requests run from a taskqueue(9), the autosuspend timer is
 * a callout(9) bound to the mutex of the entry. Callbacks are called
 * without that mutex, from a context that may sleep.
 *
 * Not implemented: device links (suppliers), PM domains, irq_safe
 * callbacks (pm_runtime_irq_safe() is accepted and ignored), wake IRQs,
 * PM QoS resume latency.
 *
 * Tunable compat.linuxkpi.runtime_pm (default 1): 0 refuses every runtime
 * suspend (-EAGAIN), so that devices stay active as before this code;
 * everything else (usage counts, status, attributes) works the same.
 */

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/bus.h>
#include <sys/condvar.h>
#include <sys/kernel.h>
#include <sys/lock.h>
#include <sys/malloc.h>
#include <sys/mutex.h>
#include <sys/queue.h>
#include <sys/rmlock.h>
#include <sys/sysctl.h>
#include <sys/taskqueue.h>
#include <sys/time.h>

#include <linux/kernel.h>
#include <linux/device.h>
#include <linux/kobject.h>
#include <linux/pm.h>
#include <linux/pm_runtime.h>
#include <linux/sched.h>
#include <linux/sysfs.h>

static MALLOC_DEFINE(M_LKPI_RPM, "lkpi_rpm", "LinuxKPI runtime PM");

SYSCTL_DECL(_compat_linuxkpi);
static int lkpi_rpm_allow_suspend = 1;
SYSCTL_INT(_compat_linuxkpi, OID_AUTO, runtime_pm, CTLFLAG_RWTUN,
    &lkpi_rpm_allow_suspend, 0,
    "Runtime PM of LinuxKPI devices: 0 never suspends a device");

enum lkpi_rpm_request {
	RPM_REQ_NONE = 0,
	RPM_REQ_IDLE,
	RPM_REQ_SUSPEND,
	RPM_REQ_AUTOSUSPEND,
	RPM_REQ_RESUME,
};

struct lkpi_rpm {
	TAILQ_ENTRY(lkpi_rpm) link;
	struct device	*dev;
	struct mtx	mtx;
	struct cv	cv;		/* end of a transition */
	struct callout	timer;		/* (autosuspend) suspend timer */
	struct task	task;		/* asynchronous request */
	const struct dev_pm_ops *bus_ops; /* bus layer (PCI), or NULL */

	enum rpm_status	status;
	enum rpm_status	last_status;	/* status when disabled */
	enum lkpi_rpm_request request;
	int		disable_depth;
	int		runtime_error;
	int		autosuspend_delay;	/* ms */
	volatile u_int	child_count;	/* active children */
	bool		runtime_auto;	/* power/control "auto" */
	bool		no_callbacks;
	bool		ignore_children;
	bool		idle_notification;
	bool		request_pending;
	bool		deferred_resume;
	bool		use_autosuspend;
	bool		timer_autosuspends;

	volatile uint64_t last_busy;	/* ns */
	uint64_t	timer_expires;	/* ns, 0: timer not armed */
	uint64_t	accounting_ts;	/* ns */
	uint64_t	active_time;	/* ns */
	uint64_t	suspended_time;	/* ns */
};

#define	LKPI_RPM_HASH_SIZE	64
/* BSD queue(3): LIST_HEAD is a macro of linux/list.h. */
static TAILQ_HEAD(lkpi_rpm_list, lkpi_rpm) lkpi_rpm_hash[LKPI_RPM_HASH_SIZE];
static struct rmlock lkpi_rpm_lock;
static struct taskqueue *lkpi_rpm_tq;

static int lkpi_rpm_idle(struct lkpi_rpm *, int);
static int lkpi_rpm_suspend(struct lkpi_rpm *, int);
static int lkpi_rpm_resume(struct lkpi_rpm *, int);
static void lkpi_rpm_task(void *, int);
static void lkpi_rpm_timer(void *);

static uint64_t
lkpi_rpm_now(void)
{
	return (sbttons(sbinuptime()));
}

static u_int
lkpi_rpm_hash_of(const struct device *dev)
{
	return (((uintptr_t)dev >> 6) % LKPI_RPM_HASH_SIZE);
}

static struct lkpi_rpm *
lkpi_rpm_find(const struct device *dev)
{
	struct rm_priotracker tracker;
	struct lkpi_rpm *e;

	rm_rlock(&lkpi_rpm_lock, &tracker);
	TAILQ_FOREACH(e, &lkpi_rpm_hash[lkpi_rpm_hash_of(dev)], link) {
		if (e->dev == dev)
			break;
	}
	rm_runlock(&lkpi_rpm_lock, &tracker);
	return (e);
}

/*
 * The entry of a device, created in the initial state if it has none, with
 * the entry of its parent (the parent counts its active children). May be
 * called from any context that may take a mutex, but not with the mutex of
 * an entry held: the allocation does not sleep, the table lock is taken
 * for writing. NULL only if memory is short (the device then keeps the
 * initial state).
 */
static struct lkpi_rpm *
lkpi_rpm_get(struct device *dev)
{
	struct lkpi_rpm *e, *n;

	e = lkpi_rpm_find(dev);
	if (e != NULL)
		return (e);

	n = malloc(sizeof(*n), M_LKPI_RPM, M_NOWAIT | M_ZERO);
	if (n == NULL) {
		dev_err(dev, "runtime PM: out of memory\n");
		return (NULL);
	}
	n->dev = dev;
	mtx_init(&n->mtx, "lkpi_rpm", NULL, MTX_DEF | MTX_DUPOK);
	cv_init(&n->cv, "lkpi_rpm");
	callout_init_mtx(&n->timer, &n->mtx, 0);
	TASK_INIT(&n->task, 0, lkpi_rpm_task, n);
	n->status = RPM_SUSPENDED;
	n->last_status = RPM_INVALID;
	n->disable_depth = 1;
	n->runtime_auto = true;
	n->accounting_ts = lkpi_rpm_now();

	rm_wlock(&lkpi_rpm_lock);
	TAILQ_FOREACH(e, &lkpi_rpm_hash[lkpi_rpm_hash_of(dev)], link) {
		if (e->dev == dev)
			break;
	}
	if (e == NULL)
		TAILQ_INSERT_HEAD(&lkpi_rpm_hash[lkpi_rpm_hash_of(dev)], n,
		    link);
	rm_wunlock(&lkpi_rpm_lock);

	if (e != NULL) {
		/* Another thread created it first. */
		callout_drain(&n->timer);
		cv_destroy(&n->cv);
		mtx_destroy(&n->mtx);
		free(n, M_LKPI_RPM);
		return (e);
	}
	if (dev->parent != NULL)
		(void)lkpi_rpm_get(dev->parent);
	return (n);
}

/* Time accounting, before every status change (runtime_*_time). */
static void
lkpi_rpm_account(struct lkpi_rpm *e)
{
	uint64_t now;

	if (e->disable_depth > 0)
		return;
	now = lkpi_rpm_now();
	if (now > e->accounting_ts) {
		if (e->status == RPM_SUSPENDED)
			e->suspended_time += now - e->accounting_ts;
		else
			e->active_time += now - e->accounting_ts;
	}
	e->accounting_ts = now;
}

static void
lkpi_rpm_set_status(struct lkpi_rpm *e, enum rpm_status status)
{
	lkpi_rpm_account(e);
	e->status = status;
}

static void
lkpi_rpm_wakeup(struct lkpi_rpm *e)
{
	cv_broadcast(&e->cv);
}

static void
lkpi_rpm_stop_timer(struct lkpi_rpm *e)
{
	mtx_assert(&e->mtx, MA_OWNED);
	if (e->timer_expires != 0) {
		callout_stop(&e->timer);
		e->timer_expires = 0;
	}
}

static void
lkpi_rpm_cancel_pending(struct lkpi_rpm *e)
{
	lkpi_rpm_stop_timer(e);
	e->request = RPM_REQ_NONE;
}

static void
lkpi_rpm_queue(struct lkpi_rpm *e, enum lkpi_rpm_request req)
{
	e->request = req;
	if (!e->request_pending) {
		e->request_pending = true;
		taskqueue_enqueue(lkpi_rpm_tq, &e->task);
	}
}

static uint64_t
lkpi_rpm_expiration(struct lkpi_rpm *e)
{
	int delay;
	uint64_t expires;

	if (!e->use_autosuspend)
		return (0);
	delay = atomic_load_int(&e->autosuspend_delay);
	if (delay < 0)
		return (0);
	expires = atomic_load_64(&e->last_busy) + (uint64_t)delay * 1000000;
	return (expires > lkpi_rpm_now() ? expires : 0);
}

static void
lkpi_rpm_arm_timer(struct lkpi_rpm *e, uint64_t expires, bool autosuspend)
{
	sbintime_t sbt, pr;

	mtx_assert(&e->mtx, MA_OWNED);
	e->timer_expires = expires;
	e->timer_autosuspends = autosuspend;
	sbt = nstosbt(expires);
	/* Allow a quarter-delay slack so callouts can coalesce. */
	pr = autosuspend ? nstosbt((uint64_t)e->autosuspend_delay * 250000) :
	    0;
	callout_reset_sbt(&e->timer, sbt, pr, lkpi_rpm_timer, e,
	    C_ABSOLUTE);
}

/* ->runtime_*() of the device: class, then driver; the bus layer first. */
static int (*
lkpi_rpm_callback(struct lkpi_rpm *e, size_t off))(struct device *)
{
	const struct dev_pm_ops *ops;
	struct device *dev = e->dev;
	int (*cb)(struct device *) = NULL;

	if (e->bus_ops != NULL)
		ops = e->bus_ops;
	else if (dev->class != NULL && dev->class->pm != NULL)
		ops = dev->class->pm;
	else
		ops = NULL;
	if (ops != NULL)
		cb = *(int (* const *)(struct device *))
		    ((const char *)ops + off);
	if (cb == NULL && e->bus_ops == NULL && dev->driver != NULL &&
	    dev->driver->pm != NULL)
		cb = *(int (* const *)(struct device *))
		    ((const char *)dev->driver->pm + off);
	return (cb);
}

#define	LKPI_RPM_CB(e, name)						\
	lkpi_rpm_callback(e, offsetof(struct dev_pm_ops, name))

/*
 * Run a suspend or resume callback without the mutex. A missing callback
 * fails with -ENOSYS; -EACCES from a callback becomes -EIO (it means
 * "runtime PM disabled" to callers).
 */
static int
lkpi_rpm_run(struct lkpi_rpm *e, int (*cb)(struct device *))
{
	int error;

	if (cb == NULL)
		error = -ENOSYS;
	else {
		mtx_unlock(&e->mtx);
		error = cb(e->dev);
		mtx_lock(&e->mtx);
	}
	e->runtime_error = error;
	return (error == -EACCES ? -EIO : error);
}

/* Whether the device may be suspended now: 0 yes, 1 already, < 0 no. */
static int
lkpi_rpm_may_suspend(struct lkpi_rpm *e)
{
	if (e->runtime_error != 0)
		return (-EINVAL);
	if (e->disable_depth > 0)
		return (-EACCES);
	if (atomic_read(&e->dev->power.usage_count) != 0)
		return (-EAGAIN);
	if (!e->ignore_children && atomic_load_int(&e->child_count) != 0)
		return (-EBUSY);
	if ((e->deferred_resume && e->status == RPM_SUSPENDING) ||
	    (e->request_pending && e->request == RPM_REQ_RESUME))
		return (-EAGAIN);
	if (e->status == RPM_SUSPENDED)
		return (1);
	return (0);
}

static void
lkpi_rpm_wait_transition(struct lkpi_rpm *e)
{
	while (e->status == RPM_SUSPENDING || e->status == RPM_RESUMING)
		cv_wait(&e->cv, &e->mtx);
}

/* Idle notification; then a suspend if the device has nothing against it. */
static int
lkpi_rpm_idle(struct lkpi_rpm *e, int flags)
{
	int (*cb)(struct device *);
	int error;

	mtx_assert(&e->mtx, MA_OWNED);
	error = lkpi_rpm_may_suspend(e);
	if (error < 0)
		return (error);
	if (e->status != RPM_ACTIVE)
		return (-EAGAIN);
	if (e->request_pending && e->request > RPM_REQ_IDLE)
		return (-EAGAIN);
	if (e->idle_notification)
		return (-EINPROGRESS);

	e->request = RPM_REQ_NONE;
	cb = LKPI_RPM_CB(e, runtime_idle);
	if (cb != NULL && !e->no_callbacks) {
		if (flags & RPM_ASYNC) {
			lkpi_rpm_queue(e, RPM_REQ_IDLE);
			return (0);
		}
		e->idle_notification = true;
		mtx_unlock(&e->mtx);
		error = cb(e->dev);
		mtx_lock(&e->mtx);
		e->idle_notification = false;
		lkpi_rpm_wakeup(e);
		if (error != 0)
			return (error);
	}
	return (lkpi_rpm_suspend(e, flags | RPM_AUTO));
}

/* Entry of the parent: created with the child's, looked up only here. */
static struct lkpi_rpm *
lkpi_rpm_parent(struct lkpi_rpm *e)
{
	if (e->dev->parent == NULL)
		return (NULL);
	return (lkpi_rpm_find(e->dev->parent));
}

static int
lkpi_rpm_suspend(struct lkpi_rpm *e, int flags)
{
	struct lkpi_rpm *pe;
	uint64_t expires;
	int error;

	mtx_assert(&e->mtx, MA_OWNED);
again:
	error = lkpi_rpm_may_suspend(e);
	if (error == 0 && e->status == RPM_RESUMING && !(flags & RPM_ASYNC))
		error = -EAGAIN;
	if (error != 0)
		return (error);
	if (!lkpi_rpm_allow_suspend)
		return (-EAGAIN);

	if ((flags & RPM_AUTO) && e->status != RPM_SUSPENDING) {
		expires = lkpi_rpm_expiration(e);
		if (expires != 0) {
			e->request = RPM_REQ_NONE;
			/* An armed timer that expires no later will do. */
			if (e->timer_expires == 0 || e->timer_expires > expires)
				lkpi_rpm_arm_timer(e, expires, true);
			else
				e->timer_autosuspends = true;
			return (0);
		}
	}

	lkpi_rpm_cancel_pending(e);

	if (e->status == RPM_SUSPENDING) {
		if (flags & (RPM_ASYNC | RPM_NOWAIT))
			return (-EINPROGRESS);
		while (e->status == RPM_SUSPENDING)
			cv_wait(&e->cv, &e->mtx);
		goto again;
	}

	if (!e->no_callbacks) {
		if (flags & RPM_ASYNC) {
			lkpi_rpm_queue(e, (flags & RPM_AUTO) ?
			    RPM_REQ_AUTOSUSPEND : RPM_REQ_SUSPEND);
			return (0);
		}
		lkpi_rpm_set_status(e, RPM_SUSPENDING);
		error = lkpi_rpm_run(e, LKPI_RPM_CB(e, runtime_suspend));
		if (error != 0) {
			lkpi_rpm_set_status(e, RPM_ACTIVE);
			e->deferred_resume = false;
			lkpi_rpm_wakeup(e);
			if (error == -EAGAIN || error == -EBUSY) {
				e->runtime_error = 0;
				/* A newer last_busy: try again later. */
				if ((flags & RPM_AUTO) &&
				    lkpi_rpm_expiration(e) != 0)
					goto again;
			} else
				lkpi_rpm_cancel_pending(e);
			return (error);
		}
	}

	lkpi_rpm_set_status(e, RPM_SUSPENDED);
	lkpi_rpm_stop_timer(e);
	pe = lkpi_rpm_parent(e);
	if (pe != NULL) {
		u_int c;

		/* Decrement, but not below zero. */
		do {
			c = atomic_load_int(&pe->child_count);
		} while (c != 0 &&
		    !atomic_cmpset_int(&pe->child_count, c, c - 1));
	}
	lkpi_rpm_wakeup(e);

	if (e->deferred_resume) {
		e->deferred_resume = false;
		lkpi_rpm_resume(e, 0);
		return (-EAGAIN);
	}

	/* The parent may be able to suspend now. */
	if (pe != NULL && !pe->ignore_children) {
		mtx_unlock(&e->mtx);
		mtx_lock(&pe->mtx);
		lkpi_rpm_idle(pe, RPM_ASYNC);
		mtx_unlock(&pe->mtx);
		mtx_lock(&e->mtx);
	}
	return (0);
}

static int
lkpi_rpm_resume(struct lkpi_rpm *e, int flags)
{
	struct lkpi_rpm *pe = NULL;
	int error;

	mtx_assert(&e->mtx, MA_OWNED);
again:
	error = 0;
	if (e->runtime_error != 0)
		error = -EINVAL;
	else if (e->disable_depth > 0) {
		if (e->status == RPM_ACTIVE && e->last_status == RPM_ACTIVE)
			error = 1;
		else
			error = -EACCES;
	}
	if (error != 0)
		goto out;

	/* Cancel requests; a running autosuspend timer may stay armed. */
	e->request = RPM_REQ_NONE;
	if (!e->timer_autosuspends)
		lkpi_rpm_stop_timer(e);

	if (e->status == RPM_ACTIVE) {
		error = 1;
		goto out;
	}

	if (e->status == RPM_RESUMING || e->status == RPM_SUSPENDING) {
		if (flags & (RPM_ASYNC | RPM_NOWAIT)) {
			if (e->status == RPM_SUSPENDING) {
				e->deferred_resume = true;
				if (flags & RPM_NOWAIT)
					error = -EINPROGRESS;
			} else
				error = -EINPROGRESS;
			goto out;
		}
		lkpi_rpm_wait_transition(e);
		goto again;
	}

	if (flags & RPM_ASYNC) {
		lkpi_rpm_queue(e, RPM_REQ_RESUME);
		goto out;
	}

	if (pe == NULL && e->dev->parent != NULL) {
		pe = lkpi_rpm_parent(e);
		if (pe != NULL) {
			/* Hold the parent active, resuming it if needed. */
			mtx_unlock(&e->mtx);
			pm_runtime_get_noresume(pe->dev);
			mtx_lock(&pe->mtx);
			if (pe->disable_depth == 0 && !pe->ignore_children) {
				lkpi_rpm_resume(pe, 0);
				if (pe->status != RPM_ACTIVE)
					error = -EBUSY;
			}
			mtx_unlock(&pe->mtx);
			mtx_lock(&e->mtx);
			if (error != 0)
				goto out;
			goto again;
		}
	}

	if (!e->no_callbacks) {
		lkpi_rpm_set_status(e, RPM_RESUMING);
		error = lkpi_rpm_run(e, LKPI_RPM_CB(e, runtime_resume));
	}
	if (error != 0) {
		lkpi_rpm_set_status(e, RPM_SUSPENDED);
		lkpi_rpm_cancel_pending(e);
	} else {
		lkpi_rpm_set_status(e, RPM_ACTIVE);
		atomic_store_64(&e->last_busy, lkpi_rpm_now());
		if (pe != NULL)
			atomic_add_int(&pe->child_count, 1);
	}
	lkpi_rpm_wakeup(e);
	if (error >= 0)
		lkpi_rpm_idle(e, RPM_ASYNC);
out:
	if (pe != NULL) {
		mtx_unlock(&e->mtx);
		pm_runtime_put(pe->dev);
		mtx_lock(&e->mtx);
	}
	return (error);
}

static void
lkpi_rpm_task(void *arg, int pending __unused)
{
	struct lkpi_rpm *e = arg;
	enum lkpi_rpm_request req;

	linux_set_current(curthread);
	mtx_lock(&e->mtx);
	if (e->request_pending) {
		req = e->request;
		e->request = RPM_REQ_NONE;
		e->request_pending = false;
		switch (req) {
		case RPM_REQ_NONE:
			break;
		case RPM_REQ_IDLE:
			lkpi_rpm_idle(e, RPM_NOWAIT);
			break;
		case RPM_REQ_SUSPEND:
			lkpi_rpm_suspend(e, RPM_NOWAIT);
			break;
		case RPM_REQ_AUTOSUSPEND:
			lkpi_rpm_suspend(e, RPM_NOWAIT | RPM_AUTO);
			break;
		case RPM_REQ_RESUME:
			lkpi_rpm_resume(e, RPM_NOWAIT);
			break;
		}
	}
	mtx_unlock(&e->mtx);
}

/* Callout, with the mutex of the entry held. */
static void
lkpi_rpm_timer(void *arg)
{
	struct lkpi_rpm *e = arg;
	uint64_t expires;

	expires = e->timer_expires;
	if (expires > 0 && expires <= lkpi_rpm_now()) {
		e->timer_expires = 0;
		lkpi_rpm_suspend(e, e->timer_autosuspends ?
		    (RPM_ASYNC | RPM_AUTO) : RPM_ASYNC);
	}
}

/* Drop a usage reference: the new count, or -EINVAL on underflow. */
static int
lkpi_rpm_drop_usage(struct device *dev)
{
	int count;

	count = atomic_dec_return(&dev->power.usage_count);
	if (count >= 0)
		return (count);
	atomic_inc(&dev->power.usage_count);
	dev_warn(dev, "linuxkpi runtime PM: usage counter dropped below zero\n");
	return (-EINVAL);
}

int
__pm_runtime_idle(struct device *dev, int flags)
{
	struct lkpi_rpm *e;
	int error;

	if (flags & RPM_GET_PUT) {
		error = lkpi_rpm_drop_usage(dev);
		if (error != 0)
			return (error < 0 ? error : 0);
	}
	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return (-EACCES);		/* initial state: disabled */
	mtx_lock(&e->mtx);
	error = lkpi_rpm_idle(e, flags);
	mtx_unlock(&e->mtx);
	return (error);
}

int
__pm_runtime_suspend(struct device *dev, int flags)
{
	struct lkpi_rpm *e;
	int error;

	if (flags & RPM_GET_PUT) {
		error = lkpi_rpm_drop_usage(dev);
		if (error != 0)
			return (error < 0 ? error : 0);
	}
	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return (-EACCES);
	mtx_lock(&e->mtx);
	error = lkpi_rpm_suspend(e, flags);
	mtx_unlock(&e->mtx);
	return (error);
}

int
__pm_runtime_resume(struct device *dev, int flags)
{
	struct lkpi_rpm *e;
	int error;

	if (flags & RPM_GET_PUT)
		atomic_inc(&dev->power.usage_count);
	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return (-EACCES);		/* suspended and disabled */
	mtx_lock(&e->mtx);
	error = lkpi_rpm_resume(e, flags);
	mtx_unlock(&e->mtx);
	return (error);
}

int
lkpi_pm_runtime_get_conditional(struct device *dev, bool ign_usage_count)
{
	struct lkpi_rpm *e;
	int ret;

	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return (-EINVAL);
	mtx_lock(&e->mtx);
	if (e->disable_depth > 0)
		ret = -EINVAL;
	else if (e->status != RPM_ACTIVE)
		ret = 0;
	else if (ign_usage_count) {
		atomic_inc(&dev->power.usage_count);
		ret = 1;
	} else
		ret = atomic_inc_not_zero(&dev->power.usage_count) ? 1 : 0;
	mtx_unlock(&e->mtx);
	return (ret);
}

int
pm_schedule_suspend(struct device *dev, unsigned int delay)
{
	struct lkpi_rpm *e;
	int error;

	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return (-EACCES);
	mtx_lock(&e->mtx);
	if (delay == 0)
		error = lkpi_rpm_suspend(e, RPM_ASYNC);
	else {
		error = lkpi_rpm_may_suspend(e);
		if (error == 0) {
			lkpi_rpm_cancel_pending(e);
			lkpi_rpm_arm_timer(e, lkpi_rpm_now() +
			    (uint64_t)delay * 1000000, false);
		}
	}
	mtx_unlock(&e->mtx);
	return (error);
}

int
__pm_runtime_set_status(struct device *dev, unsigned int status)
{
	struct lkpi_rpm *e, *pe;
	bool notify_parent = false;
	int error = 0;

	if (status != RPM_ACTIVE && status != RPM_SUSPENDED)
		return (-EINVAL);
	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return (-ENOMEM);

	/* Only while disabled or in error; keep it disabled meanwhile. */
	mtx_lock(&e->mtx);
	if (e->runtime_error != 0 || e->disable_depth > 0)
		e->disable_depth++;
	else
		error = -EAGAIN;
	mtx_unlock(&e->mtx);
	if (error != 0)
		return (error);

	pe = lkpi_rpm_parent(e);
	mtx_lock(&e->mtx);
	if (e->status != (enum rpm_status)status && pe != NULL) {
		if (status == RPM_SUSPENDED) {
			u_int c;

			do {
				c = atomic_load_int(&pe->child_count);
			} while (c != 0 &&
			    !atomic_cmpset_int(&pe->child_count, c, c - 1));
			notify_parent = !pe->ignore_children;
		} else {
			mtx_lock(&pe->mtx);
			if (pe->disable_depth == 0 && !pe->ignore_children &&
			    pe->status != RPM_ACTIVE) {
				dev_err(dev, "runtime PM trying to activate "
				    "child device %s but parent (%s) is not "
				    "active\n", dev_name(dev),
				    dev_name(pe->dev));
				error = -EBUSY;
			} else if (e->status == RPM_SUSPENDED)
				atomic_add_int(&pe->child_count, 1);
			mtx_unlock(&pe->mtx);
			if (error != 0)
				status = RPM_SUSPENDED;
		}
	}
	if (error == 0 || e->status != (enum rpm_status)status)
		lkpi_rpm_set_status(e, (enum rpm_status)status);
	if (error == 0)
		e->runtime_error = 0;
	mtx_unlock(&e->mtx);

	if (notify_parent)
		pm_request_idle(pe->dev);
	pm_runtime_enable(dev);
	return (error);
}

/* Cancel requests and wait for transitions; mutex held, may drop it. */
static void
lkpi_rpm_barrier_locked(struct lkpi_rpm *e)
{
	lkpi_rpm_stop_timer(e);
	if (e->request_pending) {
		e->request = RPM_REQ_NONE;
		mtx_unlock(&e->mtx);
		if (taskqueue_cancel(lkpi_rpm_tq, &e->task, NULL) != 0)
			taskqueue_drain(lkpi_rpm_tq, &e->task);
		mtx_lock(&e->mtx);
		e->request_pending = false;
	}
	while (e->status == RPM_SUSPENDING || e->status == RPM_RESUMING ||
	    e->idle_notification)
		cv_wait(&e->cv, &e->mtx);
}

int
pm_runtime_barrier(struct device *dev)
{
	struct lkpi_rpm *e;
	int ret = 0;

	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return (0);
	pm_runtime_get_noresume(dev);
	mtx_lock(&e->mtx);
	if (e->request_pending && e->request == RPM_REQ_RESUME) {
		lkpi_rpm_resume(e, 0);
		ret = 1;
	}
	lkpi_rpm_barrier_locked(e);
	mtx_unlock(&e->mtx);
	pm_runtime_put_noidle(dev);
	return (ret);
}

void
__pm_runtime_disable(struct device *dev, bool check_resume)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	if (e->disable_depth > 0) {
		e->disable_depth++;
		goto out;
	}
	/* A pending resume means work to do: honour it first. */
	if (check_resume && e->request_pending &&
	    e->request == RPM_REQ_RESUME) {
		pm_runtime_get_noresume(dev);
		lkpi_rpm_resume(e, 0);
		pm_runtime_put_noidle(dev);
	}
	lkpi_rpm_account(e);
	if (e->disable_depth++ == 0) {
		lkpi_rpm_barrier_locked(e);
		e->last_status = e->status;
	}
out:
	mtx_unlock(&e->mtx);
}

void
pm_runtime_enable(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	if (e->disable_depth == 0)
		dev_warn(dev, "Unbalanced %s!\n", __func__);
	else if (--e->disable_depth == 0) {
		e->last_status = RPM_INVALID;
		e->accounting_ts = lkpi_rpm_now();
		if (e->status == RPM_SUSPENDED && !e->ignore_children &&
		    atomic_load_int(&e->child_count) > 0)
			dev_warn(dev, "Enabling runtime PM for inactive "
			    "device with active children\n");
	}
	mtx_unlock(&e->mtx);
}

static void
lkpi_rpm_teardown_cb(void *arg)
{
	struct device *dev = arg;

	__pm_runtime_use_autosuspend(dev, false);
	__pm_runtime_disable(dev, true);
}

int
devm_pm_runtime_enable(struct device *dev)
{
	int error;

	pm_runtime_enable(dev);
	error = devm_add_action_or_reset(dev, lkpi_rpm_teardown_cb, dev);
	return (error);
}

void
pm_runtime_forbid(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	if (e->runtime_auto) {
		e->runtime_auto = false;
		atomic_inc(&dev->power.usage_count);
		lkpi_rpm_resume(e, 0);
	}
	mtx_unlock(&e->mtx);
}

void
pm_runtime_allow(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	if (!e->runtime_auto) {
		e->runtime_auto = true;
		if (lkpi_rpm_drop_usage(dev) == 0)
			lkpi_rpm_idle(e, RPM_AUTO | RPM_ASYNC);
	}
	mtx_unlock(&e->mtx);
}

void
pm_runtime_no_callbacks(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	e->no_callbacks = true;
	mtx_unlock(&e->mtx);
}

void
pm_runtime_irq_safe(struct device *dev)
{
	/* Callbacks always run in a context that may sleep. */
}

void
pm_suspend_ignore_children(struct device *dev, bool enable)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	e->ignore_children = enable;
	mtx_unlock(&e->mtx);
}

/* After a change of the autosuspend settings (mutex held). */
static void
lkpi_rpm_update_autosuspend(struct lkpi_rpm *e, int old_delay, bool old_use)
{
	bool prevented, was_prevented;

	prevented = e->use_autosuspend && e->autosuspend_delay < 0;
	was_prevented = old_use && old_delay < 0;
	if (prevented) {
		if (!was_prevented) {
			atomic_inc(&e->dev->power.usage_count);
			lkpi_rpm_resume(e, 0);
		}
	} else {
		if (was_prevented)
			atomic_dec(&e->dev->power.usage_count);
		lkpi_rpm_idle(e, RPM_AUTO);
	}
}

void
pm_runtime_set_autosuspend_delay(struct device *dev, int delay)
{
	struct lkpi_rpm *e;
	int old_delay;
	bool old_use;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	old_delay = e->autosuspend_delay;
	old_use = e->use_autosuspend;
	atomic_store_int(&e->autosuspend_delay, delay);
	lkpi_rpm_update_autosuspend(e, old_delay, old_use);
	mtx_unlock(&e->mtx);
}

void
__pm_runtime_use_autosuspend(struct device *dev, bool use)
{
	struct lkpi_rpm *e;
	int old_delay;
	bool old_use;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	old_delay = e->autosuspend_delay;
	old_use = e->use_autosuspend;
	e->use_autosuspend = use;
	lkpi_rpm_update_autosuspend(e, old_delay, old_use);
	mtx_unlock(&e->mtx);
}

u64
pm_runtime_autosuspend_expiration(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	return (e != NULL ? lkpi_rpm_expiration(e) : 0);
}

/*
 * May be called in any context: without an entry (runtime PM never set up
 * for the device) the time is not recorded; it only matters once
 * autosuspend is used, which creates the entry.
 */
void
pm_runtime_mark_last_busy(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	if (e != NULL)
		atomic_store_64(&e->last_busy, lkpi_rpm_now());
}

enum rpm_status
lkpi_pm_runtime_status(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	return (e != NULL ? e->status : RPM_SUSPENDED);
}

bool
pm_runtime_enabled(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	return (e != NULL && e->disable_depth == 0);
}

bool
pm_runtime_suspended(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	return (e != NULL && e->status == RPM_SUSPENDED &&
	    e->disable_depth == 0);
}

bool
pm_runtime_active(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	return (e == NULL || e->status == RPM_ACTIVE || e->disable_depth != 0);
}

bool
pm_runtime_status_suspended(struct device *dev)
{
	return (lkpi_pm_runtime_status(dev) == RPM_SUSPENDED);
}

bool
pm_runtime_has_no_callbacks(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	return (e != NULL && e->no_callbacks);
}

static u64
lkpi_rpm_time(struct device *dev, bool suspended)
{
	struct lkpi_rpm *e;
	u64 t;

	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return (0);
	mtx_lock(&e->mtx);
	lkpi_rpm_account(e);
	t = suspended ? e->suspended_time : e->active_time;
	mtx_unlock(&e->mtx);
	return (t);
}

u64
pm_runtime_active_time(struct device *dev)
{
	return (lkpi_rpm_time(dev, false));
}

u64
pm_runtime_suspended_time(struct device *dev)
{
	return (lkpi_rpm_time(dev, true));
}

/*
 * Bus layer: the PCI code of linuxkpi registers bus-level runtime PM
 * callbacks that forward transitions to the driver's PM operations.
 */
void
lkpi_pm_runtime_set_bus_ops(struct device *dev, const struct dev_pm_ops *ops)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_get(dev);
	if (e == NULL)
		return;
	mtx_lock(&e->mtx);
	e->bus_ops = ops;
	mtx_unlock(&e->mtx);
}

/*
 * The device is being released (linux_dev_release()): nobody may use it
 * any more. Stop the timer and the request, free the entry.
 */
void
lkpi_pm_runtime_release(struct device *dev)
{
	struct lkpi_rpm *e;

	e = lkpi_rpm_find(dev);
	if (e == NULL)
		return;
	rm_wlock(&lkpi_rpm_lock);
	TAILQ_REMOVE(&lkpi_rpm_hash[lkpi_rpm_hash_of(dev)], e, link);
	rm_wunlock(&lkpi_rpm_lock);

	callout_drain(&e->timer);
	if (taskqueue_cancel(lkpi_rpm_tq, &e->task, NULL) != 0)
		taskqueue_drain(lkpi_rpm_tq, &e->task);
	KASSERT(e->status != RPM_SUSPENDING && e->status != RPM_RESUMING,
	    ("%s: device %p released during a transition", __func__, dev));
	cv_destroy(&e->cv);
	mtx_destroy(&e->mtx);
	free(e, M_LKPI_RPM);
}

/*
 * power/ sysfs attributes created once per device by
 * lkpi_pm_runtime_add_sysfs(), from a context that may sleep (sysctl), on a kobject of linux_dev_ktype
 * already in the sysctl tree; the PCI code of linuxkpi does it at attach.
 * They are removed with the kobject's sysctl tree, before the device is
 * released, and need no entry: without one they show the initial state.
 */
static ssize_t
control_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct lkpi_rpm *e = lkpi_rpm_find(dev);

	return (sysfs_emit(buf, "%s\n",
	    e == NULL || e->runtime_auto ? "auto" : "on"));
}

static ssize_t
control_store(struct device *dev, struct device_attribute *attr,
    const char *buf, size_t n)
{
	if (sysfs_streq(buf, "auto"))
		pm_runtime_allow(dev);
	else if (sysfs_streq(buf, "on"))
		pm_runtime_forbid(dev);
	else
		return (-EINVAL);
	return (n);
}

static ssize_t
runtime_status_show(struct device *dev, struct device_attribute *attr,
    char *buf)
{
	struct lkpi_rpm *e = lkpi_rpm_find(dev);
	const char *s;

	if (e == NULL || e->disable_depth > 0) {
		if (e != NULL && e->runtime_error != 0)
			s = "error";
		else
			s = "unsupported";
	} else if (e->runtime_error != 0)
		s = "error";
	else {
		switch (e->status) {
		case RPM_SUSPENDED:
			s = "suspended";
			break;
		case RPM_SUSPENDING:
			s = "suspending";
			break;
		case RPM_RESUMING:
			s = "resuming";
			break;
		case RPM_ACTIVE:
			s = "active";
			break;
		default:
			return (-EIO);
		}
	}
	return (sysfs_emit(buf, "%s\n", s));
}

static ssize_t
autosuspend_delay_ms_show(struct device *dev, struct device_attribute *attr,
    char *buf)
{
	struct lkpi_rpm *e = lkpi_rpm_find(dev);

	if (e == NULL || !e->use_autosuspend)
		return (-EIO);
	return (sysfs_emit(buf, "%d\n", e->autosuspend_delay));
}

static ssize_t
autosuspend_delay_ms_store(struct device *dev, struct device_attribute *attr,
    const char *buf, size_t n)
{
	struct lkpi_rpm *e = lkpi_rpm_find(dev);
	long delay;

	if (e == NULL || !e->use_autosuspend)
		return (-EIO);
	if (kstrtol(buf, 10, &delay) != 0 || delay != (int)delay)
		return (-EINVAL);
	pm_runtime_set_autosuspend_delay(dev, (int)delay);
	return (n);
}

static ssize_t
runtime_active_time_show(struct device *dev, struct device_attribute *attr,
    char *buf)
{
	return (sysfs_emit(buf, "%ju\n",
	    (uintmax_t)(pm_runtime_active_time(dev) / 1000000)));
}

static ssize_t
runtime_suspended_time_show(struct device *dev,
    struct device_attribute *attr, char *buf)
{
	return (sysfs_emit(buf, "%ju\n",
	    (uintmax_t)(pm_runtime_suspended_time(dev) / 1000000)));
}

static DEVICE_ATTR_RW(control);
static DEVICE_ATTR_RO(runtime_status);
static DEVICE_ATTR_RW(autosuspend_delay_ms);
static DEVICE_ATTR_RO(runtime_active_time);
static DEVICE_ATTR_RO(runtime_suspended_time);

static struct attribute *lkpi_rpm_attrs[] = {
	&dev_attr_control.attr,
	&dev_attr_runtime_status.attr,
	&dev_attr_autosuspend_delay_ms.attr,
	&dev_attr_runtime_active_time.attr,
	&dev_attr_runtime_suspended_time.attr,
	NULL
};

static const struct attribute_group lkpi_rpm_attr_group = {
	.name = "power",
	.attrs = lkpi_rpm_attrs,
};

int
lkpi_pm_runtime_add_sysfs(struct device *dev)
{
	struct kobject *kobj = &dev->kobj;

	/* Only devices of linux_dev_ktype have device_attribute handlers. */
	if (kobj->oidp == NULL || kobj->ktype != &linux_dev_ktype)
		return (-EINVAL);
	return (sysfs_create_group(kobj, &lkpi_rpm_attr_group));
}

static void
lkpi_rpm_init(void *arg __unused)
{
	int i;

	for (i = 0; i < LKPI_RPM_HASH_SIZE; i++)
		TAILQ_INIT(&lkpi_rpm_hash[i]);
	rm_init(&lkpi_rpm_lock, "lkpi_rpm table");
	lkpi_rpm_tq = taskqueue_create("lkpi_rpm_tq", M_WAITOK,
	    taskqueue_thread_enqueue, &lkpi_rpm_tq);
	taskqueue_start_threads(&lkpi_rpm_tq, 2, PWAIT, "lkpi_rpm");
}
SYSINIT(lkpi_rpm, SI_SUB_DRIVERS, SI_ORDER_FIRST, lkpi_rpm_init, NULL);

/*
 * Devices that are never released (linux_root_device, the parent of the
 * PCI devices) keep their entry until linuxkpi is unloaded.
 */
static void
lkpi_rpm_uninit(void *arg __unused)
{
	struct lkpi_rpm *e;
	int i;

	for (i = 0; i < LKPI_RPM_HASH_SIZE; i++) {
		while ((e = TAILQ_FIRST(&lkpi_rpm_hash[i])) != NULL)
			lkpi_pm_runtime_release(e->dev);
	}
	taskqueue_free(lkpi_rpm_tq);
	rm_destroy(&lkpi_rpm_lock);
}
SYSUNINIT(lkpi_rpm, SI_SUB_DRIVERS, SI_ORDER_FIRST, lkpi_rpm_uninit, NULL);
