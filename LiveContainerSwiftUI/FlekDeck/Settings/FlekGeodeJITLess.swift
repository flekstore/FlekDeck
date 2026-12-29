//
//  FlekGeodeJITLess.swift
//  LiveContainerSwiftUI
//
//  Geode without JIT. Geode hooks the game by writing jumps into its code as
//  it runs, which takes JIT, and on a device with TXM FlekJIT's VPN for as
//  long as the game runs. Without JIT, FlekDeck writes those jumps into the
//  game's executable before the launch instead (FlekGeodePatcher.c), for the
//  functions Geode's loader and the mods it will load ask for, and signs the
//  result like any app. TweakLoader.m then tells Geode where they lead.
//
//  Mods that patch the game while it runs can't work this way. Their mod.json
//  says so ("requires-patching"), and Geode leaves them out.
//
//  The executable as it came is kept beside it, hidden, so that each
//  preparation starts from it and the game can be put back for JIT or without
//  Geode. Being in the app's bundle, it goes with the bundle when the game is
//  updated or reinstalled; being hidden, the signing leaves it out (ZSigner).
//

import CryptoKit
import Foundation

extension FlekGeode {
    /// One preparation or putting back at a time: a launch and the settings
    /// page can ask at once, and both write the same files.
    private static let gameQueue = DispatchQueue(label: "com.flekdeck.geode.game")

    /// Before a launch with Geode on: the executable with Geode's hooks written
    /// in when the game starts without JIT, or as it came when it starts with
    /// JIT, which writes them itself. True when the executable was replaced,
    /// so that it is patched and signed again.
    static func prepareGame(bundle: URL, dataFolder: URL, withoutJIT: Bool) throws -> Bool {
        try gameQueue.sync {
            try prepareGameNow(bundle: bundle, dataFolder: dataFolder, withoutJIT: withoutJIT)
        }
    }

    /// With Geode off: the game as it came, if a preparation is in it, as its
    /// hooks would otherwise lead nowhere. True when the executable was
    /// replaced.
    static func restoreGame(bundle: URL) throws -> Bool {
        try gameQueue.sync {
            let game = try GameFiles(bundle: bundle)
            return try game.putBack(from: game.state())
        }
    }

    private static func prepareGameNow(bundle: URL, dataFolder: URL, withoutJIT: Bool) throws -> Bool {
        let game = try GameFiles(bundle: bundle)
        let state = try game.state()
        guard withoutJIT else {
            return try game.putBack(from: state)
        }
        let fm = FileManager.default
        switch state {
        case .asItCame:
            // The game as installed, or as updated since: kept as the one to
            // start from from now on.
            try? fm.removeItem(at: game.original)
            try fm.copyItem(at: game.executable, to: game.original)
        case .prepared:
            guard fm.fileExists(atPath: game.original.path) else {
                throw Failure.jitLess("lc.flek.geode.error.noOriginal".loc)
            }
        }

        guard let hooks = FlekGeodeHooksCreate() else {
            throw Failure.jitLess("out of memory")
        }
        defer {
            FlekGeodeHooksFree(hooks)
        }
        var reason = [CChar](repeating: 0, count: 512)
        let capacity = reason.count
        for binary in geodeBinaries(in: dataFolder) {
            if FlekGeodeHooksAddBinary(hooks, binary.path, &reason, capacity) < 0 {
                // Its hooks go unwritten, which Geode reports for the mod.
                NSLog("[FlekGeode] \(binary.lastPathComponent) not read for hooks: \(String(cString: reason))")
            }
        }

        let key = try patchKey(original: game.original, hooks: hooks)
        if case .prepared(let current) = state, current == key {
            return false
        }
        var result = FlekGeodePatchResult()
        try? fm.removeItem(at: game.staging)
        guard FlekGeodePatchGame(game.original.path, game.staging.path, hooks, key, &result, &reason, capacity) == 0 else {
            throw Failure.jitLess(String(cString: reason))
        }
        try game.replaceExecutable(with: game.staging)
        NSLog("[FlekGeode] Game prepared without JIT: \(result.hooked) functions hooked, \(result.patched) patches, \(result.skipped) left out")
        return true
    }

