//
//  FlekGeodeUnzip.c
//  LiveContainerSwiftUI
//
//  Geode's mods are zips, and some compress their entries with zstd (zip
//  method 93): Globed does, for all but one of them. The libarchive iOS comes
//  with cannot read those, and extract() (unarchive.m) wrote the one entry it
//  could and still reported success. So FlekDeck never got such a mod unpacked
//  before the game started, and the loader unpacked it as the game started,
//  too late for it to be signed. The loader reads zstd itself, and so does
//  this, with zstd's own decompressor (zstddeclib.h). Deflate goes through the
//  Compression framework, whose ZLIB is the raw deflate zips hold.
//

#include "FlekGeodeUnzip.h"

#include <compression.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// zstd's decompressor, kept to this file: none of its names leave the
// framework, and its warnings are its own.
#define ZSTDLIB_VISIBLE __attribute__((visibility("hidden")))
#define ZSTDLIB_HIDDEN __attribute__((visibility("hidden")))
#define ZSTDERRORLIB_VISIBLE __attribute__((visibility("hidden")))
#define ZSTDERRORLIB_HIDDEN __attribute__((visibility("hidden")))
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#pragma GCC visibility push(hidden)
#include "zstddeclib.h"
#pragma GCC visibility pop
#pragma clang diagnostic pop

// Far beyond any mod or Geode's own resources, and short of what one entry
// could be held in memory as.
#define FLEK_MAX_ENTRY_SIZE (1ULL << 30)
#define FLEK_MAX_TOTAL_SIZE (4ULL << 30)

static int fail(char *error, size_t errorSize, const char *format, ...) __attribute__((format(printf, 3, 4)));

static int fail(char *error, size_t errorSize, const char *format, ...) {
    if (error && errorSize > 0) {
        va_list arguments;
        va_start(arguments, format);
        vsnprintf(error, errorSize, format, arguments);
        va_end(arguments);
    }
    return 1;
}

static uint16_t read16(const uint8_t *p) {
    return (uint16_t)(p[0] | p[1] << 8);
}

static uint32_t read32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint64_t read64(const uint8_t *p) {
    return (uint64_t)read32(p) | (uint64_t)read32(p + 4) << 32;
}

// CRC-32 the way zip computes it (reflected, polynomial 0xEDB88320).
static uint32_t crcTable[256];
static pthread_once_t crcTableOnce = PTHREAD_ONCE_INIT;

static void buildCRCTable(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int bit = 0; bit < 8; bit++) {
            c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
        }
        crcTable[i] = c;
    }
}

static uint32_t crc32Of(const uint8_t *data, size_t size) {
    pthread_once(&crcTableOnce, buildCRCTable);
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < size; i++) {
        c = crcTable[(c ^ data[i]) & 0xFF] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFFu;
}

// A name that stays inside the destination: relative, no "..", no backslashes.
static bool isSafeName(const char *name) {
    if (name[0] == '\0' || name[0] == '/' || strchr(name, '\\')) {
        return false;
    }
    const char *part = name;
    while (true) {
        const char *slash = strchr(part, '/');
        size_t length = slash ? (size_t)(slash - part) : strlen(part);
        if (length == 2 && part[0] == '.' && part[1] == '.') {
            return false;
        }
        if (!slash) {
            return true;
        }
        part = slash + 1;
    }
}

// The folders between the destination (`path` up to `from`) and the entry.
static bool makeParents(char *path, size_t from) {
    for (char *p = path + from + 1; *p; p++) {
        if (*p != '/') {
            continue;
        }
        *p = '\0';
        bool made = mkdir(path, 0755) == 0 || errno == EEXIST;
        *p = '/';
        if (!made) {
            return false;
        }
    }
    return true;
}

static bool writeFile(const char *path, const uint8_t *data, size_t size) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
    if (fd < 0) {
        return false;
    }
    size_t written = 0;
    while (written < size) {
        ssize_t count = write(fd, data + written, size - written);
        if (count < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return false;
        }
        written += (size_t)count;
    }
    return close(fd) == 0;
}

typedef struct {
    const uint8_t *zip;
    size_t size;
    const char *destination;
    size_t destinationLength;
    uint64_t total;
    ZSTD_DCtx *zstd;
    char *error;
    size_t errorSize;
} Unzip;

