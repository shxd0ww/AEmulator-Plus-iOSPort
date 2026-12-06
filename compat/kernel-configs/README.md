# Compat kernel configs

These are **fragments**, not full kernel configs. Merge them with the
matching upstream defconfig:

```sh
make ARCH=arm64 defconfig
scripts/kconfig/merge_config.sh .config compat/kernel-configs/arm64-5.15.config
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$(nproc)" Image
```

`scripts/build-compat-kernel.sh` does this for one selected family. The CI
only validates the fragments because a full kernel build is too large for the
normal iOS job. No kernel binary is committed to this repository.
