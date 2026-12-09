# Builds the AEmulator Plus engine.
#   make ios     -> build/iphoneos/libaemuengine.a (device arm64)
#   make sim     -> build/iphonesimulator/libaemuengine.a (simulator arm64)
#   make host    -> build/host/engine_tests for the build machine
#   make kernels -> freestanding ARMv7/arm64 boot images used by the boot test
#   make test    -> unit tests
#   make boot    -> headless boot test (JIT off) with screenshots
CC ?= clang
IOS_MIN ?= 16.0
ZIG ?= zig
BROTLI := third_party/brotli
SRC := src/aemu_cpu.c src/aemu_cpu64.c src/aemu_vm.c src/aemu_machine.c src/aemu_binder.c \
       src/aemu_net.c src/aemu_brotli.c src/aemu_gpu.c src/aemu_cache.c src/aemu_boot.c
BROTLI_SRC := $(wildcard $(BROTLI)/common/*.c) $(wildcard $(BROTLI)/dec/*.c)
INCLUDES := -Iinclude -Isrc -I$(BROTLI)/include
CFLAGS := -std=c11 -D_DEFAULT_SOURCE -O2 -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare -pthread
KERNEL_CFLAGS := -Os -ffreestanding -fno-builtin -fno-stack-protector -fno-vectorize -fno-slp-vectorize

ifeq ($(shell uname -s),Darwin)
IOS_SDK := $(shell xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)
IOS_CC := xcrun --sdk iphoneos clang -arch arm64 -isysroot $(IOS_SDK) -miphoneos-version-min=$(IOS_MIN)
SIM_SDK := $(shell xcrun --sdk iphonesimulator --show-sdk-path 2>/dev/null)
SIM_CC := xcrun --sdk iphonesimulator clang -arch arm64 -isysroot $(SIM_SDK) -mios-simulator-version-min=$(IOS_MIN)
else
IOS_CC := clang
SIM_CC := clang
endif

.PHONY: all ios sim host test boot kernels clean

all: ios sim

ios:
	@mkdir -p build/iphoneos
	@for f in $(SRC) $(BROTLI_SRC); do \
	  out=build/iphoneos/$$(echo $$f | tr '/' '_' | sed 's/\.c$$/.o/'); \
	  echo "CC $$f"; $(IOS_CC) $(CFLAGS) $(INCLUDES) -c $$f -o $$out || exit 1; \
	done
	@rm -f build/iphoneos/libaemuengine.a
	ar rcs build/iphoneos/libaemuengine.a build/iphoneos/*.o
	@echo "built build/iphoneos/libaemuengine.a"

sim:
	@mkdir -p build/iphonesimulator
	@for f in $(SRC) $(BROTLI_SRC); do \
	  out=build/iphonesimulator/$$(echo $$f | tr '/' '_' | sed 's/\.c$$/.o/'); \
	  echo "CC $$f"; $(SIM_CC) $(CFLAGS) $(INCLUDES) -c $$f -o $$out || exit 1; \
	done
	@rm -f build/iphonesimulator/libaemuengine.a
	ar rcs build/iphonesimulator/libaemuengine.a build/iphonesimulator/*.o
	@echo "built build/iphonesimulator/libaemuengine.a"

host:
	@mkdir -p build/host
	$(CC) $(CFLAGS) $(INCLUDES) -o build/host/engine_tests $(SRC) $(BROTLI_SRC) tests/test_main.c

test: host
	./build/host/engine_tests

build/kernels/launcher32.bin: tests/kernels/launcher32.c tests/kernels/image.ld
	@mkdir -p build/kernels
	$(ZIG) cc -target arm-freestanding -mcpu=cortex_a9 -marm -c $(KERNEL_CFLAGS) $< -o build/kernels/launcher32.o
	$(ZIG) ld.lld -T tests/kernels/image.ld --oformat=binary -o $@ build/kernels/launcher32.o

build/kernels/launcher64.bin: tests/kernels/launcher64.c tests/kernels/head64.S tests/kernels/image.ld
	@mkdir -p build/kernels
	$(ZIG) cc -target aarch64-freestanding -c tests/kernels/head64.S -o build/kernels/head64.o
	$(ZIG) cc -target aarch64-freestanding -c $(KERNEL_CFLAGS) -mgeneral-regs-only $< -o build/kernels/launcher64.o
	$(ZIG) ld.lld -T tests/kernels/image.ld --oformat=binary -o $@ build/kernels/head64.o build/kernels/launcher64.o

kernels: build/kernels/launcher32.bin build/kernels/launcher64.bin

boot: kernels
	@mkdir -p build/host
	$(CC) $(CFLAGS) $(INCLUDES) -o build/host/boot_test $(SRC) $(BROTLI_SRC) tests/boot_test.c
	./build/host/boot_test build/boot build/boot

clean:
	rm -rf build