// One entry, from its central directory record.
static int unzipEntry(Unzip *unzip, const uint8_t *record, const char *name, size_t nameLength) {
    uint16_t flags = read16(record + 8);
    uint16_t method = read16(record + 10);
    uint32_t crc = read32(record + 16);
    uint64_t compressed = read32(record + 20);
    uint64_t uncompressed = read32(record + 24);
    uint16_t extraLength = read16(record + 30);
    uint64_t localOffset = read32(record + 42);

    // Zip64 gives the sizes and the offset, in that order, for whichever of
    // them the record marks as too large for it.
    const uint8_t *extra = record + 46 + nameLength;
    const uint8_t *extraEnd = extra + extraLength;
    while (extraEnd - extra >= 4) {
        uint16_t tag = read16(extra);
        uint16_t length = read16(extra + 2);
        const uint8_t *field = extra + 4;
        if ((size_t)(extraEnd - field) < length) {
            break;
        }
        if (tag == 0x0001) {
            const uint8_t *fieldEnd = field + length;
            if (uncompressed == 0xFFFFFFFF && fieldEnd - field >= 8) {
                uncompressed = read64(field);
                field += 8;
            }
            if (compressed == 0xFFFFFFFF && fieldEnd - field >= 8) {
                compressed = read64(field);
                field += 8;
            }
            if (localOffset == 0xFFFFFFFF && fieldEnd - field >= 8) {
                localOffset = read64(field);
            }
            break;
        }
        extra = field + length;
    }

    if (flags & 1) {
        return fail(unzip->error, unzip->errorSize, "%s is encrypted", name);
    }
    if (!isSafeName(name)) {
        return fail(unzip->error, unzip->errorSize, "%s would be written outside the folder", name);
    }

    char *path = malloc(unzip->destinationLength + 1 + nameLength + 1);
    if (!path) {
        return fail(unzip->error, unzip->errorSize, "out of memory");
    }
    memcpy(path, unzip->destination, unzip->destinationLength);
    path[unzip->destinationLength] = '/';
    memcpy(path + unzip->destinationLength + 1, name, nameLength + 1);

    int result = 0;
    uint8_t *buffer = NULL;
    if (!makeParents(path, unzip->destinationLength)) {
        result = fail(unzip->error, unzip->errorSize, "cannot make a folder for %s: %s", name, strerror(errno));
        goto done;
    }
    if (name[nameLength - 1] == '/') {
        if (mkdir(path, 0755) != 0 && errno != EEXIST) {
            result = fail(unzip->error, unzip->errorSize, "cannot make %s: %s", name, strerror(errno));
        }
        goto done;
    }

    if (unzip->size < 30 || localOffset > unzip->size - 30 || read32(unzip->zip + localOffset) != 0x04034b50) {
        result = fail(unzip->error, unzip->errorSize, "%s has no local header", name);
        goto done;
    }
    uint64_t dataOffset = localOffset + 30 + read16(unzip->zip + localOffset + 26) + read16(unzip->zip + localOffset + 28);
    if (dataOffset > unzip->size || compressed > unzip->size - dataOffset) {
        result = fail(unzip->error, unzip->errorSize, "%s runs past the end of the archive", name);
        goto done;
    }
    unzip->total += uncompressed;
    if (uncompressed > FLEK_MAX_ENTRY_SIZE || unzip->total > FLEK_MAX_TOTAL_SIZE) {
        result = fail(unzip->error, unzip->errorSize, "%s is too large", name);
        goto done;
    }
    const uint8_t *data = unzip->zip + dataOffset;
    const uint8_t *contents = NULL;
    switch (method) {
        case 0: // stored
            if (compressed != uncompressed) {
                result = fail(unzip->error, unzip->errorSize, "%s has two sizes", name);
                goto done;
            }
            contents = data;
            break;
        case 8: // deflate
            buffer = malloc(uncompressed ? (size_t)uncompressed : 1);
            if (!buffer) {
                result = fail(unzip->error, unzip->errorSize, "out of memory for %s", name);
                goto done;
            }
            if (uncompressed > 0 &&
                compression_decode_buffer(buffer, (size_t)uncompressed, data, (size_t)compressed, NULL, COMPRESSION_ZLIB) != uncompressed) {
                result = fail(unzip->error, unzip->errorSize, "cannot inflate %s", name);
                goto done;
            }
            contents = buffer;
            break;
        case 93: { // zstd
            if (!unzip->zstd && !(unzip->zstd = ZSTD_createDCtx())) {
                result = fail(unzip->error, unzip->errorSize, "out of memory for %s", name);
                goto done;
            }
            buffer = malloc(uncompressed ? (size_t)uncompressed : 1);
            if (!buffer) {
                result = fail(unzip->error, unzip->errorSize, "out of memory for %s", name);
                goto done;
            }
            size_t made = ZSTD_decompressDCtx(unzip->zstd, buffer, (size_t)uncompressed, data, (size_t)compressed);
            if (ZSTD_isError(made) || made != uncompressed) {
                result = fail(unzip->error, unzip->errorSize, "cannot decompress %s (zstd)", name);
                goto done;
            }
            contents = buffer;
            break;
        }
        default:
            result = fail(unzip->error, unzip->errorSize, "%s uses compression method %u", name, method);
            goto done;
    }
    if (crc32Of(contents, (size_t)uncompressed) != crc) {
        result = fail(unzip->error, unzip->errorSize, "%s is damaged", name);
        goto done;
    }
    if (!writeFile(path, contents, (size_t)uncompressed)) {
        result = fail(unzip->error, unzip->errorSize, "cannot write %s: %s", name, strerror(errno));
    }

done:
    free(buffer);
    free(path);
    return result;
}

