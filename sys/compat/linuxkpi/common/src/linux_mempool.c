/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Preallocated object-reserve pools for the <linux/mempool.h> API on FreeBSD.
 *
 * Allocation order: attempt the backing allocator in non-blocking mode first,
 * fall back to the preallocated reserve if that fails, and only when the
 * reserve is empty and the caller allows sleeping retry with the caller's GFP
 * flags before waiting on the pool waitqueue for a returned object.
 *
 * Under FreeBSD, M_WAITOK allocations from malloc(9) cannot fail, so the
 * reserve primarily serves M_NOWAIT callers and custom backing allocators
 * that may still return NULL in sleepable context.
 */

#include <sys/param.h>
#include <sys/systm.h>

#include <linux/kernel.h>
#include <linux/mempool.h>
#include <linux/slab.h>

static gfp_t
lkpi_mempool_nonblocking_gfp(gfp_t flags)
{

	return ((flags & ~M_WAITOK) | M_NOWAIT);
}

static void
lkpi_mempool_push(mempool_t *mp, void *item)
{

	KASSERT(mp->curr_nr < mp->min_nr,
	    ("%s: mempool %p reserve overflow (%d/%d)",
	    __func__, mp, mp->curr_nr, mp->min_nr));
	mp->lkpi_slots[mp->curr_nr] = item;
	mp->curr_nr++;
}

static void *
lkpi_mempool_pop(mempool_t *mp)
{

	KASSERT(mp->curr_nr > 0,
	    ("%s: mempool %p reserve underflow", __func__, mp));
	mp->curr_nr--;
	return (mp->lkpi_slots[mp->curr_nr]);
}

static int
lkpi_mempool_populate(mempool_t *mp)
{
	void *item;

	for (; mp->curr_nr < mp->min_nr; ) {
		item = mp->lkpi_alloc(GFP_KERNEL, mp->pool_data);
		if (item == NULL)
			return (-ENOMEM);
		lkpi_mempool_push(mp, item);
	}
	return (0);
}

void
linuxkpi_mempool_exit(mempool_t *mp)
{
	void *item;

	while (mp->curr_nr > 0) {
		item = lkpi_mempool_pop(mp);
		mp->lkpi_free(item, mp->pool_data);
	}
	kfree(mp->lkpi_slots);
	mp->lkpi_slots = NULL;
}

int
linuxkpi_mempool_init(mempool_t *mp, int min_nr, mempool_alloc_t *alloc_fn,
    mempool_free_t *free_fn, void *pool_data)
{
	size_t nslots;
	int err;

	memset(mp, 0, sizeof(*mp));
	/* Allocate at least one slot so mempool_initialized() holds for min_nr == 0. */
	nslots = (size_t)MAX(min_nr, 1);
	mp->lkpi_slots = kmalloc_array(nslots, sizeof(void *), GFP_KERNEL);
	if (mp->lkpi_slots == NULL)
		return (-ENOMEM);

	mp->lkpi_alloc = alloc_fn;
	mp->lkpi_free = free_fn;
	mp->pool_data = pool_data;
	mp->min_nr = min_nr;
	spin_lock_init(&mp->lkpi_lock);
	init_waitqueue_head(&mp->wait);

	err = lkpi_mempool_populate(mp);
	if (err != 0) {
		linuxkpi_mempool_exit(mp);
		return (err);
	}
	return (0);
}

mempool_t *
linuxkpi_mempool_create(int min_nr, mempool_alloc_t *alloc_fn,
    mempool_free_t *free_fn, void *pool_data)
{
	mempool_t *mp;
	int err;

	mp = kzalloc(sizeof(*mp), GFP_KERNEL);
	if (mp == NULL)
		return (NULL);
	err = linuxkpi_mempool_init(mp, min_nr, alloc_fn, free_fn, pool_data);
	if (err != 0) {
		kfree(mp);
		return (NULL);
	}
	return (mp);
}

void
linuxkpi_mempool_destroy(mempool_t *mp)
{

	if (mp == NULL)
		return;
	linuxkpi_mempool_exit(mp);
	kfree(mp);
}

void *
linuxkpi_mempool_alloc_preallocated(mempool_t *mp)
{
	void *item;

	item = NULL;
	spin_lock(&mp->lkpi_lock);
	if (mp->curr_nr > 0)
		item = lkpi_mempool_pop(mp);
	spin_unlock(&mp->lkpi_lock);
	return (item);
}

void *
linuxkpi_mempool_alloc(mempool_t *mp, gfp_t flags)
{
	void *item;
	gfp_t try_flags;
	bool can_sleep;

	can_sleep = gfpflags_allow_blocking(flags);
	try_flags = lkpi_mempool_nonblocking_gfp(flags);
	for (;;) {
		item = mp->lkpi_alloc(try_flags, mp->pool_data);
		if (item != NULL)
			return (item);

		item = linuxkpi_mempool_alloc_preallocated(mp);
		if (item != NULL)
			return (item);

		if (!can_sleep)
			return (NULL);

		/*
		 * Retry once using the caller's original sleepable GFP mask
		 * before blocking on a returned reserve element.
		 */
		if (try_flags != flags) {
			try_flags = flags;
			continue;
		}
		wait_event_timeout(mp->wait, READ_ONCE(mp->curr_nr) > 0,
		    5 * HZ);
	}
}

void
linuxkpi_mempool_free(void *item, mempool_t *mp)
{
	bool stored;

	if (item == NULL)
		return;

	stored = false;
	if (READ_ONCE(mp->curr_nr) < mp->min_nr) {
		spin_lock(&mp->lkpi_lock);
		if (mp->curr_nr < mp->min_nr) {
			lkpi_mempool_push(mp, item);
			stored = true;
		}
		spin_unlock(&mp->lkpi_lock);
	}
	if (stored) {
		wake_up(&mp->wait);
		return;
	}
	mp->lkpi_free(item, mp->pool_data);
}

void *
linuxkpi_mempool_alloc_slab(gfp_t flags, void *pool_data)
{

	return (kmem_cache_alloc(pool_data, flags));
}

void
linuxkpi_mempool_free_slab(void *item, void *pool_data)
{

	kmem_cache_free(pool_data, item);
}

void *
linuxkpi_mempool_kmalloc(gfp_t flags, void *pool_data)
{

	return (kmalloc((size_t)(uintptr_t)pool_data, flags));
}

void
linuxkpi_mempool_kfree(void *item, void *pool_data __unused)
{

	kfree(item);
}

void *
linuxkpi_mempool_kvmalloc(gfp_t flags, void *pool_data)
{

	return (kvmalloc((size_t)(uintptr_t)pool_data, flags));
}

void
linuxkpi_mempool_kvfree(void *item, void *pool_data __unused)
{

	kvfree(item);
}
