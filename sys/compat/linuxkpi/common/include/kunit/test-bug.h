/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 The FreeBSD Foundation
 */

#ifndef	_LINUXKPI_KUNIT_TEST_BUG_H_
#define	_LINUXKPI_KUNIT_TEST_BUG_H_

#include <linux/stddef.h>

/*
 * Linux <kunit/test-bug.h> (v6.12) without CONFIG_KUNIT: no test is ever
 * running. linuxkpi does not provide KUnit itself.
 */
#if defined(CONFIG_KUNIT) || defined(CONFIG_KUNIT_MODULE)
#error "KUnit is not provided by linuxkpi"
#endif

struct kunit;

static inline struct kunit *
kunit_get_current_test(void)
{
	return (NULL);
}

#define	kunit_fail_current_test(fmt, ...)	do { } while (0)

#endif /* _LINUXKPI_KUNIT_TEST_BUG_H_ */