static int unzipMapped(Unzip *unzip) {
    const uint8_t *zip = unzip->zip;
    size_t size = unzip->size;

    // The end of central directory record, which a comment of up to 64 KB may
    // follow.
    size_t end = SIZE_MAX;
    size_t lowest = size > 22 + 0xFFFF ? size - 22 - 0xFFFF : 0;
    for (size_t at = size - 22;; at--) {
        if (read32(zip + at) == 0x06054b50) {
            end = at;
            break;
        }
        if (at == lowest) {
            break;
        }
    }
    if (end == SIZE_MAX) {
        return fail(unzip->error, unzip->errorSize, "not a zip");
    }
    uint64_t count = read16(zip + end + 10);
    uint64_t directorySize = read32(zip + end + 12);
    uint64_t directoryOffset = read32(zip + end + 16);
    if (count == 0xFFFF || directorySize == 0xFFFFFFFF || directoryOffset == 0xFFFFFFFF) {
        // Zip64 keeps the real values in an end record of its own, which a
        // locator just before this record points to.
        if (end < 20 || read32(zip + end - 20) != 0x07064b50) {
            return fail(unzip->error, unzip->errorSize, "zip64 locator missing");
        }
        uint64_t record = read64(zip + end - 20 + 8);
        if (size < 56 || record > size - 56 || read32(zip + record) != 0x06064b50) {
            return fail(unzip->error, unzip->errorSize, "zip64 end record missing");
        }
        count = read64(zip + record + 32);
        directorySize = read64(zip + record + 40);
        directoryOffset = read64(zip + record + 48);
    }
    if (directoryOffset > size || directorySize > size - directoryOffset) {
        return fail(unzip->error, unzip->errorSize, "the central directory runs past the end of the archive");
    }

    const uint8_t *record = zip + directoryOffset;
    const uint8_t *directoryEnd = record + directorySize;
    for (uint64_t i = 0; i < count; i++) {
        if (directoryEnd - record < 46 || read32(record) != 0x02014b50) {
            return fail(unzip->error, unzip->errorSize, "the central directory is damaged");
        }
        size_t nameLength = read16(record + 28);
        size_t recordSize = 46 + nameLength + read16(record + 30) + read16(record + 32);
        if ((size_t)(directoryEnd - record) < recordSize || nameLength == 0 || memchr(record + 46, '\0', nameLength)) {
            return fail(unzip->error, unzip->errorSize, "the central directory is damaged");
        }
        char *name = malloc(nameLength + 1);
        if (!name) {
            return fail(unzip->error, unzip->errorSize, "out of memory");
        }
        memcpy(name, record + 46, nameLength);
        name[nameLength] = '\0';
        int result = unzipEntry(unzip, record, name, nameLength);
        free(name);
        if (result != 0) {
            return result;
        }
        record += recordSize;
    }
    return 0;
}

int FlekGeodeUnzip(const char *archivePath, const char *destination, char *error, size_t errorSize) {
    if (error && errorSize > 0) {
        error[0] = '\0';
    }
    int fd = open(archivePath, O_RDONLY);
    if (fd < 0) {
        return fail(error, errorSize, "cannot open the archive: %s", strerror(errno));
    }
    struct stat info;
    if (fstat(fd, &info) != 0 || info.st_size < 22) {
        close(fd);
        return fail(error, errorSize, "not a zip");
    }
    size_t size = (size_t)info.st_size;
    const uint8_t *zip = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (zip == MAP_FAILED) {
        return fail(error, errorSize, "cannot read the archive: %s", strerror(errno));
    }
    Unzip unzip = {
        .zip = zip,
        .size = size,
        .destination = destination,
        .destinationLength = strlen(destination),
        .error = error,
        .errorSize = errorSize,
    };
    int result = unzipMapped(&unzip);
    if (unzip.zstd) {
        ZSTD_freeDCtx(unzip.zstd);
    }
    munmap((void *)zip, size);
    return result;
}
