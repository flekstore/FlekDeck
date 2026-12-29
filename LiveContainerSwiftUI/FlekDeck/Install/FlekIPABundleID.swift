//
//  FlekIPABundleID.swift
//  LiveContainerSwiftUI
//
//  The bundle ID inside an IPA, read before the IPA is unpacked: the zip's
//  central directory is read for the one Info.plist at Payload/<name>.app,
//  and that entry alone is inflated. An install learns from it which installed
//  app it is likely to replace, so that its progress shows on that app's icon
//  from the start rather than on a tile of its own (`LCInstallQueue`).
//
//  Nil whenever the archive isn't laid out that way or can't be read: the
//  install then finds out once it has unpacked the IPA, as it always has.
//

import Compression
import Foundation

enum FlekIPABundleID {
    /// The bundle ID of the app in the IPA at `url`, a local file: one the
    /// file picker handed over as well, readable only within its scope.
    static func read(fromIPAAt url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let directory = centralDirectory(in: handle),
              let entry = infoPlistEntry(in: directory),
              let data = contents(of: entry, in: handle),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = (plist["CFBundleIdentifier"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !identifier.isEmpty else { return nil }
        return identifier
    }

    private struct Entry {
        let method: UInt16
        let compressedSize: UInt64
        let size: UInt64
        let localHeaderOffset: UInt64
    }

    /// An Info.plist is a few kilobytes; one far bigger isn't worth reading.
    private static let plistLimit: UInt64 = 4 << 20
    /// The directory runs to about a hundred bytes per file in the app.
    private static let directoryLimit: UInt64 = 64 << 20

    private static let endSignature: UInt32 = 0x0605_4b50
    private static let zip64LocatorSignature: UInt32 = 0x0706_4b50
    private static let zip64EndSignature: UInt32 = 0x0606_4b50
    private static let entrySignature: UInt32 = 0x0201_4b50
    private static let localHeaderSignature: UInt32 = 0x0403_4b50

    private static func centralDirectory(in handle: FileHandle) -> Data? {
        guard let size = try? handle.seekToEnd(), size >= 22 else { return nil }
        // The end record takes the last 22 bytes, followed by a comment of at
        // most 65535.
        let tailLength = min(size, 22 + 65_535)
        guard let tail = read(handle, at: size - tailLength, count: Int(tailLength)),
              let end = lastEndRecord(in: tail) else { return nil }
        var offset = UInt64(tail.u32(end + 16))
        var length = UInt64(tail.u32(end + 12))
        if offset == 0xFFFF_FFFF || length == 0xFFFF_FFFF {
            // ZIP64, for an archive past 4 GB: the locator just before the end
            // record says where the 64-bit one is.
            guard end >= 20, tail.u32(end - 20) == zip64LocatorSignature,
                  let record = read(handle, at: tail.u64(end - 20 + 8), count: 56),
                  record.u32(0) == zip64EndSignature else { return nil }
            length = record.u64(40)
            offset = record.u64(48)
        }
        guard length >= 46, length <= directoryLimit, offset <= size, length <= size - offset else { return nil }
        return read(handle, at: offset, count: Int(length))
    }

    private static func lastEndRecord(in tail: Data) -> Int? {
        var at = tail.count - 22
        while at >= 0 {
            if tail.u32(at) == endSignature { return at }
            at -= 1
        }
        return nil
    }

    private static func infoPlistEntry(in directory: Data) -> Entry? {
        var at = 0
        while at + 46 <= directory.count, directory.u32(at) == entrySignature {
            let flags = directory.u16(at + 8)
            let method = directory.u16(at + 10)
            var compressed = UInt64(directory.u32(at + 20))
            var size = UInt64(directory.u32(at + 24))
            let nameLength = Int(directory.u16(at + 28))
            let extraLength = Int(directory.u16(at + 30))
            let commentLength = Int(directory.u16(at + 32))
            var localOffset = UInt64(directory.u32(at + 42))
            let nameStart = at + 46
            let next = nameStart + nameLength + extraLength + commentLength
            guard next <= directory.count else { return nil }
            let nameBytes = directory.subdata(in: directory.startIndex + nameStart
                                                ..< directory.startIndex + nameStart + nameLength)
            if isAppInfoPlist(String(decoding: nameBytes, as: UTF8.self)) {
                // Encrypted, which no IPA is.
                guard flags & 1 == 0 else { return nil }
                if size == 0xFFFF_FFFF || compressed == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                    // The ZIP64 extra field holds those of the three that are
                    // full, in this order.
                    var field = nameStart + nameLength
                    let extraEnd = field + extraLength
                    while field + 4 <= extraEnd {
                        let id = directory.u16(field)
                        let fieldLength = Int(directory.u16(field + 2))
                        if id == 0x0001 {
                            var value = field + 4
                            let valueEnd = min(value + fieldLength, extraEnd)
                            if size == 0xFFFF_FFFF, value + 8 <= valueEnd {
                                size = directory.u64(value)
                                value += 8
                            }
                            if compressed == 0xFFFF_FFFF, value + 8 <= valueEnd {
                                compressed = directory.u64(value)
                                value += 8
                            }
                            if localOffset == 0xFFFF_FFFF, value + 8 <= valueEnd {
                                localOffset = directory.u64(value)
                            }
                            break
                        }
                        field += 4 + fieldLength
                    }
                }
                return Entry(method: method, compressedSize: compressed, size: size,
                             localHeaderOffset: localOffset)
            }
            at = next
        }
        return nil
    }

    /// `Payload/<name>.app/Info.plist`: the app's own, not one further in, in
    /// an extension or a watch app.
    private static func isAppInfoPlist(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 3
            && parts[0].lowercased() == "payload"
            && parts[1].lowercased().hasSuffix(".app")
            && parts[2] == "Info.plist"
    }

    private static func contents(of entry: Entry, in handle: FileHandle) -> Data? {
        guard entry.size > 0, entry.size <= plistLimit,
              entry.compressedSize > 0, entry.compressedSize <= plistLimit,
              let header = read(handle, at: entry.localHeaderOffset, count: 30),
              header.u32(0) == localHeaderSignature else { return nil }
        // The local header's own name and extra field, which need not match
        // the directory's, come before the data.
        let dataOffset = entry.localHeaderOffset + 30 + UInt64(header.u16(26)) + UInt64(header.u16(28))
        guard let stored = read(handle, at: dataOffset, count: Int(entry.compressedSize)) else { return nil }
        switch entry.method {
        case 0:
            return stored
        case 8:
            return inflate(stored, size: Int(entry.size))
        default:
            return nil
        }
    }

    /// Raw DEFLATE, which is what COMPRESSION_ZLIB decodes: no zlib header.
    private static func inflate(_ data: Data, size: Int) -> Data? {
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int in
                guard let destination = out.bindMemory(to: UInt8.self).baseAddress,
                      let source = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(destination, size, source, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? output : nil
    }

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) -> Data? {
        guard count > 0 else { return nil }
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
            return data
        } catch {
            return nil
        }
    }
}

/// Little-endian fields, by offset from the start of the data.
private extension Data {
    func u16(_ at: Int) -> UInt16 {
        UInt16(self[startIndex + at]) | UInt16(self[startIndex + at + 1]) << 8
    }

    func u32(_ at: Int) -> UInt32 {
        UInt32(u16(at)) | UInt32(u16(at + 2)) << 16
    }

    func u64(_ at: Int) -> UInt64 {
        UInt64(u32(at)) | UInt64(u32(at + 4)) << 32
    }
}
