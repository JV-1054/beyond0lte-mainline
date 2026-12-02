/*
 * Minimal static pre-/init wrapper for Samsung Galaxy S10+ (beyond2lte) U-Boot.
 *
 * Handles:
 *   - mainline.skip_dsu=1 : pauses /metadata/gsi/dsu/install_status so Android
 *                           first_stage_init always boots the normal ROM.
 *   - mainline.boot_dsu=1 : restores install_status.paused -> install_status
 *                           and arms one_shot_boot so a DSU boot is strictly
 *                           one-shot (if it crashes/reboots, U-Boot returns to
 *                           the boot menu and Normal Boot remains safe).
 *
 * Always cleans up temporary mounts and execs /init.real.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define META_DEV   "/dev/sda32"
#define META_MNT   "/mnt_preinit_meta"
#define DSU_DIR    META_MNT "/gsi/dsu"
#define DSU_STATUS DSU_DIR "/install_status"
#define DSU_PAUSED DSU_DIR "/install_status.paused"
#define DSU_ONESHOT DSU_DIR "/one_shot_boot"

static int wait_for_dev(const char *path, int timeout_ms)
{
	struct stat st;
	int elapsed = 0;

	while (elapsed < timeout_ms) {
		if (stat(path, &st) == 0)
			return 0;
		usleep(50 * 1000);
		elapsed += 50;
	}
	return -1;
}

static void handle_dsu(int skip_dsu, int boot_dsu)
{
	struct stat st;

	if (!skip_dsu && !boot_dsu)
		return;

	if (wait_for_dev(META_DEV, 3000) != 0)
		return;

	mkdir(META_MNT, 0755);
	if (mount(META_DEV, META_MNT, "ext4", 0, NULL) != 0) {
		rmdir(META_MNT);
		return;
	}

	if (skip_dsu) {
		if (stat(DSU_STATUS, &st) == 0)
			rename(DSU_STATUS, DSU_PAUSED);
		unlink(DSU_ONESHOT);
	} else if (boot_dsu) {
		if (stat(DSU_STATUS, &st) != 0 && stat(DSU_PAUSED, &st) == 0)
			rename(DSU_PAUSED, DSU_STATUS);
		if (stat(DSU_STATUS, &st) == 0) {
			int fd = open(DSU_ONESHOT, O_WRONLY | O_CREAT | O_TRUNC, 0600);
			if (fd >= 0) {
				(void)write(fd, "1", 1);
				close(fd);
			}
		}
	}

	sync();
	umount(META_MNT);
	rmdir(META_MNT);
}

int main(int argc, char **argv)
{
	struct stat st;
	int boot_dsu = 0;

	(void)argc;

	mkdir("/sys", 0755);
	mkdir("/dev", 0755);
	mount("sysfs", "/sys", "sysfs", 0, NULL);
	mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);

	if (stat("/sys/firmware/devicetree/base/chosen/mainline-boot-dsu", &st) == 0)
		boot_dsu = 1;

	handle_dsu(!boot_dsu, boot_dsu);

	umount("/dev");
	umount("/sys");

	execv("/init.real", argv);
	_exit(127);
}
