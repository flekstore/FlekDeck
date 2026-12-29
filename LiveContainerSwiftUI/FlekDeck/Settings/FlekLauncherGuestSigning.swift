//
//  FlekLauncherGuestSigning.swift
//  LiveContainerSwiftUI
//
//  Signs the dylibs a launcher app keeps in its own data folder. Geode's
//  launcher is a LiveContainer of its own: it installs Geometry Dash in its data
//  folder and loads dylibs from its own Documents/Tweaks into it, Geode's loader
//  (Geode.ios.dylib) among them, and the loader then loads the mods it unpacks
//  into the game's data. Geode ships all of these without a signature. Up to
//  iOS 26 a JIT launch loaded them all the same; iOS 27 loads no dylib that has
//  no signature, JIT or not ("missing code signature"), and Geode signs them
//  only with a certificate imported into Geode itself. FlekDeck signs them with
//  its own certificate before every launch instead, as it does its own tweaks,
//  so Geode stays on JIT with nothing imported.
//
//  Geode starts the game by opening a FlekDeck launch link, which comes through
//  LCAppModel.runApp and so through here: a loader it has just downloaded is
//  signed before the game loads it. A mod is unpacked as the game starts, so a
//  newly installed one loads from the launch after.
//
//  The same goes for Geode when FlekDeck runs it itself (FlekGeode): its copy
//  of the loader, and the mods in the game's own data folder, which FlekGeode
//  unpacks before the launch so that a new one loads from the first.
//

import Foundation

enum FlekLauncherGuestSigning {
    /// Signs what needs it in an app's data folder, leaving files that already
    /// carry a valid signature alone unless `force`. An app that keeps none of
    /// these folders costs a few existence checks. `onStart` is called once
    /// something is about to be signed.
    static func signOwnDylibs(inDataFolder dataFolder: URL, force: Bool, onStart: @escaping () -> Void) async throws {
        let fm = FileManager.default
        let documents = dataFolder.appendingPathComponent("Documents")

        // The launcher's own tweaks, kept the way LiveContainer keeps them. Its
        // TweakLoader and helpers there are symlinks into its bundle, signed with
        // the bundle, and signTweaks passes symlinks over.
        let tweaks = documents.appendingPathComponent("Tweaks")
        // FlekDeck's own copy of Geode's loader sits alone in a folder of its own.
        let geodeLoader = FlekGeode.loaderFolder(in: dataFolder)
        for folder in [tweaks, geodeLoader] where fm.fileExists(atPath: folder.path) {
            try await LCUtils.signTweaks(tweakFolderUrl: folder, force: force) { _ in
                onStart()
            }
        }

        // Geode's mods, unpacked by its loader into the game's data folder: the
        // game's own when FlekDeck runs Geode, and inside the launcher's, which
        // its launcher always names GeometryDash, when Geode's launcher does.
        // Newer loaders put every binary in unzipped/binaries, older ones give
        // each mod a folder of its own. Only the iOS binaries are taken, as Geode
        // does when it signs them: a mod also carries binaries for other systems.
        let unzippedFolders = [
            FlekGeode.geodeFolder(in: dataFolder).appendingPathComponent("unzipped"),
            documents.appendingPathComponent("Data/Application/GeometryDash/Documents/game/geode/unzipped"),
        ]
        let folders = unzippedFolders.flatMap { unzipped in
            (try? fm.contentsOfDirectory(at: unzipped, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        }
        var mods: [URL] = []
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
            mods += files.filter { file in
                file.lastPathComponent.hasSuffix(".ios.dylib")
                    && (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                    && (force || !checkCodeSignature((file.path as NSString).utf8String))
            }
        }
        if mods.isEmpty {
            return
        }
        // Signed with the certificate FlekDeck signs everything else with. There
        // is none only below iOS 26, where JIT alone launches apps and loads
        // unsigned dylibs too.
        guard LCSharedUtils.certificatePassword() != nil else {
            return
        }
        onStart()
        for mod in mods {
            LCPatchAppBundleFixupARM64eSlice(mod)
        }
        try await withUnsafeThrowingContinuation { (c: UnsafeContinuation<Void, Error>) in
            _ = LCUtils.signFilesWithZSign(with: mods) { success, error in
                if !success, let error {
                    c.resume(throwing: error)
                } else {
                    c.resume()
                }
            }
        }
    }
}
