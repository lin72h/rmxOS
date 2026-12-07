/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2013-2017 Mellanox Technologies, Ltd.
 */

#ifndef _LINUXKPI_UAPI_LINUX_SYSINFO_H_
#define	_LINUXKPI_UAPI_LINUX_SYSINFO_H_

#include <linux/types.h>

struct sysinfo {
	uint64_t totalram;	/* Total usable main memory size */
	uint64_t freeram;	/* Available memory size */
	uint64_t totalhigh;	/* Total high memory size */
	uint64_t freehigh;	/* Available high memory size */
	uint32_t mem_unit;	/* Memory unit size in bytes */
};

#endif	/* _LINUXKPI_UAPI_LINUX_SYSINFO_H_ */
