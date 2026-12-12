#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Host C unit test compiling and exercising drivers/thermal/samsung/exynos_acpm_tmu.c
# against mocked Exynos ACPM TMU and Linux thermal/hwmon interfaces (#141).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(cd -- "${SCRIPT_DIR}/../.." && pwd)
DRIVER_C="${REPO_ROOT}/drivers/thermal/samsung/exynos_acpm_tmu.c"

if [ ! -f "${DRIVER_C}" ]; then
	echo "FAIL: missing ${DRIVER_C}" >&2
	exit 1
fi

TMPDIR_HOST=$(mktemp -d /tmp/p3s-acpm-tmu-test.XXXXXX)
trap 'rm -rf "${TMPDIR_HOST}"' EXIT
INC_DIR="${TMPDIR_HOST}/include"
mkdir -p "${INC_DIR}/linux/firmware/samsung"

cat > "${INC_DIR}/linux/types.h" <<'EOF'
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int8_t s8;
EOF

cat > "${INC_DIR}/linux/err.h" <<'EOF'
#pragma once
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#ifndef EPROBE_DEFER
#define EPROBE_DEFER 517
#endif
#define MAX_ERRNO 4095
#define IS_ERR(ptr) ((uintptr_t)(ptr) >= (uintptr_t)-MAX_ERRNO)
#define PTR_ERR(ptr) ((long)(intptr_t)(ptr))
#define ERR_PTR(err) ((void *)(intptr_t)(err))
EOF

cat > "${INC_DIR}/linux/cleanup.h" <<'EOF'
#pragma once
#define guard(_name) _guard_##_name
EOF

cat > "${INC_DIR}/linux/mutex.h" <<'EOF'
#pragma once
struct mutex { int locked; };
static inline void mutex_init(struct mutex *m) { m->locked = 0; }
static inline void mutex_lock(struct mutex *m) { m->locked++; }
static inline void mutex_unlock(struct mutex *m) { m->locked--; }
struct _guard_mutex_s { struct mutex *m; };
static inline void _guard_mutex_cleanup(struct _guard_mutex_s *g) { mutex_unlock(g->m); }
#define _guard_mutex(_m) \
	struct _guard_mutex_s __attribute__((cleanup(_guard_mutex_cleanup))) _gm = { \
		.m = (mutex_lock(_m), (_m)) \
	}; \
	(void)_gm
EOF

cat > "${INC_DIR}/linux/of.h" <<'EOF'
#pragma once
#include <stdbool.h>
#include <linux/types.h>
struct device_node {
	const char *name;
	bool has_chan;
	u32 chan;
	bool has_phandle;
};
struct of_device_id {
	const char *compatible;
	const void *data;
};
static inline bool of_property_present(const struct device_node *np, const char *name)
{
	(void)name;
	return np && np->has_phandle;
}
static inline int of_property_read_u32(const struct device_node *np,
				       const char *propname, u32 *out)
{
	(void)propname;
	if (!np || !np->has_chan)
		return -EINVAL;
	*out = np->chan;
	return 0;
}
EOF

cat > "${INC_DIR}/linux/device.h" <<'EOF'
#pragma once
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <linux/err.h>
#include <linux/of.h>
#define GFP_KERNEL 0
struct device {
	struct device *parent;
	struct device_node *of_node;
};
static inline void *devm_kzalloc(struct device *dev, size_t size, int gfp)
{
	(void)dev;
	(void)gfp;
	return calloc(1, size);
}
#define dev_info(dev, fmt, ...) ((void)(dev))
#define dev_warn_once(dev, fmt, ...) ((void)(dev))
static inline int dev_err_probe(struct device *dev, int err, const char *fmt, ...)
{
	(void)dev;
	(void)fmt;
	return err;
}
EOF

cat > "${INC_DIR}/linux/platform_device.h" <<'EOF'
#pragma once
#include <linux/device.h>
struct device_driver {
	const char *name;
	const struct of_device_id *of_match_table;
};
struct platform_device {
	struct device dev;
};
struct platform_driver {
	int (*probe)(struct platform_device *);
	struct device_driver driver;
};
#define module_platform_driver(drv) \
	static const void *const _unused_##drv __attribute__((unused)) = &(drv)
EOF

cat > "${INC_DIR}/linux/module.h" <<'EOF'
#pragma once
#define MODULE_DEVICE_TABLE(type, name)
#define MODULE_AUTHOR(a)
#define MODULE_DESCRIPTION(d)
#define MODULE_LICENSE(l)
#define MODULE_IMPORT_NS(ns)
EOF

