// SPDX-License-Identifier: GPL-2.0-only
/*
 * Thermal sensor driver for Samsung Exynos SoCs via ACPM IPC.
 *
 * Copyright (C) 2026 omnipha
 */

#include <linux/cleanup.h>
#include <linux/device.h>
#include <linux/err.h>
#include <linux/firmware/samsung/exynos-acpm-protocol.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/thermal.h>

#include "../thermal_hwmon.h"

#define EXYNOS_ACPM_TMU_DEFAULT_CHAN	9
#define EXYNOS_ACPM_TMU_MAX_TZ		7

struct exynos_acpm_tmu;

struct exynos_acpm_tmu_sensor {
	struct exynos_acpm_tmu *priv;
	struct thermal_zone_device *tzd;
	u8 tz_id;
	bool enabled;
};

struct exynos_acpm_tmu {
	struct device *dev;
	struct acpm_handle *acpm;
	unsigned int acpm_chan_id;
	struct mutex lock; /* Serializes ACPM TMU IPC requests */
	struct exynos_acpm_tmu_sensor sensors[EXYNOS_ACPM_TMU_MAX_TZ];
};

static int exynos_acpm_tmu_get_temp(struct thermal_zone_device *tz, int *temp)
{
	struct exynos_acpm_tmu_sensor *sensor = thermal_zone_device_priv(tz);
	struct exynos_acpm_tmu *priv = sensor->priv;
	int raw_temp = 0;
	int ret;

	guard(mutex)(&priv->lock);

	if (!sensor->enabled) {
		ret = priv->acpm->ops->tmu.tz_control(priv->acpm,
						      priv->acpm_chan_id,
						      sensor->tz_id, true);
		if (ret)
			dev_warn_once(priv->dev,
				      "ACPM TMU tz_control enable failed for tz %u: %d\n",
				      sensor->tz_id, ret);
		sensor->enabled = true;
	}

	ret = priv->acpm->ops->tmu.read_temp(priv->acpm, priv->acpm_chan_id,
					     sensor->tz_id, &raw_temp);
	if (ret)
		return ret;

	*temp = raw_temp * 1000;
	return 0;
}

static const struct thermal_zone_device_ops exynos_acpm_tmu_ops = {
	.get_temp = exynos_acpm_tmu_get_temp,
};

static struct acpm_handle *exynos_acpm_tmu_get_handle(struct device *dev)
{
	if (of_property_present(dev->of_node, "samsung,acpm-ipc"))
		return devm_acpm_get_by_phandle(dev);

	if (!dev->parent || !dev->parent->of_node)
		return ERR_PTR(-ENODEV);

	return devm_acpm_get_by_node(dev, dev->parent->of_node);
}

static int exynos_acpm_tmu_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct exynos_acpm_tmu *priv;
	u32 acpm_chan = EXYNOS_ACPM_TMU_DEFAULT_CHAN;
	unsigned int registered = 0;
	unsigned int tz_id;
	int ret;

	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;

	priv->dev = dev;
	mutex_init(&priv->lock);

	priv->acpm = exynos_acpm_tmu_get_handle(dev);
	if (IS_ERR(priv->acpm))
		return dev_err_probe(dev, PTR_ERR(priv->acpm),
				     "failed to get ACPM IPC handle\n");

	if (!priv->acpm->ops || !priv->acpm->ops->tmu.init ||
	    !priv->acpm->ops->tmu.read_temp ||
	    !priv->acpm->ops->tmu.tz_control)
		return dev_err_probe(dev, -ENODEV,
				     "ACPM TMU operations unavailable\n");

	of_property_read_u32(dev->of_node, "acpm-ipc-channel", &acpm_chan);
	priv->acpm_chan_id = acpm_chan;

	ret = priv->acpm->ops->tmu.init(priv->acpm, priv->acpm_chan_id);
	if (ret)
		return dev_err_probe(dev, ret,
				     "failed to initialize ACPM TMU on channel %u\n",
				     priv->acpm_chan_id);

	for (tz_id = 0; tz_id < EXYNOS_ACPM_TMU_MAX_TZ; tz_id++) {
		struct exynos_acpm_tmu_sensor *sensor = &priv->sensors[tz_id];
		struct thermal_zone_device *tzd;

		sensor->priv = priv;
		sensor->tz_id = tz_id;

		tzd = devm_thermal_of_zone_register(dev, tz_id, sensor,
						    &exynos_acpm_tmu_ops);
		if (IS_ERR(tzd)) {
			ret = PTR_ERR(tzd);
			if (ret == -ENODEV)
				continue;
			return dev_err_probe(dev, ret,
					     "failed to register thermal zone %u\n",
					     tz_id);
		}

		sensor->tzd = tzd;
		ret = devm_thermal_add_hwmon_sysfs(dev, tzd);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to add hwmon sysfs for zone %u\n",
					     tz_id);

		registered++;
	}

	if (!registered)
		return dev_err_probe(dev, -ENODEV,
				     "no thermal zones configured\n");

	dev_info(dev, "registered %u ACPM thermal zone(s) on channel %u\n",
		 registered, priv->acpm_chan_id);
	return 0;
}

static const struct of_device_id exynos_acpm_tmu_of_match[] = {
	{ .compatible = "samsung,exynos2100-acpm-tmu" },
	{ }
};
MODULE_DEVICE_TABLE(of, exynos_acpm_tmu_of_match);

static struct platform_driver exynos_acpm_tmu_driver = {
	.probe = exynos_acpm_tmu_probe,
	.driver = {
		.name = "exynos-acpm-tmu",
		.of_match_table = exynos_acpm_tmu_of_match,
	},
};
module_platform_driver(exynos_acpm_tmu_driver);

MODULE_AUTHOR("omnipha");
MODULE_DESCRIPTION("Samsung Exynos ACPM TMU thermal sensor driver");
MODULE_LICENSE("GPL");
MODULE_IMPORT_NS("HWMON_THERMAL");
