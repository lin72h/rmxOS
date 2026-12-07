/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 Defenso
 */

#ifndef _LINUXKPI_LINUX_MEMREMAP_H_
#define	_LINUXKPI_LINUX_MEMREMAP_H_

#include <linux/mm.h>

/*
 * Linux include/linux/memremap.h. FreeBSD has no device memory with
 * struct pages owned by a driver (ZONE_DEVICE): no page is device private
 * or device coherent.
 */
static inline bool
is_device_private_page(const struct page *page)
{
	return (false);
}

static inline bool
is_device_coherent_page(const struct page *page)
{
	return (false);
}

#endif /* _LINUXKPI_LINUX_MEMREMAP_H_ */
