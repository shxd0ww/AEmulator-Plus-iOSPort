#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <stdint.h>
#include <stdio.h>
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
    printf("fb_test: %ux%u %ubpp stride=%u\n", var.xres, var.yres, var.bits_per_pixel, fix.line_length);
    fflush(stdout);
    size_t bytes = (size_t)fix.line_length * var.yres;
    uint8_t *fb = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (fb == MAP_FAILED) {
        fprintf(stderr, "fb_test: mmap: %s\n", strerror(errno));
        close(fd);
        return 1;
    }
    for (unsigned y = 0; y < var.yres; y++) {
        for (unsigned x = 0; x < var.xres; x++) {
            size_t offset = (size_t)y * fix.line_length + (size_t)x * (var.bits_per_pixel / 8);
            if (var.bits_per_pixel == 32) {
                uint32_t r = (x * 255) / (var.xres ? var.xres : 1);
                uint32_t g = (y * 255) / (var.yres ? var.yres : 1);
                uint32_t b = ((x / 32 + y / 32) & 1) ? 255 : 32;
                uint32_t pixel = (r << var.red.offset) | (g << var.green.offset) | (b << var.blue.offset);
                memcpy(fb + offset, &pixel, 4);
            } else if (var.bits_per_pixel == 16) {
                uint16_t pixel = (uint16_t)(((x * 31 / (var.xres ? var.xres : 1)) << var.red.offset) |
                                            ((y * 63 / (var.yres ? var.yres : 1)) << var.green.offset) |
                                            ((((x / 32 + y / 32) & 1) ? 31 : 4) << var.blue.offset));
                memcpy(fb + offset, &pixel, 2);
            }
        }
    }
    msync(fb, bytes, MS_SYNC);
    munmap(fb, bytes);
    close(fd);
    printf("fb_test: pattern written; scanout should be visible\n");
    fflush(stdout);
    for (;;) sleep(3600);
}
