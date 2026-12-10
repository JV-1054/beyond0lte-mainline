// SPDX-License-Identifier: GPL-2.0-only
/*
 * reboot-cmd - reboot the handset with a command string.
 *
 * The Exynos bootloader takes its next-boot decision from a register that
 * lives in the always-on PMU. The kernel writes the register when the
 * reboot carries a command: "download" puts the phone into the download
 * port, "recovery" boots the recovery partition. The device tree carries
 * the four magics the bootloader understands, and the base configuration
 * builds the driver that writes them.
 *
 * BusyBox cannot do this. Its reboot applet calls reboot(RB_AUTOBOOT),
 * which reaches kernel_restart() with no command at all, and the driver
 * then looks for "normal" and writes nothing. Only
 * LINUX_REBOOT_CMD_RESTART2 carries a string, and BusyBox has no way to
 * raise that call.
 *
 * So this does it: one syscall, no libc, no allocation, nothing to
 * initialise. The process never returns; the kernel restarts the system
 * from inside the call.
 *
 * The magics matter. The kernel checks them before it looks at anything
 * else (kernel/reboot.c, SYSCALL_DEFINE4(reboot)):
 *
 *     if (magic1 != LINUX_REBOOT_MAGIC1 ||
 *             (magic2 != LINUX_REBOOT_MAGIC2 && ... MAGIC2A/B/C))
 *             return -EINVAL;
 *
 * LINUX_REBOOT_MAGIC1 is 0xfee1dead, and it is tempting to use the same
 * value for magic2. That is wrong: include/uapi/linux/reboot.h gives
 * LINUX_REBOOT_MAGIC2 as 672274793 (0x28121969), and the kernel accepts
 * only that value plus the three architecture variants MAGIC2A/B/C.
 * Passing 0xfee1dead as magic2 makes the syscall return -EINVAL, the
 * reboot never happens, and the phone sits in the console forever
 * waiting for a hand-off that was never going to arrive.
 *
 * When the syscall does return, it returned an error, and the negated
 * errno is the only clue there is. So the helper says what happened on
 * the console and leaves a non-zero exit code behind for the init
 * script to report.
 *
 * Build (static, freestanding, no sysroot needed):
 *   clang --target=aarch64-linux-gnu -nostdlib -static -O2 -o reboot-cmd reboot-cmd.c
 */

typedef long (*syscall_t)(long, long, long, long);

static long do_syscall(long nr, long a1, long a2, long a3, long a4)
{
	register long x8 __asm__("x8") = nr;
	register long x0 __asm__("x0") = a1;
	register long x1 __asm__("x1") = a2;
	register long x2 __asm__("x2") = a3;
	register long x3 __asm__("x3") = a4;

	__asm__ volatile("svc 0"
			 : "+r"(x0)
			 : "r"(x8), "r"(x1), "r"(x2), "r"(x3)
			 : "memory", "cc");
	return x0;
}

#define NR_write			64
#define NR_exit_group			94
#define NR_reboot			142
#define LINUX_REBOOT_MAGIC1		0xfee1dead
#define LINUX_REBOOT_MAGIC2		672274793
#define LINUX_REBOOT_CMD_RESTART2	0xa1b2c3d4

static void say(const char *s)
{
	long n = 0;

	while (s[n])
		n++;
	do_syscall(NR_write, 1, (long)s, n, 0);
}

static void say_num(long v)
{
	char buf[24];
	int i = 23;

	buf[i] = '\0';
	if (v == 0) {
		buf[--i] = '0';
	} else {
		while (v > 0 && i > 0) {
			buf[--i] = (char)('0' + (v % 10));
			v /= 10;
		}
	}
	say(&buf[i]);
}

void _start(void)
{
	static const char cmd[] = "download";
	long ret;

	/*
	 * reboot(LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
	 *       LINUX_REBOOT_CMD_RESTART2, "download")
	 *
	 * The kernel copies the string into its own buffer and hands it to
	 * the reboot notifiers, which is what the reboot-mode driver reads.
	 */
	ret = do_syscall(NR_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
			 LINUX_REBOOT_CMD_RESTART2, (long)cmd);

	/*
	 * The syscall does not return on success: the kernel restarts the
	 * system from inside the call. Reaching this point means it failed,
	 * and the return value is the negated errno (-EINVAL for a bad
	 * magic, -EPERM for a missing CAP_SYS_BOOT).
	 */
	say("reboot-cmd: reboot() failed, errno=");
	say_num(-ret);
	say("\n");

	/* Leave a non-zero exit code so the caller can tell. */
	do_syscall(NR_exit_group, 1, 0, 0, 0);
	for (;;) {
		do_syscall(NR_exit_group, 1, 0, 0, 0);
	}
}
