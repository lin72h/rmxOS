/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Provides the <linux/string_helpers.h> string_get_size() API on FreeBSD:
 * formats size * blk_size bytes with three significant figures using powers
 * of 1000 ("kB", "MB", ...) or 1024 ("KiB", "MiB", ...).
 *
 * Rounding is half-up from the final division remainder without
 * renormalising a carry to "1000"; scales past yotta format as "UNK".
 *
 * Because the FreeBSD kernel has no 128-bit division helper (__udivti3),
 * the 128-bit product size * blk_size is divided by the 32-bit base one
 * 32-bit limb at a time.
 */

#include <sys/param.h>
#include <sys/systm.h>

#include <linux/kernel.h>
#include <linux/string_helpers.h>

/* *n /= d, for a divisor below 2^32; returns the remainder. */
static unsigned int
lkpi_div128_u32(unsigned __int128 *n, unsigned int d)
{
	unsigned __int128 q;
	uint64_t cur, r;
	int shift;

	q = 0;
	r = 0;
	for (shift = 96; shift >= 0; shift -= 32) {
		cur = (r << 32) | (uint32_t)(*n >> shift);
		q |= (unsigned __int128)(cur / d) << shift;
		r = cur % d;
	}
	*n = q;
	return ((unsigned int)r);
}

int
linuxkpi_string_get_size(u64 size, u64 blk_size,
    const enum string_size_units units, char *buf, int len)
{
	static const char *const units_10[] = {
		"", "k", "M", "G", "T", "P", "E", "Z", "Y",
	};
	static const char *const units_2[] = {
		"", "Ki", "Mi", "Gi", "Ti", "Pi", "Ei", "Zi", "Yi",
	};
	const bool binary = (units & STRING_UNITS_MASK) == STRING_UNITS_2;
	const unsigned int base = binary ? 1024 : 1000;
	unsigned __int128 bytes;
	unsigned int i, value, frac, decimals, rem;
	char tmp[8];

	tmp[0] = '\0';
	bytes = (unsigned __int128)size * blk_size;
	/*
	 * Divide by the base while the quotient is at least the base: the
	 * remainder of the last division is the digit below the last printed
	 * one ((bytes % base^i) / base^(i-1)).
	 */
	rem = 0;
	for (i = 0; bytes >= base; i++)
		rem = lkpi_div128_u32(&bytes, base);
	value = (unsigned int)bytes;			/* below base */

	if (value != 0 || i != 0) {
		/* Thousandths of the last remainder, truncated. */
		frac = i == 0 ? 0 : rem * 1000 / base;
		/* Digits after the point for three significant figures. */
		decimals = value >= 100 ? 0 : (value >= 10 ? 1 : 2);
		frac += decimals == 0 ? 500 : (decimals == 1 ? 50 : 5);
		if (frac >= 1000) {
			frac -= 1000;
			value++;
		}
		if (decimals != 0) {
			snprintf(tmp, sizeof(tmp), ".%03u", frac);
			tmp[decimals + 1] = '\0';
		}
	}

	return (snprintf(buf, len, "%u%s%s%s%s", value, tmp,
	    (units & STRING_UNITS_NO_SPACE) ? "" : " ",
	    i < nitems(units_2) ? (binary ? units_2[i] : units_10[i]) : "UNK",
	    (units & STRING_UNITS_NO_BYTES) ? "" : "B"));
}
