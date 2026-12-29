//
//  FlekGeodePatcher.h
//  LiveContainerSwiftUI
//
//  Prepares Geometry Dash's executable for Geode without JIT, for
//  FlekGeodeJITLess.swift. FlekGeodePatcher.c says how.
//

#ifndef FlekGeodePatcher_h
#define FlekGeodePatcher_h

#include <stddef.h>
#include <stdint.h>

/// The hooks and patches Geode's binaries ask for: the functions of the game
/// they hook and the bytes they change in it, read from the markers Geode
/// leaves in each binary for this.
typedef struct FlekGeodeHooks FlekGeodeHooks;

FlekGeodeHooks *FlekGeodeHooksCreate(void);
void FlekGeodeHooksFree(FlekGeodeHooks *hooks);

/// Adds what the binary at `path` asks for. The number of markers it holds,
/// or -1 with the reason in `error` when it can't be read.
int FlekGeodeHooksAddBinary(FlekGeodeHooks *hooks, const char *path, char *error, size_t errorSize);

/// SHA-256 of everything added, in an order that doesn't depend on the order
/// the binaries were added in. With the game's own, it tells whether the game
/// was prepared for these hooks already.
void FlekGeodeHooksDigest(const FlekGeodeHooks *hooks, uint8_t digest[32]);

/// What a preparation did.
typedef struct {
    /// Functions given a jump to the handler.
    uint32_t hooked;
    /// Hooks left out: outside the game's code, too close to another hook, or
    /// past the room there is for them.
    uint32_t skipped;
    /// Byte patches written.
    uint32_t patched;
    /// Where Geode writes its handler's address, from the start of the game's
    /// image: what --geode:use-common-handler-offset takes.
    uint64_t handlerSpaceOffset;
} FlekGeodePatchResult;

/// Writes to `outputPath` a copy of the executable at `originalPath`, which
/// must be one no hooks were written into, with the hooks in place and
/// `patchKey` (64 characters) recorded in it. 0 when done; otherwise -1, with
/// the reason in `error` and nothing to rely on at `outputPath`.
int FlekGeodePatchGame(const char *originalPath, const char *outputPath, const FlekGeodeHooks *hooks,
                       const char *patchKey, FlekGeodePatchResult *result, char *error, size_t errorSize);

/// Whether the executable at `path` was prepared by FlekGeodePatchGame: 1,
/// with the key it records in `key`; 0 when it holds no hooks; -1 when it
/// can't be read or holds hooks written some other way, with the reason in
/// `error`.
int FlekGeodeReadPatchKey(const char *path, char key[65], char *error, size_t errorSize);

#endif /* FlekGeodePatcher_h */
