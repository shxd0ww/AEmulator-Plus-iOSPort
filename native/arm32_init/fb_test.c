#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

int main(void) {
    int fd = open("/dev/fb0", O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "fb_test: open /dev/fb0: %s\n", strerror(errno));
        return 1;
    }
    struct fb_var_screeninfo var;
    struct fb_fix_screeninfo fix;
    if (ioctl(fd, FBIOGET_VSCREENINFO, &var) < 0 || ioctl(fd, FBIOGET_FSCREENINFO, &fix) < 0) {
        fprintf(stderr, "fb_test: FBIOGET_*: %s\n", strerror(errno));
        close(fd);
        return 1;
    }
    printf("fb_test: %ux%u %ubpp stride=%u\n", var.xres, var.yres, var.bits_per_pixel, fix.line_length);
    fflush(stdout);

    uint8_t *row = calloc(1, fix.line_length);
    if (!row) {
        close(fd);
        return 1;
    }
    for (unsigned y = 0; y < var.yres; y++) {
        size_t half = fix.line_length / 2;
        memset(row, (y < var.yres / 2) ? 0x20 : 0xE0, half);
        memset(row + half, (y < var.yres / 2) ? 0xE0 : 0x20, fix.line_length - half);
        if (pwrite(fd, row, fix.line_length, (off_t)y * fix.line_length) != (ssize_t)fix.line_length) {
            fprintf(stderr, "fb_test: pwrite row %u: %s\n", y, strerror(errno));
            break;
        }
    }
    free(row);

    var.xoffset = 0;
    var.yoffset = 0;
    var.activate = FB_ACTIVATE_NOW;
    int put = ioctl(fd, FBIOPUT_VSCREENINFO, &var);
    int pan = ioctl(fd, FBIOPAN_DISPLAY, &var);
    int sync = fsync(fd);
    printf("fb_test: put=%d pan=%d fsync=%d errno=%d\n", put, pan, sync, errno);
    fflush(stdout);
    close(fd);
    printf("fb_test: pattern written; scanout should be visible\n");
    fflush(stdout);
    for (;;) sleep(3600);
}
