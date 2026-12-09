/* 64-bit boot image used by the engine's boot test.
 *
 * It is a freestanding AArch64 program: the engine loads it as the guest kernel, it draws a
 * launcher through virtio-gpu (2D resource + transfer + scanout + flush), prints its boot log on
 * the PL011 console and reports that it reached the launcher through the mailbox device.
 */
typedef unsigned char u8;
typedef unsigned int u32;
typedef unsigned long u64;

#define UART    0x09000000ull
#define GPU     0x0F000000ull
#define MAILBOX 0x11000000ull
#define SCREEN_W 540
#define SCREEN_H 960
#define PIXELS  0x50000000ull

static void putc_(char c) { *(volatile u8 *)UART = (u8)c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void reg(u64 offset, u32 value) { *(volatile u32 *)(GPU + offset) = value; }

static u32 rgb(u32 r, u32 g, u32 b) { return 0xFF000000u | (r << 16) | (g << 8) | b; }

static void fill(u32 *pixels, int x0, int y0, int w, int h, u32 color) {
    for (int y = 0; y < h; y++) {
        u32 *row = pixels + (u64)(y0 + y) * SCREEN_W + x0;
        for (int x = 0; x < w; x++) row[x] = color;
    }
}

__attribute__((section(".text.boot"))) void _start(void) {
    puts_("AEMULATOR arm64 kernel\n");
    u32 *pixels = (u32 *)PIXELS;
    fill(pixels, 0, 0, SCREEN_W, SCREEN_H, rgb(16, 20, 24));
    fill(pixels, 0, 0, SCREEN_W, 56, rgb(23, 111, 235));
    for (int r = 0; r < 4; r++) {
        for (int c = 0; c < 4; c++) {
            u32 color = rgb(40 + 40 * c, 60 + 30 * r, 120 + 20 * (r + c));
            fill(pixels, 24 + c * 126, 120 + r * 150, 110, 120, color);
        }
    }
    fill(pixels, 40, SCREEN_H - 120, SCREEN_W - 80, 80, rgb(30, 36, 44));
    puts_("AEMULATOR framebuffer ready\n");

    reg(0x14, 1);
    reg(0x18, SCREEN_W);
    reg(0x1C, SCREEN_H);
    reg(0x20, 1);
    reg(0x10, 1); /* CREATE_2D */
    reg(0x14, (u32)PIXELS);
    reg(0x18, 0);
    reg(0x1C, 0);
    reg(0x20, SCREEN_W);
    reg(0x24, SCREEN_H);
    reg(0x10, 4); /* TRANSFER */
    reg(0x14, 1);
    reg(0x10, 2); /* SET_SCANOUT */
    reg(0x10, 3); /* FLUSH */
    puts_("AEMULATOR virtio-gpu scanout ready\n");

    puts_("AEMULATOR LAUNCHER READY\n");
    *(volatile u32 *)MAILBOX = 0x424F4F54u;
    for (;;) __asm__ volatile("wfi");
}
