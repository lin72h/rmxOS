/*
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef	_LINUXKPI_KUNIT_VISIBILITY_H_
#define	_LINUXKPI_KUNIT_VISIBILITY_H_

/*
 * Linux <kunit/visibility.h> (v6.12) without CONFIG_KUNIT: symbols that are
 * only visible to KUnit tests stay static and are not exported. linuxkpi
 * does not provide KUnit itself.
 */
#if defined(CONFIG_KUNIT) || defined(CONFIG_KUNIT_MODULE)
#error "KUnit is not provided by linuxkpi"
#endif

#define	VISIBLE_IF_KUNIT		static
#define	EXPORT_SYMBOL_IF_KUNIT(symbol)

#endif	/* _LINUXKPI_KUNIT_VISIBILITY_H_ */
