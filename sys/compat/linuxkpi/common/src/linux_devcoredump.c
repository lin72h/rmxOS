/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 Defenso
 */

/*
 * Provides the <linux/devcoredump.h> device coredump API on FreeBSD.
 *
 * A driver submits a snapshot of a failed device via dev_coredumpm() and
 * friends; user space reads it, and the snapshot is freed when written to,
 * when its timeout expires, or via dev_coredump_put().  Because FreeBSD
 * LinuxKPI has no sysfs, the dump is exposed under the device kobject's
 * sysctl tree as "devcoredump.data" (sys.device.<name>.devcoredump.data),
 * read with "sysctl -b" and freed by writing anything to it.  At most one
 * dump is active per device; any subsequent submission while one is active
 * is freed immediately.
 */

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/kernel.h>
#include <sys/lock.h>
#include <sys/malloc.h>
#include <sys/mutex.h>
#include <sys/queue.h>
#include <sys/sysctl.h>
#include <sys/taskqueue.h>

#include <linux/device.h>
#include <linux/devcoredump.h>
#include <linux/vmalloc.h>

static MALLOC_DEFINE(M_LKPI_DEVCD, "lkpi_devcd", "LinuxKPI device coredumps");

#define	LKPI_DEVCD_CHUNK	(64 * 1024)

struct lkpi_devcd {
	TAILQ_ENTRY(lkpi_devcd) entry;
	struct device		*dev;
	void			*data;
	size_t			datalen;
	ssize_t			(*read)(char *, loff_t, size_t, void *, size_t);
	void			(*free)(void *);
	struct sysctl_ctx_list	ctx;
	struct timeout_task	del_task;
	bool			deleting;
};

static TAILQ_HEAD(, lkpi_devcd) lkpi_devcd_head =
    TAILQ_HEAD_INITIALIZER(lkpi_devcd_head);
static struct mtx lkpi_devcd_mtx;
MTX_SYSINIT(lkpi_devcd_mtx, &lkpi_devcd_mtx, "lkpi devcd", MTX_DEF);

/*
 * Free a dump removed from the list: its sysctl nodes, then the data. The
 * callout of del_task must not be armed or running any more: the structure
 * that holds it is freed.
 */
static void
lkpi_devcd_destroy(struct lkpi_devcd *cd)
{
	callout_drain(&cd->del_task.c);
	/* Waits for a running handler of the node (sysctl lock). */
	sysctl_ctx_free(&cd->ctx);
	cd->free(cd->data);
	free(cd, M_LKPI_DEVCD);
}

/* Timeout, or write to the data node: remove the dump if still listed. */
static void
lkpi_devcd_del_task(void *arg, int pending __unused)
{
	struct lkpi_devcd *cd = arg;

	mtx_lock(&lkpi_devcd_mtx);
	if (cd->deleting) {
		/* dev_coredump_put() owns it. */
		mtx_unlock(&lkpi_devcd_mtx);
		return;
	}
	cd->deleting = true;
	TAILQ_REMOVE(&lkpi_devcd_head, cd, entry);
	mtx_unlock(&lkpi_devcd_mtx);
	lkpi_devcd_destroy(cd);
}

static int
lkpi_devcd_data_sysctl(SYSCTL_HANDLER_ARGS)
{
	struct lkpi_devcd *cd = arg1;
	char *buf;
	loff_t off;
	ssize_t n;
	int error;

	if (req->newptr != NULL) {
		/*
		 * Writing frees the dump, deferred off the sysctl handler
		 * (a node cannot be torn down by its own handler).  The timeout
		 * armed: taskqueue_enqueue_timeout(..., 0) would queue the
		 * task and leave the callout armed in the structure the task
		 * frees (panic in callout_process() on 2026-11-18). Stop the
		 * callout, then queue the task; lkpi_devcd_destroy() drains
		 * the callout in case it was firing.
		 */
		taskqueue_cancel_timeout(taskqueue_thread, &cd->del_task, NULL);
		taskqueue_enqueue(taskqueue_thread, &cd->del_task.t);
		return (0);
	}

	/*
	 * Stream the dump through the driver's read method. With no old
	 * buffer, SYSCTL_OUT() only counts: the same loop gives the size.
	 */
	buf = malloc(LKPI_DEVCD_CHUNK, M_LKPI_DEVCD, M_WAITOK);
	error = 0;
	for (off = 0;; off += n) {
		n = cd->read(buf, off, LKPI_DEVCD_CHUNK, cd->data,
		    cd->datalen);
		if (n <= 0) {
			if (n < 0)
				error = -n;
			break;
		}
		error = SYSCTL_OUT(req, buf, n);
		if (error != 0)
			break;
	}
	free(buf, M_LKPI_DEVCD);
	return (error);
}

