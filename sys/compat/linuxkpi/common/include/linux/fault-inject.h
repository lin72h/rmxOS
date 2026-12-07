/*
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef	_LINUXKPI_LINUX_FAULT_INJECT_H_
#define	_LINUXKPI_LINUX_FAULT_INJECT_H_

#include <linux/err.h>
#include <linux/errno.h>
#include <linux/types.h>

/*
 * Provides the <linux/fault-inject.h> API.
 *
 * FreeBSD LinuxKPI does not implement kernel fault injection: every fault
 * predicate unconditionally returns false/0 and debugfs attribute creation
 * returns ERR_PTR(-ENODEV).
 */

struct dentry;
struct kmem_cache;

struct fault_config {
};

struct fault_attr {
};

#define	DECLARE_FAULT_ATTR(sym)		struct fault_attr sym = {}

static inline void
fault_config_init(struct fault_config *cfg __unused,
    const char *label __unused)
{

}

static inline bool
should_fail_alloc_page(gfp_t mask __unused, unsigned int order __unused)
{

	return (false);
}

static inline int
should_failslab(struct kmem_cache *cache __unused, gfp_t mask __unused)
{

	return (0);
}

static inline struct dentry *
fault_create_debugfs_attr(const char *label __unused,
    struct dentry *dir __unused, struct fault_attr *fa __unused)
{

	return (ERR_PTR(-ENODEV));
}

static inline bool
should_fail(struct fault_attr *fa __unused, ssize_t len __unused)
{

	return (false);
}

static inline bool
should_fail_ex(struct fault_attr *fa __unused, ssize_t len __unused,
    int flags __unused)
{

	return (false);
}

static inline int
setup_fault_attr(struct fault_attr *fa __unused, char *arg __unused)
{

	/* Boot option handlers report failure by returning 0. */
	return (0);
}

#endif	/* _LINUXKPI_LINUX_FAULT_INJECT_H_ */
