/*-
 * Copyright (c) 2010 Isilon Systems, Inc.
 * Copyright (c) 2016 Matt Macy (mmacy@nextbsd.org)
 * Copyright (c) 2017 Mellanox Technologies, Ltd.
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

#ifndef _LINUXKPI_ASM_SET_MEMORY_H_
#define	_LINUXKPI_ASM_SET_MEMORY_H_

#include <linux/page.h>

/*
 * Linux writes back and invalidates the CPU caches when memory becomes
 * uncached or write-combining (arch/x86/mm/pat/set_memory.c, cpa_flush()):
 * a device that does not snoop the CPU caches (a GPU using an uncached or
 * non-coherent mapping) must not find dirty lines written back over its own
 * writes later. pmap_change_attr() and pmap_page_set_memattr() do not
 * flush on CPUs with self-snoop (pmap_invalidate_cache_range()), which only
 * keeps the CPU coherent with itself; pmap_invalidate_cache_pages() and
 * pmap_force_invalidate_cache_range() are meant for pages moving to another
 * cache domain (amd64/pmap.c).
 */
static inline void
lkpi_set_memory_flush_pages(struct page **pages, int count)
{
#if defined(__amd64__) || defined(__i386__)
	pmap_invalidate_cache_pages(pages, count);
#endif
}

static inline void
lkpi_set_memory_flush_range(unsigned long addr, vm_size_t len)
{
#if defined(__amd64__) || defined(__i386__)
	pmap_force_invalidate_cache_range(addr, addr + len);
#endif
}

/* Flush the numpages contiguous pages starting at page. */
static inline void
lkpi_set_memory_flush_block(struct page *page, int numpages)
{
	struct page *p;
	int i;

	for (i = 0; i < numpages; i++) {
		p = page + i;
		lkpi_set_memory_flush_pages(&p, 1);
	}
}

static inline int
set_memory_uc(unsigned long addr, int numpages)
{
	vm_size_t len;
	int error;

	len = (vm_size_t)numpages << PAGE_SHIFT;
	error = pmap_change_attr(addr, len, VM_MEMATTR_UNCACHEABLE);
	if (error == 0)
		lkpi_set_memory_flush_range(addr, len);
	return (-error);
}

static inline int
set_memory_wc(unsigned long addr, int numpages)
{
#ifdef VM_MEMATTR_WRITE_COMBINING
	vm_size_t len;
	int error;

	len = (vm_size_t)numpages << PAGE_SHIFT;
	error = pmap_change_attr(addr, len, VM_MEMATTR_WRITE_COMBINING);
	if (error == 0)
		lkpi_set_memory_flush_range(addr, len);
	return (-error);
#else
	return (set_memory_uc(addr, numpages));
#endif
}

static inline int
set_memory_wb(unsigned long addr, int numpages)
{
	vm_size_t len;

	len = (vm_size_t)numpages << PAGE_SHIFT;
	return (-pmap_change_attr(addr, len, VM_MEMATTR_WRITE_BACK));
}

static inline int
set_pages_uc(struct page *page, int numpages)
{
	int error;

	error = lkpi_set_pages_attr(page, numpages, VM_MEMATTR_UNCACHEABLE);
	if (error == 0)
		lkpi_set_memory_flush_block(page, numpages);
	return (error);
}

static inline int
set_pages_wc(struct page *page, int numpages)
{
#ifdef VM_MEMATTR_WRITE_COMBINING
	int error;

	error = lkpi_set_pages_attr(page, numpages, VM_MEMATTR_WRITE_COMBINING);
	if (error == 0)
		lkpi_set_memory_flush_block(page, numpages);
	return (error);
#else
	return (set_pages_uc(page, numpages));
#endif
}

static inline int
set_pages_wb(struct page *page, int numpages)
{
	return (lkpi_set_pages_attr(page, numpages, VM_MEMATTR_WRITE_BACK));
}

static inline int
set_pages_array_wb(struct page **pages, int addrinarray)
{
	int i;

	for (i = 0; i < addrinarray; i++)
		set_pages_wb(pages[i], 1);
	return (0);
}

static inline int
set_pages_array_wc(struct page **pages, int addrinarray)
{
	int i;

	for (i = 0; i < addrinarray; i++)
#ifdef VM_MEMATTR_WRITE_COMBINING
		pmap_page_set_memattr(pages[i], VM_MEMATTR_WRITE_COMBINING);
#else
		pmap_page_set_memattr(pages[i], VM_MEMATTR_UNCACHEABLE);
#endif
	lkpi_set_memory_flush_pages(pages, addrinarray);
	return (0);
}

static inline int
set_pages_array_uc(struct page **pages, int addrinarray)
{
	int i;

	for (i = 0; i < addrinarray; i++)
		pmap_page_set_memattr(pages[i], VM_MEMATTR_UNCACHEABLE);
	lkpi_set_memory_flush_pages(pages, addrinarray);
	return (0);
}

#endif	/* _LINUXKPI_ASM_SET_MEMORY_H_ */
