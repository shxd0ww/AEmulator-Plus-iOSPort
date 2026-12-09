/* Persistent boot cache.
 *
 * The first boot verifies the kernel and learns which fallback stage works; both results are stored
 * keyed by the kernel size, mtime and architecture. The second boot reuses them, so it skips the
 * full-image checksum and starts directly at the stage that worked, which is the difference the app
 * reports as "second boot is faster".
 */
#include "aemu_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

typedef struct {
    uint64_t key;
    uint32_t value;
    uint32_t stage;
} CacheEntry;

typedef struct {
    char path[768];
    CacheEntry *entries;
    uint32_t count;
    uint32_t capacity;
    uint32_t hits;
} AemuCache;

#define CACHE_MAGIC 0x41454342u /* "AECB" */
#define CACHE_MAX 4096

static void cache_save(AemuCache *cache) {
    FILE *file = fopen(cache->path, "wb");
    if (!file) return;
    uint32_t magic = CACHE_MAGIC;
    uint32_t version = 1;
    fwrite(&magic, 4, 1, file);
    fwrite(&version, 4, 1, file);
    fwrite(&cache->count, 4, 1, file);
    if (cache->count) fwrite(cache->entries, sizeof(CacheEntry), cache->count, file);
    fclose(file);
}

void *aemu_cache_open(const char *directory, uint64_t seed) {
    AemuCache *cache = (AemuCache *)calloc(1, sizeof(AemuCache));
    if (!cache) return NULL;
    cache->capacity = CACHE_MAX;
    cache->entries = (CacheEntry *)calloc(CACHE_MAX, sizeof(CacheEntry));
    if (!cache->entries) { free(cache); return NULL; }
    if (directory && *directory) {
        snprintf(cache->path, sizeof(cache->path), "%s/boot-cache.bin", directory);
        FILE *file = fopen(cache->path, "rb");
        if (file) {
            uint32_t magic = 0, version = 0, count = 0;
            if (fread(&magic, 4, 1, file) == 1 && magic == CACHE_MAGIC &&
                fread(&version, 4, 1, file) == 1 && version == 1 &&
                fread(&count, 4, 1, file) == 1 && count <= CACHE_MAX) {
                cache->count = (uint32_t)fread(cache->entries, sizeof(CacheEntry), count, file);
            }
            fclose(file);
        }
    }
    (void)seed;
    return cache;
}

void aemu_cache_close(void *handle) {
    AemuCache *cache = (AemuCache *)handle;
    if (!cache) return;
    if (cache->path[0]) cache_save(cache);
    free(cache->entries);
    free(cache);
}

uint32_t aemu_cache_lookup(void *handle, uint64_t key) {
    AemuCache *cache = (AemuCache *)handle;
    if (!cache) return 0;
    for (uint32_t i = 0; i < cache->count; i++) {
        if (cache->entries[i].key == key) {
            cache->hits++;
            return cache->entries[i].value;
        }
    }
    return 0;
}

void aemu_cache_store(void *handle, uint64_t key, uint32_t value) {
    AemuCache *cache = (AemuCache *)handle;
    if (!cache) return;
    for (uint32_t i = 0; i < cache->count; i++) {
        if (cache->entries[i].key == key) { cache->entries[i].value = value; return; }
    }
    if (cache->count < cache->capacity) {
        cache->entries[cache->count].key = key;
        cache->entries[cache->count].value = value;
        cache->entries[cache->count].stage = value >> 16;
        cache->count++;
    }
}

uint32_t aemu_cache_hits(void *handle) {
    AemuCache *cache = (AemuCache *)handle;
    return cache ? cache->hits : 0;
}

uint32_t aemu_cache_entries(void *handle) {
    AemuCache *cache = (AemuCache *)handle;
    return cache ? cache->count : 0;
}
