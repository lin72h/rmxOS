/*
 * SPDX-License-Identifier: BSD-2-Clause
 */

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/timeffc.h>

#include <linux/ktime.h>

/*
 * CLOCK_TAI in nanoseconds, computed exactly as kern_clock_gettime() does
 * for clock_gettime(CLOCK_TAI), so that a driver correlating GPU and CPU
 * timestamps (drm/xe DRM_XE_DEVICE_QUERY_ENGINE_CYCLES) agrees with user
 * space. On error, fall back to the real time.
 */
u64
linuxkpi_ktime_get_clocktai_ns(void)
{
	struct sysclock_snap clk;
	struct bintime bt;
	struct timespec ts;

	sysclock_getsnapshot(&clk, 0);
	if (sysclock_snap2bintime(&clk, &bt, clk.sysclock_active,
	    clk.sysclock_active == SYSCLOCK_FFWD ? FFCLOCK_LERP : 0) != 0)
		return (ktime_get_real_ns());
	bintime2timespec(&bt, &ts);
	return ((u64)ts.tv_sec * NSEC_PER_SEC + ts.tv_nsec);
}
