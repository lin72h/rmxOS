/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Provides the <linux/sysctl.h> API by publishing ctl_table entries in the
 * FreeBSD sysctl(9) tree: a table registered under "dev/xe" appears as
 * dev.xe.<procname>.  Each entry is exposed as a string sysctl whose handler
 * invokes the entry's proc_handler callback for reads and writes, preserving
 * text formatting and integer range checks.
 */

#ifndef	_LINUXKPI_LINUX_SYSCTL_H_
#define	_LINUXKPI_LINUX_SYSCTL_H_

#include <linux/types.h>
#include <linux/array_size.h>

#include <asm/types.h>

struct ctl_table;
struct ctl_table_header;
struct ctl_table_poll;

/*
 * Handler of a table entry.  buffer holds *lenp bytes of text; for a read,
 * the handler stores at most *lenp bytes and sets *lenp to the length
 * stored.  *ppos is the position in the file.  Returns 0 or a negative
 * error number.
 */
typedef int proc_handler(const struct ctl_table *table, int write,
    void *buffer, size_t *lenp, loff_t *ppos);

struct ctl_table {
	const char		*procname;	/* Name of the leaf. */
	void			*data;
	int			maxlen;		/* Size of data, in bytes. */
	umode_t			mode;		/* Permission bits. */
	proc_handler		*proc_handler;
	struct ctl_table_poll	*poll;		/* Unused. */
	void			*extra1;	/* Handler argument (minimum). */
	void			*extra2;	/* Handler argument (maximum). */
};

/*
 * Boundary constants for extra1 and extra2, ordered to match the SYSCTL_*
 * macro indices below.
 */
extern const int lkpi_sysctl_vals[];
#define	SYSCTL_ZERO		((void *)&lkpi_sysctl_vals[0])
#define	SYSCTL_ONE		((void *)&lkpi_sysctl_vals[1])
#define	SYSCTL_TWO		((void *)&lkpi_sysctl_vals[2])
#define	SYSCTL_THREE		((void *)&lkpi_sysctl_vals[3])
#define	SYSCTL_FOUR		((void *)&lkpi_sysctl_vals[4])
#define	SYSCTL_ONE_HUNDRED	((void *)&lkpi_sysctl_vals[5])
#define	SYSCTL_TWO_HUNDRED	((void *)&lkpi_sysctl_vals[6])
#define	SYSCTL_ONE_THOUSAND	((void *)&lkpi_sysctl_vals[7])
#define	SYSCTL_THREE_THOUSAND	((void *)&lkpi_sysctl_vals[8])
#define	SYSCTL_INT_MAX		((void *)&lkpi_sysctl_vals[9])
#define	SYSCTL_MAXOLDUID	((void *)&lkpi_sysctl_vals[10])
#define	SYSCTL_NEG_ONE		((void *)&lkpi_sysctl_vals[11])

int lkpi_proc_dointvec(const struct ctl_table *, int, void *, size_t *,
    loff_t *);
int lkpi_proc_dointvec_minmax(const struct ctl_table *, int, void *,
    size_t *, loff_t *);
#define	proc_dointvec		lkpi_proc_dointvec
#define	proc_dointvec_minmax	lkpi_proc_dointvec_minmax

struct ctl_table_header *lkpi_register_sysctl_sz(const char *path,
    const struct ctl_table *table, size_t table_size);
void lkpi_unregister_sysctl_table(struct ctl_table_header *header);

/*
 * Publish the table_size entries of table under path ("dev/xe": the nodes
 * are created as needed, existing ones are shared).  An entry without a
 * name ends the table early.  Returns NULL on failure, with nothing left
 * registered.
 */
#define	register_sysctl_sz(path, table, table_size)			\
	lkpi_register_sysctl_sz(path, table, table_size)
#define	register_sysctl(path, table)					\
	lkpi_register_sysctl_sz(path, table, ARRAY_SIZE(table))
/* Remove what register_sysctl() published; NULL is ignored. */
#define	unregister_sysctl_table(header)					\
	lkpi_unregister_sysctl_table(header)

#endif	/* _LINUXKPI_LINUX_SYSCTL_H_ */