cat > "${INC_DIR}/linux/thermal.h" <<'EOF'
#pragma once
#include <linux/device.h>
struct thermal_zone_device;
struct thermal_zone_device_ops {
	int (*get_temp)(struct thermal_zone_device *tz, int *temp);
};
struct thermal_zone_device {
	int id;
	void *devdata;
	const struct thermal_zone_device_ops *ops;
};
static inline void *thermal_zone_device_priv(struct thermal_zone_device *tz)
{
	return tz->devdata;
}
struct thermal_zone_device *devm_thermal_of_zone_register(
	struct device *dev, int sensor_id, void *data,
	const struct thermal_zone_device_ops *ops);
EOF

cat > "${INC_DIR}/thermal_hwmon.h" <<'EOF'
#pragma once
#include <linux/thermal.h>
int devm_thermal_add_hwmon_sysfs(struct device *dev, struct thermal_zone_device *tz);
EOF

cat > "${INC_DIR}/linux/firmware/samsung/exynos-acpm-protocol.h" <<'EOF'
#pragma once
#include <linux/types.h>
struct device;
struct device_node;
struct acpm_handle;
struct acpm_tmu_ops {
	int (*init)(struct acpm_handle *handle, unsigned int acpm_chan_id);
	int (*read_temp)(struct acpm_handle *handle, unsigned int acpm_chan_id,
			 u8 tz, int *temp);
	int (*tz_control)(struct acpm_handle *handle, unsigned int acpm_chan_id,
			  u8 tz, bool enable);
};
struct acpm_ops {
	struct acpm_tmu_ops tmu;
};
struct acpm_handle {
	const struct acpm_ops *ops;
};
struct acpm_handle *devm_acpm_get_by_node(struct device *dev, struct device_node *np);
struct acpm_handle *devm_acpm_get_by_phandle(struct device *dev);
EOF

cat > "${TMPDIR_HOST}/test_main.c" <<'EOF'
#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "drivers/thermal/samsung/exynos_acpm_tmu.c"

static int mock_init_calls;
static unsigned int mock_last_chan;
static int mock_init_ret;
static int mock_tz_ctrl_calls[16];
static int mock_tz_ctrl_ret[16];
static int mock_temps[16];
static int mock_read_ret[16];
static bool mock_zone_present[16];
static struct thermal_zone_device mock_tzds[16];
static int mock_hwmon_calls;
static int mock_hwmon_ret;

static int mock_tmu_init(struct acpm_handle *h, unsigned int chan)
{
	(void)h;
	mock_init_calls++;
	mock_last_chan = chan;
	return mock_init_ret;
}

static int mock_tmu_tz_control(struct acpm_handle *h, unsigned int chan,
			       u8 tz, bool enable)
{
	(void)h;
	assert(chan == mock_last_chan);
	assert(enable);
	mock_tz_ctrl_calls[tz]++;
	return mock_tz_ctrl_ret[tz];
}

static int mock_tmu_read_temp(struct acpm_handle *h, unsigned int chan,
			      u8 tz, int *temp)
{
	(void)h;
	assert(chan == mock_last_chan);
	if (mock_read_ret[tz])
		return mock_read_ret[tz];
	*temp = mock_temps[tz];
	return 0;
}

static const struct acpm_ops mock_ops = {
	.tmu = {
		.init = mock_tmu_init,
		.read_temp = mock_tmu_read_temp,
		.tz_control = mock_tmu_tz_control,
	},
};

static struct acpm_handle mock_acpm = { .ops = &mock_ops };
static struct acpm_handle *mock_get_ret = &mock_acpm;

struct acpm_handle *devm_acpm_get_by_node(struct device *dev, struct device_node *np)
{
	(void)dev;
	(void)np;
	return mock_get_ret;
}

struct acpm_handle *devm_acpm_get_by_phandle(struct device *dev)
{
	(void)dev;
	return mock_get_ret;
}

struct thermal_zone_device *devm_thermal_of_zone_register(
	struct device *dev, int sensor_id, void *data,
	const struct thermal_zone_device_ops *ops)
{
	(void)dev;
	if (sensor_id < 0 || sensor_id >= 16 || !mock_zone_present[sensor_id])
		return ERR_PTR(-ENODEV);
	mock_tzds[sensor_id].id = sensor_id;
	mock_tzds[sensor_id].devdata = data;
	mock_tzds[sensor_id].ops = ops;
	return &mock_tzds[sensor_id];
}

int devm_thermal_add_hwmon_sysfs(struct device *dev, struct thermal_zone_device *tz)
{
	(void)dev;
	(void)tz;
	mock_hwmon_calls++;
	return mock_hwmon_ret;
}

