#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Shared default P3S_DATA_ROOT resolver for p3s-rescue host/device scripts (#138).
# Defaults to /home/user/phone-second-life-data, prefers legacy
# /home/gregor/phone-second-life-data when present and P3S_DATA_ROOT is unset,
# and honors any explicit P3S_DATA_ROOT override.

p3s_resolve_data_root() {
	local legacy_root="${P3S_LEGACY_DATA_ROOT:-/home/gregor/phone-second-life-data}"
	if [ -n "${P3S_DATA_ROOT:-}" ]; then
		printf '%s\n' "${P3S_DATA_ROOT%/}"
		return 0
	fi
	if [ -d "${legacy_root}" ]; then
		printf '%s\n' "${legacy_root%/}"
		return 0
	fi
	printf '%s\n' "/home/user/phone-second-life-data"
}

p3s_mb011_path() {
	local rel="${1:-}"
	local root
	root=$(p3s_resolve_data_root)
	rel="${rel#/}"
	if [ -n "${rel}" ]; then
		printf '%s/mb011/%s\n' "${root}" "${rel}"
	else
		printf '%s/mb011\n' "${root}"
	fi
}
