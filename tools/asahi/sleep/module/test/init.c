// SPDX-License-Identifier: GPL-2.0-only
/* PID 1 in the diskless QEMU guest. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/syscall.h>
#include <unistd.h>

#define DIR "/sys/kernel/sleeplyboys/"

static int insert(const char *path, int expected)
{
	int fd = open(path, O_RDONLY);
	int result;

	if (fd < 0) {
		perror(path);
		return 1;
	}
	result = syscall(SYS_finit_module, fd, "", 0) ? errno : 0;
	close(fd);
	printf("%s returned %d (expected %d)\n", path, result, expected);
	return result != expected;
}

static int request(const char *value, int expected)
{
	int fd = open(DIR "deep_seconds", O_WRONLY);
	int result;

	if (fd < 0) {
		perror("deep_seconds");
		return 1;
	}
	result = write(fd, value, strlen(value)) < 0 ? errno : 0;
	close(fd);
	printf("request %s returned %d (expected %d)\n", value, result, expected);
	return result != expected;
}

static int test(const char *board)
{
	int fixture = !strcmp(board, "fixture");
	char buf[128] = {};
	int fd;

	if (!strcmp(board, "virt"))
		return insert("/sleeplyboys.ko", ENODEV);

	if (fixture && insert("/refuse.ko", 0))
		return 1;
	if (insert("/sleeplyboys.ko", 0))
		return 1;
	fd = open(DIR "status", O_RDONLY);
	if (fd < 0 || read(fd, buf, sizeof(buf) - 1) <= 0) {
		perror("status");
		return 1;
	}
	close(fd);
	printf("status %s", buf);
	if (strcmp(buf, fixture ? "ready\n" : "missing loader resume mailbox\n"))
		return 1;

	if (request("bad", EINVAL) || request("0", ERANGE) || request("86401", ERANGE))
		return 1;
	if (fixture) {
		if (request("60", EIO) || request("70", EOPNOTSUPP) || request("90", EIO))
			return 1;
	} else if (request("60", EOPNOTSUPP)) {
		return 1;
	}
	if (syscall(SYS_delete_module, "sleeplyboys", O_NONBLOCK)) {
		perror("unload");
		return 1;
	}
	return access(DIR "status", F_OK) != -1 || errno != ENOENT;
}

int main(int argc, char **argv)
{
	int console, result;

	if (getpid() != 1 || argc != 2)
		return 1;
	mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
	console = open("/dev/console", O_RDWR);
	if (console < 0)
		return 1;
	for (int i = 0; i < 3; i++)
		dup2(console, i);
	setbuf(stdout, NULL);
	result = mount("sysfs", "/sys", "sysfs", 0, NULL) || test(argv[1]);
	puts(result ? "SLEEPLYBOYS FAIL" : "SLEEPLYBOYS PASS");
	reboot(RB_POWER_OFF);
	return result;
}
