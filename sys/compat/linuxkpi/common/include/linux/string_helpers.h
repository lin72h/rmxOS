/*
 * Copyright (c) 2025 The FreeBSD Foundation
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef	_LINUXKPI_LINUX_STRING_HELPERS_H_
#define	_LINUXKPI_LINUX_STRING_HELPERS_H_

#include <linux/types.h>
#include <linux/bitops.h>
#include <linux/string_choices.h>

enum string_size_units {
	STRING_UNITS_10,		/* powers of 10^3 (SI) */
	STRING_UNITS_2,			/* powers of 2^10 */
	STRING_UNITS_MASK = BIT(0),

	/* Modifiers */
	STRING_UNITS_NO_SPACE = BIT(30),
	STRING_UNITS_NO_BYTES = BIT(31),
};

int linuxkpi_string_get_size(u64, u64, const enum string_size_units, char *,
    int);
#define	string_get_size(...)	linuxkpi_string_get_size(__VA_ARGS__)

#endif
