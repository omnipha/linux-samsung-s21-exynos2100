// SPDX-License-Identifier: GPL-2.0
/*
 * Invoke Linux LINUX_REBOOT_CMD_RESTART2 with an explicit mode string
 * (default: "recovery") so syscon-reboot-mode writes the PMU reboot token.
 */

#include <errno.h>
#include <linux/reboot.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	const char *mode = (argc > 1 && argv[1][0]) ? argv[1] : "recovery";

	sync();
	if (syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
		    LINUX_REBOOT_CMD_RESTART2, mode) != 0) {
		fprintf(stderr, "p3s-reboot-mode(%s) failed: %s\n",
			mode, strerror(errno));
		return 1;
	}
	return 0;
}
