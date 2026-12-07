/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Function error injection, as Linux without CONFIG_FUNCTION_ERROR_INJECTION:
 * ALLOW_ERROR_INJECTION() marks nothing and no function is ever in the
 * injection list. Drivers use the macro after functions that may be made to
 * fail on purpose by the kernel's fault injection (not available here).
 */

#ifndef _LINUXKPI_LINUX_ERROR_INJECTION_H_
#define	_LINUXKPI_LINUX_ERROR_INJECTION_H_

#include <linux/types.h>
#include <linux/errno.h>

enum {
	EI_ETYPE_NULL,		/* the function returns NULL on failure */
	EI_ETYPE_ERRNO,		/* -errno on failure */
	EI_ETYPE_ERRNO_NULL,	/* -errno or NULL on failure */
	EI_ETYPE_TRUE,		/* true on failure */
};

#define	ALLOW_ERROR_INJECTION(fname, _etype)

static inline bool
within_error_injection_list(unsigned long addr __unused)
{
	return (false);
}

static inline int
get_injectable_error_type(unsigned long addr __unused)
{
	return (-EOPNOTSUPP);
}

#endif /* _LINUXKPI_LINUX_ERROR_INJECTION_H_ */
