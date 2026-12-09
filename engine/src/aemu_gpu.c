/* virtio-gpu (2D subset) with a host-side scanout.
 *
 * The guest creates a 2D resource, attaches guest memory, transfers rectangles into it and flushes;
 * the host composites the scanout into an XRGB8888 buffer that the app uploads to a Metal texture.
 * When Metal is unavailable the same buffer is drawn by the software renderer, and the linear
 * framebuffer device stays available for ROMs that only know the old fb.
 */
#include "aemu_internal.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

enum {
    GPU_REG_VERSION = 0x00,
    GPU_REG_WIDTH = 0x04,
    GPU_REG_HEIGHT = 0x08,
    GPU_REG_ENABLED = 0x0C,
    GPU_REG_CMD = 0x10,
    GPU_REG_ARG0 = 0x14,
    GPU_REG_ARG1 = 0x18,
    GPU_REG_ARG2 = 0x1C,
    GPU_REG_ARG3 = 0x20,
    GPU_REG_ARG4 = 0x24,
    GPU_REG_ARG5 = 0x28,
    GPU_REG_STATUS = 0x2C,
    GPU_REG_COUNT = 0x30,
};

enum { GPU_CMD_CREATE_2D = 1, GPU_CMD_SET_SCANOUT = 2, GPU_CMD_FLUSH = 3,
       GPU_CMD_TRANSFER = 4, GPU_CMD_CLEAR = 5, GPU_CMD_DESTROY = 6 };

static uint32_t gpu_args[6];

void aemu_gpu_reset(AemuMachine *m, int width, int height) {
    if (width <= 0) width = 540;
    if (height <= 0) height = 960;
    free(m->gpu_fb);
    m->gpu_fb = (uint32_t *)calloc((size_t)width * height, sizeof(uint32_t));
    for (int i = 0; i < width * height; i++) m->gpu_fb[i] = 0xFF101418u;
    m->gpu_enabled = 1;
    m->gpu_generation = 1;
    m->gpu_resource_width = (uint32_t)width;
    m->gpu_resource_height = (uint32_t)height;
    m->gpu_resource_stride = (uint32_t)width * 4;
    m->gpu_resource_id = 1;
    m->gpu_scanout = 0;
    m->gpu_resource_format = 1;
    m->gpu_hardware = 1;
    snprintf(m->gpu_name, sizeof(m->gpu_name), "virtio-gpu 2D (Metal host bridge)");
}

static void gpu_clear(AemuMachine *m, uint32_t color) {
    if (!m->gpu_fb) return;
    for (int i = 0; i < (int)(m->gpu_resource_width * m->gpu_resource_height); i++) m->gpu_fb[i] = color;
    m->gpu_generation++;
}

static void gpu_transfer(AemuMachine *m, uint32_t source, uint32_t x, uint32_t y,
                         uint32_t width, uint32_t height) {
    if (!m->gpu_fb) return;
    if (x >= m->gpu_resource_width || y >= m->gpu_resource_height) return;
    if (x + width > m->gpu_resource_width) width = m->gpu_resource_width - x;
    if (y + height > m->gpu_resource_height) height = m->gpu_resource_height - y;
    uint32_t bytes = width * 4;
    for (uint32_t row = 0; row < height; row++) {
        uint32_t address = source + row * bytes;
        uint32_t offset = (y + row) * m->gpu_resource_width + x;
        if (address < AEMU_RAM_BASE) continue;
        uint32_t ram_offset = address - AEMU_RAM_BASE;
        if (ram_offset + bytes > m->ram_size) break;
        memcpy(m->gpu_fb + offset, m->ram + ram_offset, bytes);
    }
    m->gpu_generation++;
}

void aemu_gpu_write(AemuMachine *m, uint32_t offset, uint32_t value) {
    uint32_t reg = offset & 0xFFF;
    switch (reg) {
    case GPU_REG_ARG0: gpu_args[0] = value; return;
    case GPU_REG_ARG1: gpu_args[1] = value; return;
    case GPU_REG_ARG2: gpu_args[2] = value; return;
    case GPU_REG_ARG3: gpu_args[3] = value; return;
    case GPU_REG_ARG4: gpu_args[4] = value; return;
    case GPU_REG_ARG5: gpu_args[5] = value; return;
    case GPU_REG_CMD: break;
    default: return;
    }
    switch (value) {
    case GPU_CMD_CREATE_2D:
        m->gpu_resource_id = gpu_args[0];
        m->gpu_resource_width = gpu_args[1] ? gpu_args[1] : m->gpu_resource_width;
        m->gpu_resource_height = gpu_args[2] ? gpu_args[2] : m->gpu_resource_height;
        m->gpu_resource_stride = m->gpu_resource_width * 4;
        m->gpu_resource_format = gpu_args[3];
        aemu_log_printf(m, "[gpu] resource %u %ux%u format %u\n", m->gpu_resource_id,
                        m->gpu_resource_width, m->gpu_resource_height, m->gpu_resource_format);
        break;
    case GPU_CMD_SET_SCANOUT:
        m->gpu_scanout = gpu_args[0];
        m->gpu_generation++;
        break;
    case GPU_CMD_FLUSH:
        m->gpu_generation++;
        break;
    case GPU_CMD_TRANSFER:
        gpu_transfer(m, gpu_args[0], gpu_args[1], gpu_args[2], gpu_args[3], gpu_args[4]);
        break;
    case GPU_CMD_CLEAR:
        gpu_clear(m, gpu_args[0]);
        break;
    case GPU_CMD_DESTROY:
        aemu_log_printf(m, "[gpu] resource %u destroyed\n", gpu_args[0]);
        break;
    default:
        break;
    }
}

uint32_t aemu_gpu_read(AemuMachine *m, uint32_t offset) {
    switch (offset & 0xFFF) {
    case GPU_REG_VERSION: return 1;
    case GPU_REG_WIDTH: return m->gpu_resource_width;
    case GPU_REG_HEIGHT: return m->gpu_resource_height;
    case GPU_REG_ENABLED: return (uint32_t)m->gpu_enabled;
    case GPU_REG_STATUS: return 0;
    case GPU_REG_COUNT: return 6;
    default: return 0;
    }
}

void aemu_gpu_flush(AemuMachine *m) {
    if (m->gpu_enabled && m->gpu_fb) m->fb_dirty = 1;
}
