//
//  FlekGeodeUnzip.h
//  LiveContainerSwiftUI
//
//  Unpacks the zips Geode comes in, its mods (.geode files) among them, for
//  FlekGeode.swift.
//

#ifndef FlekGeodeUnzip_h
#define FlekGeodeUnzip_h

#include <stddef.h>

/// Unpacks every entry of the zip at `archivePath` into `destination`, a folder
/// that exists: entries stored, deflated or compressed with zstd, each checked
/// against its CRC-32. 0 once all are written; otherwise non-zero, with what
/// went wrong in `error`, and whatever was written so far left for the caller
/// to throw away.
int FlekGeodeUnzip(const char *archivePath, const char *destination, char *error, size_t errorSize);

#endif /* FlekGeodeUnzip_h */
