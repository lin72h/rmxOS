/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Provides the <linux/mempool.h> API on FreeBSD: fixed-reserve object pools
 * backed by a caller-supplied allocator, slab cache, kmalloc, or kvmalloc.
 * NUMA-scoped constructors, page pools, and mempool_resize() are not
 * implemented.
 */

#ifndef	_LINUXKPI_LINUX_MEMPOOL_H_
#define	_LINUXKPI_LINUX_MEMPOOL_H_

#include <linux/compiler.h>
#include <linux/gfp.h>
#include <linux/spinlock.h>
#include <linux/types.h>
#include <linux/wait.h>

struct linux_kmem_cache;

typedef void (mempool_free_t)(void *, void *);
typedef void *(mempool_alloc_t)(gfp_t, void *);

struct mempool_s {
	wait_queue_head_t	wait;
	void			*pool_data;
	void			**lkpi_slots;
	mempool_free_t		*lkpi_free;
	mempool_alloc_t		*lkpi_alloc;
	spinlock_t		lkpi_lock;
	int			curr_nr;	/* cached items in lkpi_slots */
	int			min_nr;		/* target reserve capacity */
};
typedef struct mempool_s mempool_t;

void *linuxkpi_mempool_alloc(mempool_t *, gfp_t);
void *linuxkpi_mempool_alloc_preallocated(mempool_t *);
mempool_t *linuxkpi_mempool_create(int, mempool_alloc_t *, mempool_free_t *,
    void *);
void linuxkpi_mempool_destroy(mempool_t *);
void linuxkpi_mempool_exit(mempool_t *);
void linuxkpi_mempool_free(void *, mempool_t *);
int linuxkpi_mempool_init(mempool_t *, int, mempool_alloc_t *,
    mempool_free_t *, void *);

void *linuxkpi_mempool_alloc_slab(gfp_t, void *);
void linuxkpi_mempool_free_slab(void *, void *);
void *linuxkpi_mempool_kmalloc(gfp_t, void *);
void linuxkpi_mempool_kfree(void *, void *);
void *linuxkpi_mempool_kvmalloc(gfp_t, void *);
void linuxkpi_mempool_kvfree(void *, void *);

#define	mempool_alloc(pool, gfp)	linuxkpi_mempool_alloc((pool), (gfp))
#define	mempool_alloc_preallocated(pool)				\
	linuxkpi_mempool_alloc_preallocated(pool)
#define	mempool_create(...)		linuxkpi_mempool_create(__VA_ARGS__)
#define	mempool_destroy(pool)		linuxkpi_mempool_destroy(pool)
#define	mempool_exit(pool)		linuxkpi_mempool_exit(pool)
#define	mempool_free(element, pool)	linuxkpi_mempool_free((element), (pool))
#define	mempool_init(...)		linuxkpi_mempool_init(__VA_ARGS__)

#define	mempool_alloc_slab	linuxkpi_mempool_alloc_slab
#define	mempool_free_slab	linuxkpi_mempool_free_slab
#define	mempool_kmalloc		linuxkpi_mempool_kmalloc
#define	mempool_kfree		linuxkpi_mempool_kfree
#define	mempool_kvmalloc	linuxkpi_mempool_kvmalloc
#define	mempool_kvfree		linuxkpi_mempool_kvfree

static inline bool
mempool_is_saturated(mempool_t *mp)
{

	return (READ_ONCE(mp->curr_nr) >= mp->min_nr);
}

static inline bool
mempool_initialized(mempool_t *mp)
{

	return (mp->lkpi_slots != NULL);
}

static inline int
mempool_init_kmalloc_pool(mempool_t *mp, int reserve, size_t nbytes)
{

	return (linuxkpi_mempool_init(mp, reserve, linuxkpi_mempool_kmalloc,
	    linuxkpi_mempool_kfree, (void *)(uintptr_t)nbytes));
}

static inline mempool_t *
mempool_create_kmalloc_pool(int reserve, size_t nbytes)
{

	return (linuxkpi_mempool_create(reserve, linuxkpi_mempool_kmalloc,
	    linuxkpi_mempool_kfree, (void *)(uintptr_t)nbytes));
}

static inline int
mempool_init_slab_pool(mempool_t *mp, int reserve,
    struct linux_kmem_cache *cache)
{

	return (linuxkpi_mempool_init(mp, reserve, linuxkpi_mempool_alloc_slab,
	    linuxkpi_mempool_free_slab, (void *)cache));
}

static inline mempool_t *
mempool_create_slab_pool(int reserve, struct linux_kmem_cache *cache)
{

	return (linuxkpi_mempool_create(reserve, linuxkpi_mempool_alloc_slab,
	    linuxkpi_mempool_free_slab, (void *)cache));
}

static inline int
mempool_init_kvmalloc_pool(mempool_t *mp, int reserve, size_t nbytes)
{

	return (linuxkpi_mempool_init(mp, reserve, linuxkpi_mempool_kvmalloc,
	    linuxkpi_mempool_kvfree, (void *)(uintptr_t)nbytes));
}

static inline mempool_t *
mempool_create_kvmalloc_pool(int reserve, size_t nbytes)
{

	return (linuxkpi_mempool_create(reserve, linuxkpi_mempool_kvmalloc,
	    linuxkpi_mempool_kvfree, (void *)(uintptr_t)nbytes));
}

#endif	/* _LINUXKPI_LINUX_MEMPOOL_H_ */
