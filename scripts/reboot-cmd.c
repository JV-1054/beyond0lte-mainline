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

#define NR_reboot			142
#define LINUX_REBOOT_MAGIC1		0xfee1dead
#define LINUX_REBOOT_MAGIC2		0xfee1dead
#define LINUX_REBOOT_CMD_RESTART2	0xa1b2c3d4

void _start(void)
{
	static const char cmd[] = "download";

	/*
	 * reboot(LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
	 *       LINUX_REBOOT_CMD_RESTART2, "download")
	 *
	 * The kernel copies the string into its own buffer and hands it to
	 * the reboot notifiers, which is what the reboot-mode driver reads.
	 */
	do_syscall(NR_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
		   LINUX_REBOOT_CMD_RESTART2, (long)cmd);

	/* The syscall does not return. If it somehow did, stay out of the
	 * way rather than exiting into nobody. */
	for (;;) {
		do_syscall(93, 0, 0, 0, 0); /* exit */
	}
}