void
dev_coredumpm_timeout(struct device *dev, struct module *owner __unused,
    void *data, size_t datalen, gfp_t gfp,
    ssize_t (*read)(char *buffer, loff_t offset, size_t count, void *data,
    size_t datalen), void (*freefn)(void *data), unsigned long timeout)
{
	struct sysctl_oid *node;
	struct lkpi_devcd *cd, *it;

	if (dev == NULL || dev->kobj.oidp == NULL)
		goto drop;
	cd = malloc(sizeof(*cd), M_LKPI_DEVCD,
	    ((gfp & M_NOWAIT) != 0 ? M_NOWAIT : M_WAITOK) | M_ZERO);
	if (cd == NULL)
		goto drop;
	cd->dev = dev;
	cd->data = data;
	cd->datalen = datalen;
	cd->read = read;
	cd->free = freefn;
	TIMEOUT_TASK_INIT(taskqueue_thread, &cd->del_task, 0,
	    lkpi_devcd_del_task, cd);

	/* Keep at most one active dump per device: retain the first one. */
	mtx_lock(&lkpi_devcd_mtx);
	TAILQ_FOREACH(it, &lkpi_devcd_head, entry) {
		if (it->dev == dev)
			break;
	}
	if (it != NULL) {
		mtx_unlock(&lkpi_devcd_mtx);
		free(cd, M_LKPI_DEVCD);
		goto drop;
	}
	TAILQ_INSERT_TAIL(&lkpi_devcd_head, cd, entry);
	mtx_unlock(&lkpi_devcd_mtx);

	sysctl_ctx_init(&cd->ctx);
	node = SYSCTL_ADD_NODE(&cd->ctx, SYSCTL_CHILDREN(dev->kobj.oidp),
	    OID_AUTO, "devcoredump", CTLFLAG_RD | CTLFLAG_MPSAFE, NULL,
	    "device coredump");
	if (node != NULL)
		SYSCTL_ADD_PROC(&cd->ctx, SYSCTL_CHILDREN(node), OID_AUTO,
		    "data", CTLTYPE_OPAQUE | CTLFLAG_RW | CTLFLAG_MPSAFE, cd, 0,
		    lkpi_devcd_data_sysctl, "",
		    "device coredump (read it; write to free it)");
	taskqueue_enqueue_timeout(taskqueue_thread, &cd->del_task,
	    timeout > INT_MAX ? INT_MAX : (int)timeout);
	return;
drop:
	freefn(data);
}

void
dev_coredumpm(struct device *dev, struct module *owner, void *data,
    size_t datalen, gfp_t gfp,
    ssize_t (*read)(char *buffer, loff_t offset, size_t count, void *data,
    size_t datalen), void (*freefn)(void *data))
{
	dev_coredumpm_timeout(dev, owner, data, datalen, gfp, read, freefn,
	    DEVCD_TIMEOUT);
}

static ssize_t
lkpi_devcd_readv(char *buffer, loff_t offset, size_t count, void *data,
    size_t datalen)
{
	if (offset < 0 || (size_t)offset >= datalen)
		return (0);
	if (count > datalen - offset)
		count = datalen - offset;
	memcpy(buffer, (char *)data + offset, count);
	return (count);
}

static void
lkpi_devcd_freev(void *data)
{
	vfree(data);
}

void
dev_coredumpv(struct device *dev, void *data, size_t datalen, gfp_t gfp)
{
	dev_coredumpm(dev, NULL, data, datalen, gfp, lkpi_devcd_readv,
	    lkpi_devcd_freev);
}

/* Remove the dump of a device, if any (driver removal). */
void
dev_coredump_put(struct device *dev)
{
	struct lkpi_devcd *cd;

	mtx_lock(&lkpi_devcd_mtx);
	TAILQ_FOREACH(cd, &lkpi_devcd_head, entry) {
		if (cd->dev == dev && !cd->deleting)
			break;
	}
	if (cd == NULL) {
		mtx_unlock(&lkpi_devcd_mtx);
		return;
	}
	cd->deleting = true;
	TAILQ_REMOVE(&lkpi_devcd_head, cd, entry);
	mtx_unlock(&lkpi_devcd_mtx);
	/* The task may run but sees "deleting": wait for it, then free. */
	while (taskqueue_cancel_timeout(taskqueue_thread, &cd->del_task,
	    NULL) != 0)
		taskqueue_drain_timeout(taskqueue_thread, &cd->del_task);
	lkpi_devcd_destroy(cd);
}
