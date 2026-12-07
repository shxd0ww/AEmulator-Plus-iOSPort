#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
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
    printf("fb_test: %ux%u %ubpp stride=%u smem=%u\n", var.xres, var.yres, var.bits_per_pixel, fix.line_length, fix.smem_len);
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
    printf("fb_test: put=%d errno=%d\n", put, errno);
    fflush(stdout);

    uint8_t *mapped = mmap(NULL, fix.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    printf("fb_test: mmap=%p errno=%d\n", (void *)mapped, errno);
    fflush(stdout);
    if (mapped != MAP_FAILED && var.bits_per_pixel == 32) {
        uint32_t colours[4] = {0x00ff0000, 0x0000ff00, 0x000000ff, 0x00ffffff};
        for (unsigned y = 0; y < var.yres; y++) {
            uint32_t *line = (uint32_t *)(mapped + (size_t)y * fix.line_length);
            for (unsigned x = 0; x < var.xres; x++) {
                line[x] = colours[((x * 2) / (var.xres ? var.xres : 1)) +
                                  ((y * 2) / (var.yres ? var.yres : 1)) * 2];
            }
        }
        msync(mapped, fix.smem_len, MS_SYNC);
        munmap(mapped, fix.smem_len);
    }
    int pan = ioctl(fd, FBIOPAN_DISPLAY, &var);
    int sync = fsync(fd);
    printf("fb_test: put=%d pan=%d fsync=%d errno=%d\n", put, pan, sync, errno);
    fflush(stdout);
    close(fd);
    printf("fb_test: pattern written; scanout should be visible\n");
    fflush(stdout);
    for (;;) sleep(3600);
}
