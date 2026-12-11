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
        if "info->fix.smem_len = info->fix.line_length" in text and "fill_var" in old:
            return
        if "static struct fb_ops virtio_gpufb_ops = {" in old and "virtio_gpu_fb_write" in text:
            return
        if "info->screen_base = obj->vmap" in new and "info->screen_base = obj->vmap" in text:
            return
        if ".fb_write = virtio_gpu_fb_write" in new and ".fb_write = virtio_gpu_fb_write" in text:
            return
        path.write_text(text.replace(old, new, 1))


# A plain fork must inherit the parent's TLS pointer. ARM's copy_thread()
# only sets tp_value[0] for CLONE_SETTLS, so a forked child otherwise runs
# with a NULL TLS pointer and crashes on the first errno-setting libc path.
patch(
    "arch/arm/kernel/process.c",
    """\tif (clone_flags & CLONE_SETTLS)
\t\tthread->tp_value[0] = childregs->ARM_r3;
\tthread->tp_value[1] = get_tpuser();""",
    """\tif (clone_flags & CLONE_SETTLS)
\t\tthread->tp_value[0] = childregs->ARM_r3;
\telse
\t\tthread->tp_value[0] = current_thread_info()->tp_value[0];
\tthread->tp_value[1] = get_tpuser();""",
)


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
\tdrm_fb_helper_fill_var(info, &vfbdev->helper,
\t                       sizes->fb_width, sizes->fb_height);
""",
    """\tinfo->screen_size = obj->gem_base.size;
\tdrm_fb_helper_fill_fix(info, fb->pitches[0], fb->format->depth);
\tdrm_fb_helper_fill_var(info, &vfbdev->helper,
\t                       sizes->fb_width, sizes->fb_height);
\t/* Old Android gralloc mmaps and clears smem_len. Expose only the visible
\t * scanout so its initial memset does not clear the whole 4 MiB object.
\t * Set this after fill_var: fill_var is what writes var.yres. */
\tinfo->fix.smem_len = info->fix.line_length * info->var.yres;
""",
)


# fb_sys_write() writes through screen_base, while the generic fbdev dirty
# path copies from screen_buffer. Point both at the shadow so pwrite() and
# mmap() updates reach the real virtio-gpu resource.
patch(
    "drivers/gpu/drm/drm_fb_helper.c",
    "\t\tfbi->screen_buffer = shadow;\n",
    "\t\tfbi->screen_buffer = shadow;\n\t\tfbi->screen_base = (char __iomem *)shadow;\n",
)


# The old virtio-gpu fbdev only flushes on fillrect/imageblit. Android gralloc
# writes through /dev/fb0 and then flips; flush the full scanout on write and
# pan so those frames reach the host.
patch(
    "drivers/gpu/drm/virtio/virtgpu_fb.c",
    "static struct fb_ops virtio_gpufb_ops = {\n",
    """static ssize_t virtio_gpu_fb_write(struct fb_info *info, const char __user *buf,
                                  size_t count, loff_t *ppos)
{
    struct virtio_gpu_fbdev *vfbdev = info->par;
    u64 started = ktime_get_ns();
    ssize_t ret = fb_sys_write(info, buf, count, ppos);
    if (ret > 0) {
        virtio_gpu_dirty_update(&vfbdev->vgfb, false, 0, 0,
                                info->var.xres, info->var.yres);
    }
    pr_info_ratelimited("aemu-fb: write bytes=%zu ret=%zd dur_us=%llu\\n",
                        count, ret, div_u64(ktime_get_ns() - started, 1000));
    return ret;
}

static int virtio_gpu_fb_pan_display(struct fb_var_screeninfo *var,
                                     struct fb_info *info)
{
    struct virtio_gpu_fbdev *vfbdev = info->par;
    u64 started = ktime_get_ns();
    int ret = drm_fb_helper_pan_display(var, info);
    if (!ret) {
        virtio_gpu_dirty_update(&vfbdev->vgfb, true, 0, 0,
                                info->var.xres, info->var.yres);
        schedule_delayed_work(&vfbdev->work, VIRTIO_GPU_FBCON_POLL_PERIOD);
    }
    pr_info_ratelimited("aemu-fb: pan ret=%d dur_us=%llu\\n",
                        ret, div_u64(ktime_get_ns() - started, 1000));
    return ret;
}

static struct fb_ops virtio_gpufb_ops = {
""",
)
patch(
    "drivers/gpu/drm/virtio/virtgpu_fb.c",
    "\t.fb_imageblit = virtio_gpu_3d_imageblit,\n",
    "\t.fb_imageblit = virtio_gpu_3d_imageblit,\n\t.fb_write = virtio_gpu_fb_write,\n\t.fb_pan_display = virtio_gpu_fb_pan_display,\n",
)
patch(
    "drivers/gpu/drm/virtio/virtgpu_fb.c",
    "\tinfo->screen_buffer = obj->vmap;\n",
    "\tinfo->screen_buffer = obj->vmap;\n\tinfo->screen_base = obj->vmap;\n",
)

# The 4.19 virtio-gpu driver returns -ENODEV from gem_prime_mmap, so old
# gralloc's mmap(fb0) fails. Map the object's backing pages directly.
patch(
    "drivers/gpu/drm/virtio/virtgpu_prime.c",
    """int virtgpu_gem_prime_mmap(struct drm_gem_object *obj,
\t\t       struct vm_area_struct *area)
{
\treturn -ENODEV;
}""",
    """int virtgpu_gem_prime_mmap(struct drm_gem_object *obj,
\t\t       struct vm_area_struct *vma)
{
\tstruct virtio_gpu_object *bo = gem_to_virtio_gpu_obj(obj);
\tstruct scatterlist *sg;
\tunsigned long offset, addr, size;
\tint i;

\tif (!bo->pages)
\t\treturn -ENODEV;

\toffset = vma->vm_pgoff << PAGE_SHIFT;
\tsize = vma->vm_end - vma->vm_start;
\tif (offset + size > obj->size)
\t\treturn -EINVAL;

\taddr = vma->vm_start;
\tfor_each_sg(bo->pages->sgl, sg, bo->pages->nents, i) {
\t\tunsigned long len = sg->length;
\t\tunsigned long pfn;

\t\tif (offset >= len) {
\t\t\toffset -= len;
\t\t\tcontinue;
\t\t}

\t\tlen -= offset;
\t\tif (len > size)
\t\t\tlen = size;
\t\tpfn = page_to_pfn(sg_page(sg)) + (offset >> PAGE_SHIFT);
\t\tif (remap_pfn_range(vma, addr, pfn, len, vma->vm_page_prot))
\t\t\treturn -EAGAIN;

\t\taddr += len;
\t\tsize -= len;
\t\toffset = 0;
\t\tif (!size)
\t\t\tbreak;
\t}

\treturn size ? -EINVAL : 0;
}""",
)
