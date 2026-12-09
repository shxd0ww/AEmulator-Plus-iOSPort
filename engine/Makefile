# Builds the AEmulator Plus engine.
#   make ios     -> build/iphoneos/libaemuengine.a (device arm64)
#   make sim     -> build/iphonesimulator/libaemuengine.a (simulator arm64)
#   make host    -> build/host/engine_tests for the build machine
#   make test    -> build and run the engine unit tests
CC ?= clang
IOS_MIN ?= 16.0
BROTLI := third_party/brotli
SRC := src/aemu_cpu.c src/aemu_machine.c src/aemu_binder.c src/aemu_net.c src/aemu_brotli.c
BROTLI_SRC := $(wildcard $(BROTLI)/common/*.c) $(wildcard $(BROTLI)/dec/*.c)
INCLUDES := -Iinclude -Isrc -I$(BROTLI)/include
CFLAGS := -std=c11 -D_DEFAULT_SOURCE -O2 -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare -pthread

ifeq ($(shell uname -s),Darwin)
IOS_SDK := $(shell xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)
IOS_CC := xcrun --sdk iphoneos clang -arch arm64 -isysroot $(IOS_SDK) -miphoneos-version-min=$(IOS_MIN)
SIM_SDK := $(shell xcrun --sdk iphonesimulator --show-sdk-path 2>/dev/null)
SIM_CC := xcrun --sdk iphonesimulator clang -arch arm64 -isysroot $(SIM_SDK) -mios-simulator-version-min=$(IOS_MIN)
else
IOS_CC := clang
SIM_CC := clang
endif

.PHONY: all ios sim host test clean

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

clean:
	rm -rf build
