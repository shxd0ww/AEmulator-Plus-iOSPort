#!/usr/bin/env python3
"""Kernel fbdev compatibility fixes for old Android gralloc HALs.

- DRM fbdev rejects a double-height virtual framebuffer before clamping it,
  so gralloc_open() fails and FramebufferNativeWindow dereferences null.
- virtio-gpu's fbdev never sets fix.smem_len, so gralloc cannot mmap fb0.
"""

from pathlib import Path
import sys

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(".")


def patch(relative, old, new):
    path = root / relative
    if not path.exists():
        return
    text = path.read_text()
    if old in text:
        path.write_text(text.replace(old, new, 1))


patch(
    "drivers/gpu/drm/drm_fb_helper.c",
    """\tif (var->bits_per_pixel > fb->format->cpp[0] * 8 ||
\t    var->xres > fb->width || var->yres > fb->height ||
\t    var->xres_virtual > fb->width || var->yres_virtual > fb->height) {
""",
    """\tif (var->bits_per_pixel > fb->format->cpp[0] * 8 ||
\t    var->xres > fb->width || var->yres > fb->height) {
""",
)

patch(
    "drivers/gpu/drm/virtio/virtgpu_fb.c",
    """\tinfo->screen_size = obj->gem_base.size;
\tdrm_fb_helper_fill_fix(info, fb->pitches[0], fb->format->depth);
""",
    """\tinfo->screen_size = obj->gem_base.size;
\t/* Old Android gralloc requires a non-zero smem_len to mmap fb0. */
\tinfo->fix.smem_len = info->screen_size;
\tdrm_fb_helper_fill_fix(info, fb->pitches[0], fb->format->depth);
""",
)
