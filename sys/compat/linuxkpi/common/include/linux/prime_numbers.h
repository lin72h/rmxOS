/*
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef	_LINUXKPI_LINUX_PRIME_NUMBERS_H_
#define	_LINUXKPI_LINUX_PRIME_NUMBERS_H_

#include <linux/types.h>

/*
 * Provides the <linux/prime_numbers.h> API for driver tests and selftests.
 * FreeBSD LinuxKPI computes primality on demand by odd trial division rather
 * than maintaining a dynamically grown bitset sieve, since callers iterate
 * over modest ranges.
 */
static inline bool
is_prime_number(unsigned long val)
{
	unsigned long div;

	if (val < 2)
		return (false);
	if (val == 2 || val == 3)
		return (true);
	if ((val & 1UL) == 0)
		return (false);
	for (div = 3; div <= val / div; div += 2) {
		if ((val % div) == 0)
			return (false);
	}
	return (true);
}

/* Return the smallest prime number strictly greater than cur. */
static inline unsigned long
next_prime_number(unsigned long cur)
{
	unsigned long cand;

	if (cur < 2)
		return (2);
	cand = cur + 1;
	while (!is_prime_number(cand))
		cand++;
	return (cand);
}

static inline bool
lkpi_prime_in_bounds(unsigned long val, unsigned long limit)
{

	return (val <= limit);
}

static inline unsigned long
lkpi_prime_step(unsigned long cur)
{

	return (next_prime_number(cur));
}

/*
 * Walk starting at from (delivered verbatim on the first iteration even if
 * composite or below 2), advancing via next_prime_number() while <= max.
 */
#define	for_each_prime_number_from(prime, from, max)			\
	for ((prime) = (from);						\
	    lkpi_prime_in_bounds((prime), (max));			\
	    (prime) = lkpi_prime_step(prime))

/* Walk all prime numbers in [2, max] (caller must keep max < ULONG_MAX). */
#define	for_each_prime_number(prime, max)				\
	for ((prime) = 2;						\
	    lkpi_prime_in_bounds((prime), (max));			\
	    (prime) = lkpi_prime_step(prime))

#endif	/* _LINUXKPI_LINUX_PRIME_NUMBERS_H_ */
