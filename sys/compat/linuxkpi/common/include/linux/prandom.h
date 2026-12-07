/*
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef	_LINUXKPI_LINUX_PRANDOM_H_
#define	_LINUXKPI_LINUX_PRANDOM_H_

#include <linux/types.h>
#include <linux/random.h>

/*
 * Provides the <linux/prandom.h> API for deterministic, explicit-state
 * pseudo-random generation used by driver test suites (not cryptographic).
 *
 * Implements the 4-component maximally equidistributed combined Tausworthe
 * LFSR generator (taus113) from:
 *   P. L'Ecuyer, "Maximally Equidistributed Combined Tausworthe Generators",
 *   Mathematics of Computation 65(213), 1996, pp. 203-213; and
 *   P. L'Ecuyer, "Tables of Maximally Equidistributed Combined LFSR
 *   Generators", Mathematics of Computation 68(225), 1999, pp. 261-269.
 *
 * Keeping the standard taus113 shift/mask parameters and seed-folding rule
 * preserves reproducible test vectors across platforms.
 */
struct rnd_state {
	u32 s1, s2, s3, s4;
};

/* Ensure a component state meets the non-degenerate lower bound floor. */
static inline u32
lkpi_prandom_clamp(u32 val, u32 floor)
{

	if (val < floor)
		return (val + floor);
	return (val);
}

/* Advance one LFSR component with paper parameters (q, s, mask, k). */
static inline u32
lkpi_prandom_taus_step(u32 word, u32 mask, unsigned int sh_l1,
    unsigned int sh_r, unsigned int sh_l2)
{
	u32 low_part, high_part;

	low_part = ((word << sh_l1) ^ word) >> sh_r;
	high_part = (word & mask) << sh_l2;
	return (high_part ^ low_part);
}

/* Fold a 64-bit seed to 32 bits and enforce per-component lower bounds. */
static inline void
prandom_seed_state(struct rnd_state *st, u64 seed)
{
	u32 folded;

	folded = (u32)(seed ^ (seed << 10) ^ (seed >> 32));
	st->s4 = lkpi_prandom_clamp(folded, 128U);
	st->s3 = lkpi_prandom_clamp(folded, 16U);
	st->s2 = lkpi_prandom_clamp(folded, 8U);
	st->s1 = lkpi_prandom_clamp(folded, 2U);
}

static inline u32
prandom_u32_state(struct rnd_state *st)
{
	u32 a, b, c, d;

	a = lkpi_prandom_taus_step(st->s1, 0xfffffffeU, 6, 13, 18);
	b = lkpi_prandom_taus_step(st->s2, 0xfffffff8U, 2, 27, 2);
	c = lkpi_prandom_taus_step(st->s3, 0xfffffff0U, 13, 21, 7);
	d = lkpi_prandom_taus_step(st->s4, 0xffffff80U, 3, 12, 13);

	st->s1 = a;
	st->s2 = b;
	st->s3 = c;
	st->s4 = d;

	return (a ^ b ^ c ^ d);
}

#endif	/* _LINUXKPI_LINUX_PRANDOM_H_ */
