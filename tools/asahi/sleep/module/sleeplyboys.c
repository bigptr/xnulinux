// SPDX-License-Identifier: GPL-2.0-only
/*
 * One-shot requests for the J314s platform's suspend-to-RAM with an RTC alarm.
 * The SoC sleep driver owns the CPUs, device sequencing and resume path.
 */
#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/alarmtimer.h>
#include <linux/capability.h>
#include <linux/kobject.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>
#include <linux/rtc.h>
#include <linux/suspend.h>
#include <linux/timekeeping.h>

static struct kobject *sleep_dir;
static struct platform_device *sleep_device;
static DEFINE_MUTEX(request_lock);
static struct task_struct *requester;
static struct alarm wake_alarm;
static unsigned int delay_seconds;
static bool armed;

static bool sleep_driver_bound(void)
{
	struct device_node *np;
	struct platform_device *pdev;
	bool bound;

	np = of_find_compatible_node(NULL, NULL, "apple,t6000-sleep");
	if (!np)
		return false;
	pdev = of_device_is_available(np) ? of_find_device_by_node(np) : NULL;
	of_node_put(np);
	if (!pdev)
		return false;

	device_lock(&pdev->dev);
	bound = device_is_bound(&pdev->dev) &&
		!strcmp(dev_driver_string(&pdev->dev), "apple-sleep");
	device_unlock(&pdev->dev);
	put_device(&pdev->dev);
	return bound;
}

/* A DT property alone cannot establish that the driver accepted the mailbox. */
static const char *blocker(void)
{
	struct rtc_device *rtc;
	u64 mailbox;

	if (!of_chosen || of_property_read_u64(of_chosen, "aurora,s2r-mailbox", &mailbox) ||
	    !mailbox)
		return "missing loader resume mailbox";
	if (!sleep_driver_bound())
		return "T6000 sleep driver unavailable";
	if (pm_suspend_default_s2idle())
		return "s2idle selected";
	rtc = alarmtimer_get_rtcdev();
	if (!rtc || !rtc->dev.parent ||
	    !of_device_is_compatible(rtc->dev.parent->of_node, "apple,t6000-pmu-rtc") ||
	    !device_may_wakeup(rtc->dev.parent))
		return "T6000 PMU wake alarm unavailable";
	return NULL;
}

static ssize_t status_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	const char *reason = blocker();

	return sysfs_emit(buf, "%s\n", reason ?: "ready");
}

static void wake_expired(struct alarm *alarm, ktime_t now)
{
	/* If preparation is still running, don't sleep past the deadline. */
	pm_system_wakeup();
}

static int sleep_prepare(struct device *dev)
{
	/*
	 * dpm_prepare runs synchronously in the requesting task after the
	 * freezer has cleared earlier wake events, before alarmtimer programs
	 * the RTC. Aurora can switch to s2idle during the notifier chain.
	 */
	if (current != READ_ONCE(requester))
		return 0;
	if (pm_suspend_target_state != PM_SUSPEND_MEM || pm_suspend_no_platform()) {
		dev_warn(dev, "platform declined deep sleep\n");
		return -EOPNOTSUPP;
	}
	armed = alarm_start_timer(&wake_alarm, ktime_set(delay_seconds, 0), true);
	return armed ? 0 : -ETIME;
}

static const struct dev_pm_ops sleep_pm_ops = {
	.prepare = sleep_prepare,
};

static struct platform_driver sleep_driver = {
	.driver = {
		.name = KBUILD_MODNAME,
		.pm = &sleep_pm_ops,
		.suppress_bind_attrs = true,
	},
};

static int __init sleep_probe(struct platform_device *pdev)
{
	alarm_init(&wake_alarm, ALARM_BOOTTIME, wake_expired);
	return 0;
}

static ssize_t deep_seconds_store(struct kobject *kobj, struct kobj_attribute *attr,
				  const char *buf, size_t count)
{
	const char *reason;
	unsigned int seconds;
	ktime_t before, elapsed;
	int ret;

	if (!capable(CAP_SYS_ADMIN) || !capable(CAP_WAKE_ALARM))
		return -EPERM;
	if (memchr(buf, '\0', count))
		return -EINVAL;
	ret = kstrtouint(buf, 10, &seconds);
	if (ret)
		return ret;
	/* Leave time for PM callbacks and the RTC's whole-second resolution. */
	if (seconds < 10 || seconds > 86400)
		return -ERANGE;
	if (!mutex_trylock(&request_lock))
		return -EBUSY;

	reason = blocker();
	if (reason) {
		pr_warn_ratelimited("deep sleep refused: %s\n", reason);
		ret = -EOPNOTSUPP;
		goto unlock;
	}

	delay_seconds = seconds;
	armed = false;
	/* Sample the accumulated suspend offset without racing two clock reads. */
	before = ktime_mono_to_any(0, TK_OFFS_BOOT);
	WRITE_ONCE(requester, current);
	ret = pm_suspend(PM_SUSPEND_MEM);
	WRITE_ONCE(requester, NULL);
	/* Cancel on early wake and on every PM abort. */
	alarm_cancel(&wake_alarm);
	elapsed = ktime_sub(ktime_mono_to_any(0, TK_OFFS_BOOT), before);
	if (!ret && (!armed || ktime_to_ms(elapsed) <= 0))
		ret = -EAGAIN;
	pr_info("deep request %us, result %d, suspended clock delta %lld ms\n",
		seconds, ret, (long long)ktime_to_ms(elapsed));
unlock:
	mutex_unlock(&request_lock);
	if (ret)
		return ret;
	return count;
}

static struct kobj_attribute status_attr = __ATTR_RO(status);
static struct kobj_attribute deep_seconds_attr = __ATTR_WO(deep_seconds);
static struct attribute *sleep_attrs[] = {
	&status_attr.attr,
	&deep_seconds_attr.attr,
	NULL,
};
ATTRIBUTE_GROUPS(sleep);

static int __init sleeplyboys_init(void)
{
	int ret;

	if (!of_machine_is_compatible("apple,j314s") ||
	    !of_machine_is_compatible("apple,t6000"))
		return -ENODEV;

	sleep_device = platform_create_bundle(&sleep_driver, sleep_probe, NULL, 0, NULL, 0);
	if (IS_ERR(sleep_device))
		return PTR_ERR(sleep_device);
	sleep_dir = kobject_create_and_add(KBUILD_MODNAME, kernel_kobj);
	if (!sleep_dir) {
		ret = -ENOMEM;
		goto unregister;
	}
	ret = sysfs_create_groups(sleep_dir, sleep_groups);
	if (!ret)
		return 0;

	kobject_put(sleep_dir);
unregister:
	platform_device_unregister(sleep_device);
	platform_driver_unregister(&sleep_driver);
	return ret;
}

static void __exit sleeplyboys_exit(void)
{
	sysfs_remove_groups(sleep_dir, sleep_groups);
	kobject_put(sleep_dir);
	platform_device_unregister(sleep_device);
	platform_driver_unregister(&sleep_driver);
	alarm_cancel(&wake_alarm);
}

module_init(sleeplyboys_init);
module_exit(sleeplyboys_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("J314s timed suspend-to-RAM requests using native Apple platform sleep");
