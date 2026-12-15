// SPDX-License-Identifier: GPL-2.0-only
/* Virtual platform for the QEMU test only. Never enters hardware sleep. */
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/suspend.h>

static int reject_entry(suspend_state_t state)
{
	pr_info("fixture reached platform entry\n");
	return -EIO;
}

static const struct platform_suspend_ops ops = {
	.valid = suspend_valid_only_mem,
	.enter = reject_entry,
};

static int veto_second(struct notifier_block *nb, unsigned long event, void *data)
{
	static int requests;

	if (event == PM_SUSPEND_PREPARE && ++requests == 2)
		pm_set_suspend_no_platform();
	return NOTIFY_OK;
}

static struct notifier_block veto = {
	.notifier_call = veto_second,
};

static int probe(struct platform_device *pdev)
{
	int ret = register_pm_notifier(&veto);

	if (ret)
		return ret;
	suspend_set_ops(&ops);
	return 0;
}

static const struct of_device_id matches[] = {
	{ .compatible = "test,sleeplyboys" },
	{}
};

static struct platform_driver driver = {
	.driver = {
		.name = "apple-sleep",
		.of_match_table = matches,
		.suppress_bind_attrs = true,
	},
	.probe = probe,
};

static int __init fixture_init(void)
{
	if (!of_machine_is_compatible("linux,dummy-virt") ||
	    !of_machine_is_compatible("test,sleeplyboys-only"))
		return -ENODEV;
	return platform_driver_register(&driver);
}

module_init(fixture_init);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("QEMU-only refusing sleep provider");