static void reset_mocks(void)
{
	mock_init_calls = 0;
	mock_last_chan = 999;
	mock_init_ret = 0;
	mock_hwmon_calls = 0;
	mock_hwmon_ret = 0;
	mock_get_ret = &mock_acpm;
	memset(mock_tz_ctrl_calls, 0, sizeof(mock_tz_ctrl_calls));
	memset(mock_tz_ctrl_ret, 0, sizeof(mock_tz_ctrl_ret));
	memset(mock_temps, 0, sizeof(mock_temps));
	memset(mock_read_ret, 0, sizeof(mock_read_ret));
	memset(mock_zone_present, 0, sizeof(mock_zone_present));
}

int main(void)
{
	struct device_node parent_np = { .name = "power-management" };
	struct device parent_dev = { .of_node = &parent_np };
	struct device_node tmu_np = { .name = "thermal-sensor", .has_chan = true, .chan = 9 };
	struct platform_device pdev = { .dev = { .parent = &parent_dev, .of_node = &tmu_np } };
	int temp = 0;

	/* 1. Happy path: 4 zones (0..3), default/DT channel 9, positive & negative temps */
	reset_mocks();
	mock_zone_present[0] = true;
	mock_zone_present[1] = true;
	mock_zone_present[2] = true;
	mock_zone_present[3] = true;
	mock_temps[0] = 42;
	mock_temps[1] = 38;
	mock_temps[2] = 35;
	mock_temps[3] = -5;
	assert(exynos_acpm_tmu_probe(&pdev) == 0);
	assert(mock_init_calls == 1);
	assert(mock_last_chan == 9);
	assert(mock_hwmon_calls == 4);
	assert(exynos_acpm_tmu_get_temp(&mock_tzds[0], &temp) == 0 && temp == 42000);
	assert(exynos_acpm_tmu_get_temp(&mock_tzds[0], &temp) == 0 && temp == 42000);
	assert(mock_tz_ctrl_calls[0] == 1); /* tz_control sent once */
	assert(exynos_acpm_tmu_get_temp(&mock_tzds[3], &temp) == 0 && temp == -5000);
	assert(mock_tz_ctrl_calls[3] == 1);
	assert(mock_tz_ctrl_calls[4] == 0); /* unconfigured zone not touched */

	/* 2. tz_control failure still tries read_temp and warns once */
	reset_mocks();
	mock_zone_present[0] = true;
	mock_tz_ctrl_ret[0] = -EACCES;
	mock_temps[0] = 31;
	assert(exynos_acpm_tmu_probe(&pdev) == 0);
	assert(exynos_acpm_tmu_get_temp(&mock_tzds[0], &temp) == 0 && temp == 31000);
	assert(exynos_acpm_tmu_get_temp(&mock_tzds[0], &temp) == 0 && temp == 31000);
	assert(mock_tz_ctrl_calls[0] == 1);

	/* 3. read_temp error propagates */
	mock_read_ret[0] = -EIO;
	assert(exynos_acpm_tmu_get_temp(&mock_tzds[0], &temp) == -EIO);

	/* 4. No thermal zones configured -> -ENODEV */
	reset_mocks();
	assert(exynos_acpm_tmu_probe(&pdev) == -ENODEV);

	/* 5. ACPM init error propagates */
	reset_mocks();
	mock_init_ret = -ETIME;
	assert(exynos_acpm_tmu_probe(&pdev) == -ETIME);

	/* 6. Fallback default channel 9 when acpm-ipc-channel omitted */
	reset_mocks();
	tmu_np.has_chan = false;
	tmu_np.has_phandle = true;
	mock_zone_present[0] = true;
	assert(exynos_acpm_tmu_probe(&pdev) == 0);
	assert(mock_last_chan == 9);

	printf("ALL_TESTS_PASSED(6)\n");
	return 0;
}
EOF

mkdir -p "${TMPDIR_HOST}/drivers/thermal/samsung"
ln -s "${INC_DIR}/thermal_hwmon.h" "${TMPDIR_HOST}/drivers/thermal/thermal_hwmon.h"
ln -s "${DRIVER_C}" "${TMPDIR_HOST}/drivers/thermal/samsung/exynos_acpm_tmu.c"

gcc -Wall -Wextra -Werror \
	-I"${INC_DIR}" \
	-I"${TMPDIR_HOST}" \
	"${TMPDIR_HOST}/test_main.c" \
	-o "${TMPDIR_HOST}/test_runner"

"${TMPDIR_HOST}/test_runner"
