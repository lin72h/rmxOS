/*
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef	_LINUXKPI_LINUX_PAGEWALK_H_
#define	_LINUXKPI_LINUX_PAGEWALK_H_

#include <linux/mm.h>

/*
 * Only the action codes of Linux <linux/pagewalk.h> (v6.12), which drivers
 * use for their own page table walkers (drm/xe: xe_pt_walk.h). The process
 * page table walker itself (walk_page_range() and struct mm_walk_ops) is
 * not provided.
 */
enum page_walk_action {
	/* Descend to next level, splitting huge pages if needed and possible */
	ACTION_SUBTREE = 0,
	/* Continue to next entry at this level (ignoring any subtree) */
	ACTION_CONTINUE = 1,
	/* Call again for this entry */
	ACTION_AGAIN = 2
};

#endif	/* _LINUXKPI_LINUX_PAGEWALK_H_ */