    /// The game's executable, the copy of it as it came, and the file a new
    /// one is written to.
    private struct GameFiles {
        enum State {
            case asItCame
            case prepared(key: String)
        }

        let executable: URL
        let original: URL
        let staging: URL

        init(bundle: URL) throws {
            guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")),
                  let name = info["CFBundleExecutable"] as? String, !name.isEmpty else {
                throw Failure.jitLess("lc.flek.geode.error.noExecutable".loc)
            }
            executable = bundle.appendingPathComponent(name)
            original = bundle.appendingPathComponent(".\(name).original")
            staging = bundle.appendingPathComponent(".\(name).preparing")
        }

        func state() throws -> State {
            var key = [CChar](repeating: 0, count: 65)
            var reason = [CChar](repeating: 0, count: 512)
            switch FlekGeodeReadPatchKey(executable.path, &key, &reason, reason.count) {
            case 1:
                return .prepared(key: String(cString: key))
            case 0:
                return .asItCame
            default:
                throw Failure.jitLess(String(cString: reason))
            }
        }

        func putBack(from state: State) throws -> Bool {
            guard case .prepared = state else {
                return false
            }
            let fm = FileManager.default
            guard fm.fileExists(atPath: original.path) else {
                throw Failure.jitLess("lc.flek.geode.error.noOriginal".loc)
            }
            try? fm.removeItem(at: staging)
            try fm.copyItem(at: original, to: staging)
            try replaceExecutable(with: staging)
            NSLog("[FlekGeode] Game put back as it came")
            return true
        }

        /// A new file takes the old one's name rather than the old one being
        /// written over: iOS goes by what it checked of a file's signature
        /// before, and kills an app whose file changed under it (the same
        /// copy-delete-move as LCAppInfo's patch step).
        func replaceExecutable(with file: URL) throws {
            guard rename(file.path, executable.path) == 0 else {
                let reason = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: file)
                throw Failure.jitLess(reason)
            }
        }
    }

    /// The binaries whose hooks are written in: the loader's own, then those
    /// of the mods it will load, in order of their IDs. A mod counts when it is
    /// installed, unpacked (unpackNewMods), not turned off in the game, and not
    /// one Geode leaves out without JIT.
    private static func geodeBinaries(in dataFolder: URL) -> [URL] {
        let fm = FileManager.default
        let geode = geodeFolder(in: dataFolder)
        // Which mods are turned off: saved by the loader as should-load-<ID>,
        // on when missing (Mod::Impl::shouldLoad in loader/src/loader/ModImpl.cpp).
        let saved = dataFolder.appendingPathComponent("Documents/save/geode/mods/geode.loader/saved.json")
        let savedValues = (try? Data(contentsOf: saved))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

        var binaries = [loaderFile(in: dataFolder)]
        let unzipped = geode.appendingPathComponent("unzipped")
        let folders = (try? fm.contentsOfDirectory(atPath: unzipped.path)) ?? []
        for id in folders.sorted() {
            let folder = unzipped.appendingPathComponent(id)
            let binary = folder.appendingPathComponent("\(id).ios.dylib")
            guard fm.fileExists(atPath: binary.path),
                  fm.fileExists(atPath: geode.appendingPathComponent("mods/\(id).geode").path),
                  savedValues["should-load-\(id)"] as? Bool != false else {
                continue
            }
            let metadata = (try? Data(contentsOf: folder.appendingPathComponent("mod.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if metadata?["requires-patching"] as? Bool == true {
                continue
            }
            binaries.append(binary)
        }
        return binaries
    }

    /// What a preparation is made from: the game as it came and every hook
    /// and patch, so that the same key means the same result.
    private static func patchKey(original: URL, hooks: OpaquePointer) throws -> String {
        var digest = [UInt8](repeating: 0, count: 32)
        FlekGeodeHooksDigest(hooks, &digest)
        let game = try Data(contentsOf: original, options: .alwaysMapped)
        var hasher = SHA256()
        hasher.update(data: Data("FlekGeode game preparation 1".utf8))
        hasher.update(data: Data(SHA256.hash(data: game)))
        hasher.update(data: Data(digest))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
