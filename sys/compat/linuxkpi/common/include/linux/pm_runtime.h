/*
 * Copyright (c) 2026 The FreeBSD Foundation
 *
 * Portions of this software were developed by Björn Zeeb
 * under sponsorship from the FreeBSD Foundation.
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef _LINUXKPI_LINUX_PM_RUNTIME_H_
#define _LINUXKPI_LINUX_PM_RUNTIME_H_

#include <linux/kernel.h>	/* pr_debug */
#include <linux/device.h>
#include <linux/pm.h>
#include <asm/atomic.h>

/*
 * Runtime PM (linux_pm_runtime.c). The state of a device lives in a side
 * table of linuxkpi; only the usage count is in struct device
 * (dev->power.usage_count), so that taking and dropping references
 * without a transition needs no lookup.
 */

#define	RPM_ASYNC	0x01	/* request is asynchronous */
#define	RPM_NOWAIT	0x02	/* do not wait for a concurrent transition */
#define	RPM_GET_PUT	0x04	/* increment or decrement the usage count */
#define	RPM_AUTO	0x08	/* use the autosuspend delay */

int __pm_runtime_idle(struct device *dev, int rpmflags);
int __pm_runtime_suspend(struct device *dev, int rpmflags);
int __pm_runtime_resume(struct device *dev, int rpmflags);
int lkpi_pm_runtime_get_conditional(struct device *dev, bool ign_usage_count);
int pm_schedule_suspend(struct device *dev, unsigned int delay);
int __pm_runtime_set_status(struct device *dev, unsigned int status);
int pm_runtime_barrier(struct device *dev);
void pm_runtime_enable(struct device *dev);
void __pm_runtime_disable(struct device *dev, bool check_resume);
int devm_pm_runtime_enable(struct device *dev);
void pm_runtime_allow(struct device *dev);
void pm_runtime_forbid(struct device *dev);
void pm_runtime_no_callbacks(struct device *dev);
void pm_runtime_irq_safe(struct device *dev);
void pm_suspend_ignore_children(struct device *dev, bool enable);
void __pm_runtime_use_autosuspend(struct device *dev, bool use);
void pm_runtime_set_autosuspend_delay(struct device *dev, int delay);
u64 pm_runtime_autosuspend_expiration(struct device *dev);
void pm_runtime_mark_last_busy(struct device *dev);
bool pm_runtime_enabled(struct device *dev);
bool pm_runtime_suspended(struct device *dev);
bool pm_runtime_active(struct device *dev);
bool pm_runtime_status_suspended(struct device *dev);
bool pm_runtime_has_no_callbacks(struct device *dev);
u64 pm_runtime_active_time(struct device *dev);
u64 pm_runtime_suspended_time(struct device *dev);

/* FreeBSD: returns the device's runtime PM status from the side table. */
enum rpm_status lkpi_pm_runtime_status(struct device *dev);
/* FreeBSD: for the bus code of linuxkpi (PCI). */
void lkpi_pm_runtime_set_bus_ops(struct device *dev,
    const struct dev_pm_ops *ops);
int lkpi_pm_runtime_add_sysfs(struct device *dev);
void lkpi_pm_runtime_release(struct device *dev);

static inline void
pm_runtime_get_noresume(struct device *dev)
{
	atomic_inc(&dev->power.usage_count);
}

static inline void
pm_runtime_put_noidle(struct device *dev)
{
	atomic_add_unless(&dev->power.usage_count, -1, 0);
}

static inline bool
pm_runtime_is_irq_safe(struct device *dev)
{
	return (false);
}

static inline int
pm_runtime_idle(struct device *dev)
{
	return (__pm_runtime_idle(dev, 0));
}

static inline int
pm_runtime_suspend(struct device *dev)
{
	return (__pm_runtime_suspend(dev, 0));
}

static inline int
pm_runtime_autosuspend(struct device *dev)
{
	return (__pm_runtime_suspend(dev, RPM_AUTO));
}

static inline int
pm_runtime_resume(struct device *dev)
{
	return (__pm_runtime_resume(dev, 0));
}

static inline int
pm_request_idle(struct device *dev)
{
	return (__pm_runtime_idle(dev, RPM_ASYNC));
}

static inline int
pm_request_resume(struct device *dev)
{
	return (__pm_runtime_resume(dev, RPM_ASYNC));
}

static inline int
pm_request_autosuspend(struct device *dev)
{
	return (__pm_runtime_suspend(dev, RPM_ASYNC | RPM_AUTO));
}

static inline int
pm_runtime_get(struct device *dev)
{
	return (__pm_runtime_resume(dev, RPM_GET_PUT | RPM_ASYNC));
}

static inline int
pm_runtime_get_sync(struct device *dev)
{
	return (__pm_runtime_resume(dev, RPM_GET_PUT));
}

static inline int
pm_runtime_resume_and_get(struct device *dev)
{
	int ret;

	ret = __pm_runtime_resume(dev, RPM_GET_PUT);
	if (ret < 0) {
		pm_runtime_put_noidle(dev);
		return (ret);
	}
	return (0);
}

static inline int
pm_runtime_put(struct device *dev)
{
	return (__pm_runtime_idle(dev, RPM_GET_PUT | RPM_ASYNC));
}

static inline int
__pm_runtime_put_autosuspend(struct device *dev)
{
	return (__pm_runtime_suspend(dev, RPM_GET_PUT | RPM_ASYNC | RPM_AUTO));
}

static inline int
pm_runtime_put_autosuspend(struct device *dev)
{
	return (__pm_runtime_suspend(dev, RPM_GET_PUT | RPM_ASYNC | RPM_AUTO));
}

static inline int
pm_runtime_put_sync(struct device *dev)
{
	return (__pm_runtime_idle(dev, RPM_GET_PUT));
}

static inline int
pm_runtime_put_sync_suspend(struct device *dev)
{
	return (__pm_runtime_suspend(dev, RPM_GET_PUT));
}

static inline int
pm_runtime_put_sync_autosuspend(struct device *dev)
{
	return (__pm_runtime_suspend(dev, RPM_GET_PUT | RPM_AUTO));
}

static inline void
pm_runtime_dont_use_autosuspend(struct device *dev)
{

	__pm_runtime_use_autosuspend(dev, false);
}

static inline int
pm_runtime_set_active(struct device *dev)
{

	return (__pm_runtime_set_status(dev, RPM_ACTIVE));
}

static inline void
pm_runtime_use_autosuspend(struct device *dev)
{

	__pm_runtime_use_autosuspend(dev, true);
}

static inline int
pm_runtime_set_suspended(struct device *dev)
{

	return (__pm_runtime_set_status(dev, RPM_SUSPENDED));
}

static inline void
pm_runtime_disable(struct device *dev)
{

	__pm_runtime_disable(dev, true);
}

/* The device never takes part in system PM transitions of its own. */
static inline void
device_set_pm_not_required(struct device *dev)
{
}

static inline int
pm_runtime_get_if_in_use(struct device *dev)
{
	return (lkpi_pm_runtime_get_conditional(dev, false));
}

#if defined(LINUXKPI_VERSION) && LINUXKPI_VERSION < 60900
static inline int
pm_runtime_get_if_active(struct device *dev, bool ign_usage_count)
{
	return (lkpi_pm_runtime_get_conditional(dev, ign_usage_count));
}
#else
static inline int
pm_runtime_get_if_active(struct device *dev)
{
	return (lkpi_pm_runtime_get_conditional(dev, true));
}
#endif

#endif	/* _LINUXKPI_LINUX_PM_RUNTIME_H_ */
