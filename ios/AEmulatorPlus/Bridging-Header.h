// Exposes the engine and zlib to Swift.
#import "aemu_engine.h"
#include <zlib.h>
#include <bzlib.h>

// RAR decoding (libarchive, vendored under Vendor/libarchive).
#include "archive.h"
#include "archive_entry.h"
