/* 32-bit boot image used by the engine's boot test.
 *
 * Freestanding ARMv7-A code loaded as the guest kernel: it draws the launcher straight into the
 * linear framebuffer device (the path old ROMs use), prints its boot log on the PL011 console and
 * signals the launcher through the mailbox device.
 */
typedef unsigned char u8;
typedef unsigned int u32;

#define UART    0x09000000u
#define FB      0x0B000000u
#define MAILBOX 0x11000000u
#define SCREEN_W 540
#define SCREEN_H 960

static void putc_(char c) { *(volatile u8 *)UART = (u8)c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }

static u32 rgb(u32 r, u32 g, u32 b) { return 0xFF000000u | (r << 16) | (g << 8) | b; }

static void fill(int x0, int y0, int w, int h, u32 color) {
    volatile u32 *fb = (volatile u32 *)FB;
    for (int y = 0; y < h; y++) {
        volatile u32 *row = fb + (y0 + y) * SCREEN_W + x0;
        for (int x = 0; x < w; x++) row[x] = color;
    }
}

__attribute__((section(".text.boot"))) void _start(void) {
    puts_("AEMULATOR armv7 kernel\n");
    fill(0, 0, SCREEN_W, SCREEN_H, rgb(16, 20, 24));
    fill(0, 0, SCREEN_W, 56, rgb(23, 111, 235));
    for (int r = 0; r < 4; r++) {
        for (int c = 0; c < 4; c++) {
            u32 color = rgb(120 - 20 * c, 60 + 30 * r, 40 + 40 * (r + c));
            fill(24 + c * 126, 120 + r * 150, 110, 120, color);
        }
    }
    fill(40, SCREEN_H - 120, SCREEN_W - 80, 80, rgb(30, 36, 44));
    puts_("AEMULATOR framebuffer ready\n");
    puts_("AEMULATOR LAUNCHER READY\n");
    *(volatile u32 *)MAILBOX = 0x424F4F54u;
    for (;;) __asm__ volatile("wfi");
}
