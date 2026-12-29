//
//  FlekGeode.swift
//  LiveContainerSwiftUI
//
//  Geode, the mod loader for Geometry Dash, run by FlekDeck itself. Turned on
//  in the game's settings, it has FlekDeck keep Geode's loader and its
//  resources in the game's data folder, bring them up to date before each
//  launch, unpack the mods installed in the game since it last started, and
//  sign all of it with the rest (FlekLauncherGuestSigning). The game then
//  starts either without JIT, its executable prepared with Geode's hooks
//  (FlekGeodeJITLess), or with JIT and Geode's JIT script
//  (FlekGeodeJITScript), for the few mods that need it. In the game,
//  TweakLoader loads the loader, LCBootstrap.m hands the game what Geode's own
//  launcher would, and the game's link hooks answer the restart Geode asks for
//  (UIKit+GuestHooks.m).
//
//  Geode's own iOS launcher is a LiveContainer of its own, which inside
//  FlekDeck takes a second container, settings to match it, a certificate
//  imported into it and a JIT start for each of the two.
//
//  The loader and its resources come from Geode's public API, the way Geode's
//  launcher and the loader itself fetch them, checked against the SHA-256 it
//  gives. FlekDeck ships none of Geode but its JIT script. Geometry Dash is
//  the user's own copy, installed like any other app.
//

import SwiftUI
import CryptoKit

enum FlekGeode {
    static let gameBundleIdentifier = "com.robtop.geometryjump"

    enum Failure: LocalizedError {
        case unsupportedGame(String)
        case download(String)
        case damaged
        case unpack
        /// The game couldn't be prepared for Geode without JIT.
        case jitLess(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedGame(let version):
                return "lc.flek.geode.error.unsupported %@".localizeWithFormat(version)
            case .download(let reason):
                return "lc.flek.geode.error.download %@".localizeWithFormat(reason)
            case .damaged:
                return "lc.flek.geode.error.damaged".loc
            case .unpack:
                return "lc.flek.geode.error.unpack".loc
            case .jitLess(let reason):
                return "lc.flek.geode.error.jitLess %@".localizeWithFormat(reason)
            }
        }
    }

    /// Geometry Dash, whatever bundle ID it runs under.
    static func isGame(_ appInfo: LCAppInfo) -> Bool {
        appInfo.bundleIdentifier() == gameBundleIdentifier
    }

    // MARK: Where things are

    /// FlekDeck's copy of the loader: in the game's data folder, but beside the
    /// folders Geode manages rather than in one of them. TweakLoader.m loads it
    /// from the same place.
    static func loaderFolder(in dataFolder: URL) -> URL {
        dataFolder.appendingPathComponent("Library/Geode")
    }

    static func loaderFile(in dataFolder: URL) -> URL {
        loaderFolder(in: dataFolder).appendingPathComponent("Geode.ios.dylib")
    }

    /// Geode's own folder, which it finds in the game's Documents.
    static func geodeFolder(in dataFolder: URL) -> URL {
        dataFolder.appendingPathComponent("Documents/game/geode")
    }

    /// Where the loader looks for its own resources, which it checks by hash.
    private static func resourcesFolder(in dataFolder: URL) -> URL {
        geodeFolder(in: dataFolder).appendingPathComponent("resources/geode.loader")
    }

    /// The release the loader and the resources there came from.
    private static func recordFile(in dataFolder: URL) -> URL {
        loaderFolder(in: dataFolder).appendingPathComponent("Installed.plist")
    }

    /// The version of the loader there, if one is.
    static func installedVersion(in dataFolder: URL) -> String? {
        guard FileManager.default.fileExists(atPath: loaderFile(in: dataFolder).path) else {
            return nil
        }
        return record(in: dataFolder)["loader"]
    }

    private static func record(in dataFolder: URL) -> [String: String] {
        (NSDictionary(contentsOf: recordFile(in: dataFolder)) as? [String: String]) ?? [:]
    }

    private static func setRecord(_ key: String, to version: String?, in dataFolder: URL) {
        var record = record(in: dataFolder)
        record[key] = version
        (record as NSDictionary).write(to: recordFile(in: dataFolder), atomically: true)
    }

    // MARK: Before a launch

    /// Downloads under way, by data folder: the settings page and a launch can
    /// ask at the same time, and both then wait on the one download.
    @MainActor private static var inProgress: [URL: Task<Bool, Error>] = [:]

    /// Before a launch with Geode on (LCAppModel.runApp), and when it is turned
    /// on: the loader and its resources there and current, the game's
    /// executable prepared for the way it starts, and the game set to Geode's
    /// JIT script for when it starts with JIT. Geode's servers out of reach
    /// are no reason not to start with what was downloaded before.
    @MainActor
    static func prepare(_ app: LCAppModel, dataFolder: URL) async throws {
        useJITScript(for: app)
        let bundle = URL(fileURLWithPath: app.appInfo.bundlePath())
        if let running = inProgress[dataFolder] {
            _ = try await running.value
            // That one may have readied the game for the other way of
            // starting, chosen since it began.
            let withoutJIT = !app.appInfo.isJITNeeded
            let replaced = try await Task.detached {
                try FlekGeode.prepareGame(bundle: bundle, dataFolder: dataFolder, withoutJIT: withoutJIT)
            }.value
            if replaced {
                patchAndSignAgain(app)
            }
            return
        }
        let gameVersion: String = app.appInfo.version() ?? "Unknown"
        let withoutJIT = !app.appInfo.isJITNeeded
        let task = Task.detached { () -> Bool in
            try await FlekGeode.bringUpToDate(gameVersion: gameVersion, dataFolder: dataFolder)
            return try FlekGeode.prepareGame(bundle: bundle, dataFolder: dataFolder, withoutJIT: withoutJIT)
        }
        inProgress[dataFolder] = task
        defer {
            inProgress[dataFolder] = nil
        }
        if try await task.value {
            patchAndSignAgain(app)
        }
    }

    /// Before a launch with Geode off: the game as it came, if it was
    /// prepared for Geode without JIT before.
    @MainActor
    static func putBackGame(_ app: LCAppModel) async throws {
        let bundle = URL(fileURLWithPath: app.appInfo.bundlePath())
        let replaced = try await Task.detached {
            try FlekGeode.restoreGame(bundle: bundle)
        }.value
        if replaced {
            patchAndSignAgain(app)
        }
    }

    /// A new executable goes through FlekDeck's patch step again before it is
    /// signed (patchExecAndSignIfNeed in LCAppInfo.m), so that it is patched
    /// as the current FlekDeck patches apps, whatever the copy it came from was
    /// patched by.
    @MainActor
    private static func patchAndSignAgain(_ app: LCAppModel) {
        app.appInfo.info()["LCPatchRevision"] = -1
        app.appInfo.save()
    }

    private static func bringUpToDate(gameVersion: String, dataFolder: URL) async throws {
        // What LCBootstrap.m goes by to set TXM_JIT: TulipHook then writes hooks
        // through the script, which StikJIT runs only where TXM is.
        LCUtils.appGroupUserDefault.set(LCUtils.isTXMScriptRequired(), forKey: "FlekGeodeTXM")
        takeUpdateFromGame(in: dataFolder)
        try await updateLoader(gameVersion: gameVersion, dataFolder: dataFolder)
        unpackNewMods(in: dataFolder)
    }

    private static func updateLoader(gameVersion: String, dataFolder: URL) async throws {
        let fm = FileManager.default
        let hasLoader = fm.fileExists(atPath: loaderFile(in: dataFolder).path)
        let hasResources = fm.fileExists(atPath: resourcesFolder(in: dataFolder).path)
        let installed = record(in: dataFolder)
        let release: Release
        do {
            release = try await latestRelease(forGame: gameVersion)
        } catch Failure.unsupportedGame(let version) {
            // No loader for this version of the game: one kept from before would
            // not work with it either.
            throw Failure.unsupportedGame(version)
        } catch {
            if hasLoader && hasResources {
                NSLog("[FlekGeode] Not checked for an update: \(error.localizedDescription)")
                return
            }
            throw error
        }
        if !hasLoader || installed["loader"] != release.version {
            try await installLoader(release, in: dataFolder)
        }
        if !hasResources || installed["resources"] != release.version {
            try await installResources(release, in: dataFolder)
        }
    }

    /// Geode's hooks go through its own JIT script, so the game is set to it
    /// each time, whatever was picked for it since.
    @MainActor
    static func useJITScript(for app: LCAppModel) {
        guard app.jitLaunchScriptJs != FlekGeodeJITScript.base64 else {
            return
        }
        app.jitLaunchScriptJs = FlekGeodeJITScript.base64
        app.jitLaunchScriptName = FlekGeodeJITScript.fileName
    }

    /// With Geode turned off the game goes back to the default script, unless
    /// another was picked for it since.
    @MainActor
    static func stopUsingJITScript(for app: LCAppModel) {
        if app.jitLaunchScriptJs == FlekGeodeJITScript.base64 {
            app.jitLaunchScriptJs = nil
        }
    }

    /// A loader update Geode downloaded itself, in the game, which it leaves in
    /// game/geode/update for its launcher to put in place.
    private static func takeUpdateFromGame(in dataFolder: URL) {
        let update = geodeFolder(in: dataFolder).appendingPathComponent("update")
        guard let found = findFile(named: "Geode.ios.dylib", in: update) else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: loaderFolder(in: dataFolder), withIntermediateDirectories: true)
            try put(found, at: loaderFile(in: dataFolder))
            // Which release it is, the next look at Geode's servers settles.
            setRecord("loader", to: nil, in: dataFolder)
            try? FileManager.default.removeItem(at: update)
        } catch {
            NSLog("[FlekGeode] Update from the game not put in place: \(error.localizedDescription)")
        }
    }

    // MARK: Mods

    /// How the loader marks a mod it has unpacked, so as to leave it be on later
    /// starts: a modified-at file holding the .geode file's modification time,
    /// written the way the loader writes it (unzipGeodeFile in
    /// loader/src/loader/LoaderImpl.cpp).
    private enum ModStamp {
        /// 5.x and older: milliseconds since 1970, in the mod's folder.
        case milliseconds
        /// 6.x: whole seconds, in the mod's folder and in the folder its
        /// resources are moved to.
        case seconds

        init?(loaderVersion: String?) {
            guard let version = loaderVersion,
                  let major = Int(version.drop { $0 == "v" }.prefix { $0 != "." }) else {
                return nil
            }
            self = major >= 6 ? .seconds : .milliseconds
        }

        func value(for file: URL) -> String? {
            var info = stat()
            guard stat(file.path, &info) == 0 else {
                return nil
            }
            let time = info.st_mtimespec
            switch self {
            case .milliseconds:
                return String(Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000)
            case .seconds:
                return String(Int64(time.tv_sec))
            }
        }
    }

    /// Mods installed or updated in the game since it last started, unpacked
    /// here as the loader would unpack them as the game starts, and marked as
    /// it marks them, so that it leaves them be: FlekDeck then signs them
    /// before the game loads them (FlekLauncherGuestSigning), and a new mod
    /// works from the first start after it is installed. The loader unpacks one
    /// itself during the start, too late for anything to sign it. Whatever
    /// doesn't go to plan here is left to the loader, as before.
    private static func unpackNewMods(in dataFolder: URL) {
        // Which loader it is tells how it marks mods; after an update the game
        // put in place, unknown until Geode's servers next answer.
        guard let stamp = ModStamp(loaderVersion: record(in: dataFolder)["loader"]) else {
            return
        }
        let geode = geodeFolder(in: dataFolder)
        let mods = (try? FileManager.default.contentsOfDirectory(at: geode.appendingPathComponent("mods"), includingPropertiesForKeys: nil)) ?? []
        for file in mods where file.pathExtension == "geode" {
            do {
                try unpackModIfNew(file, stamp: stamp, geodeFolder: geode, dataFolder: dataFolder)
            } catch {
                NSLog("[FlekGeode] \(file.lastPathComponent) left for the loader to unpack: \(error.localizedDescription)")
            }
        }
    }

    private static func unpackModIfNew(_ file: URL, stamp: ModStamp, geodeFolder geode: URL, dataFolder: URL) throws {
        guard let value = stamp.value(for: file) else {
            return
        }
        // Geode saves a mod under its ID, which names the mod's folders too.
        let savedAs = file.deletingPathExtension().lastPathComponent
        if isModID(savedAs), isUnpacked(savedAs, as: value, stamp: stamp, geodeFolder: geode) {
            return
        }

        let fm = FileManager.default
        // Unpacked beside FlekDeck's copy of the loader, in the same container as
        // Geode's folders, so that moving it into place is a rename. Not in the
        // container's tmp: that is a link to the temporary folder of whichever
        // process started the game last, which a window's process keeps to itself.
        let staging = loaderFolder(in: dataFolder).appendingPathComponent("Unpacking")
        try? fm.removeItem(at: staging)
        defer {
            try? fm.removeItem(at: staging)
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try unzip(file, into: staging)
        // The ID the loader goes by is the one in the mod's own mod.json.
        guard let manifest = try? Data(contentsOf: staging.appendingPathComponent("mod.json")),
              let id = (try? JSONSerialization.jsonObject(with: manifest) as? [String: Any])?["id"] as? String,
              isModID(id) else {
            throw Failure.unpack
        }
        if id != savedAs, isUnpacked(id, as: value, stamp: stamp, geodeFolder: geode) {
            return
        }
        // A mod with no iOS binary gets the loader's own error for it.
        let binary = "\(id).ios.dylib"
        guard fm.fileExists(atPath: staging.appendingPathComponent(binary).path) else {
            NSLog("[FlekGeode] \(file.lastPathComponent) has no \(binary), left for the loader")
            return
        }

        // Left as the loader leaves a mod: binaries for other systems taken out,
        // and in 6.x its resources moved to a folder of their own, marked too.
        for name in try fm.contentsOfDirectory(atPath: staging.path) where name != binary && isPlatformBinary(name, of: id) {
            var isDirectory: ObjCBool = false
            let url = staging.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                try? fm.removeItem(at: url)
            }
        }
        let folder = geode.appendingPathComponent("unzipped/\(id)")
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: folder)
        try fm.moveItem(at: staging, to: folder)
        if stamp == .seconds {
            let resources = geode.appendingPathComponent("resources/\(id)")
            try? fm.removeItem(at: resources)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            let bundled = folder.appendingPathComponent("resources/\(id)")
            for name in (try? fm.contentsOfDirectory(atPath: bundled.path)) ?? [] {
                try fm.moveItem(at: bundled.appendingPathComponent(name), to: resources.appendingPathComponent(name))
            }
            try value.write(to: resources.appendingPathComponent("modified-at"), atomically: true, encoding: .utf8)
        }
        try value.write(to: folder.appendingPathComponent("modified-at"), atomically: true, encoding: .utf8)
        NSLog("[FlekGeode] Unpacked \(id) for signing before the game starts")
    }

    private static func isUnpacked(_ id: String, as value: String, stamp: ModStamp, geodeFolder geode: URL) -> Bool {
        func holds(_ path: String) -> Bool {
            (try? String(contentsOf: geode.appendingPathComponent(path), encoding: .utf8)) == value
        }
        return holds("unzipped/\(id)/modified-at") && (stamp == .milliseconds || holds("resources/\(id)/modified-at"))
    }

    /// An ID that is safe as a folder name. The loader's own resources are a
    /// folder beside the mods' and FlekDeck's to keep.
    private static func isModID(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix(".") && id != "geode.loader"
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) }
    }

    /// The loader's test for a mod's binary, for whichever system.
    private static func isPlatformBinary(_ name: String, of id: String) -> Bool {
        name.hasPrefix(id) && [".dll", ".dylib", ".android32.so", ".android64.so", ".ios.dylib"].contains { name.hasSuffix($0) }
    }

    // MARK: Geode's servers

    struct Release {
        let version: String
        let loader: Download
        let resources: Download
    }

    struct Download {
        let url: URL
        let sha256: String
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        // A transfer that stalls, as Geode's CDN does on some networks without a
        // VPN, is given up on rather than waited out.
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 300
        return URLSession(configuration: configuration)
    }()

    /// Geode's name for a version of the game. Some of RobTop's iOS builds carry
    /// a shorter version than the game's own, 2.208 for 2.2081: the same ones
    /// the loader maps for itself (getGameVersion in
    /// loader/src/platform/ios/LoaderImpl.mm).
    static func geodeName(forGameVersion version: String) -> String {
        switch version {
        case "2.207": return "2.2074"
        case "2.208": return "2.2081"
        default: return version
        }
    }

    /// The newest loader Geode has for this version of the game, asked for as
    /// Geode's launcher and the loader itself ask.
    static func latestRelease(forGame gameVersion: String) async throws -> Release {
        let geodeVersion = geodeName(forGameVersion: gameVersion)
        var components = URLComponents(string: "https://api.geode-sdk.org/v1/loader/versions/latest")!
        components.queryItems = [
            URLQueryItem(name: "gd", value: geodeVersion),
            URLQueryItem(name: "platform", value: "ios"),
        ]
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: components.url!)
        } catch {
            throw Failure.download(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // Geode's answer for a version it has no loader for at all.
        if status == 404 {
            throw Failure.unsupportedGame(gameVersion)
        }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200, let payload = json?["payload"] as? [String: Any] else {
            throw Failure.download(HTTPURLResponse.localizedString(forStatusCode: status))
        }
        // For some versions it has no iOS loader for, Geode still answers, with
        // an older release whose iOS entry is empty: only an exact match will do.
        let supportedGame = (payload["gd"] as? [String: Any])?["ios"] as? String
        let downloads = payload["downloads"] as? [String: Any]
        func download(_ key: String) -> Download? {
            guard let entry = downloads?[key] as? [String: Any],
                  let url = (entry["url"] as? String).flatMap(URL.init(string:)),
                  let hash = entry["hash"] as? String else {
                return nil
            }
            return Download(url: url, sha256: hash.lowercased())
        }
        guard supportedGame == geodeVersion,
              let version = payload["version"] as? String,
              let loader = download("ios"),
              let resources = download("resources") else {
            throw Failure.unsupportedGame(gameVersion)
        }
        return Release(version: version, loader: loader, resources: resources)
    }

    private static func fetch(_ download: Download) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: download.url)
        } catch {
            throw Failure.download(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw Failure.download(HTTPURLResponse.localizedString(forStatusCode: status))
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == download.sha256 else {
            throw Failure.damaged
        }
        return data
    }

    // MARK: Putting things in place

    private static func installLoader(_ release: Release, in dataFolder: URL) async throws {
        let data = try await fetch(release.loader)
        let fm = FileManager.default
        let folder = loaderFolder(in: dataFolder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let unpacked = folder.appendingPathComponent("Download")
        defer {
            try? fm.removeItem(at: unpacked)
        }
        try unpack(data, into: unpacked)
        guard let found = findFile(named: "Geode.ios.dylib", in: unpacked) else {
            throw Failure.unpack
        }
        try put(found, at: loaderFile(in: dataFolder))
        setRecord("loader", to: release.version, in: dataFolder)
    }

    /// As the loader puts them in place itself when it can reach Geode's CDN:
    /// unpacked beside the old ones, then moved over them.
    private static func installResources(_ release: Release, in dataFolder: URL) async throws {
        let data = try await fetch(release.resources)
        let fm = FileManager.default
        let destination = resourcesFolder(in: dataFolder)
        let staging = destination.deletingLastPathComponent().appendingPathComponent("geode.loader_tmp")
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: staging)
        }
        try unpack(data, into: staging)
        try put(staging, at: destination)
        setRecord("resources", to: release.version, in: dataFolder)
    }

    /// Into a fresh folder, with the archive reader app installs use.
    private static func unpack(_ data: Data, into folder: URL) throws {
        let fm = FileManager.default
        let archive = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".zip")
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: archive)
        }
        try data.write(to: archive)
        try unzip(archive, into: folder)
    }

    /// Unpacks the zip at `archive` into `folder`, which exists, as the loader
    /// itself would (FlekGeodeUnzip.c): extract() reads no zstd, which some mods
    /// are compressed with, and says nothing when it stops partway.
    private static func unzip(_ archive: URL, into folder: URL) throws {
        var reason = [CChar](repeating: 0, count: 512)
        let capacity = reason.count
        guard FlekGeodeUnzip(archive.path, folder.path, &reason, capacity) == 0 else {
            let message = reason.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            NSLog("[FlekGeode] \(archive.lastPathComponent) not unpacked: \(message)")
            throw Failure.unpack
        }
    }

    /// Moves `source` to `destination`, in place of what is there.
    private static func put(_ source: URL, at destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: source)
        } else {
            try fm.moveItem(at: source, to: destination)
        }
    }

    private static func findFile(named name: String, in folder: URL) -> URL? {
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == name {
                return url
            }
        }
        return nil
    }
}

/// Geode's switch and what it is doing, in the game's settings. Turning it on
/// downloads Geode there and then, while FlekDeck is in front and a VPN the
/// user reaches Geode's servers through is still the one connected, rather
/// than at the launch, after FlekJIT's own may have taken its place.
@MainActor
final class FlekGeodeSwitch: ObservableObject {
    @Published private(set) var isDownloading = false
    @Published private(set) var failure: String?
    @Published private(set) var version: String?

    func binding(for app: LCAppModel) -> Binding<Bool> {
        Binding(
            get: { app.uiGeode },
            set: { self.set($0, for: app) }
        )
    }

    func set(_ isOn: Bool, for app: LCAppModel) {
        app.uiGeode = isOn
        failure = nil
        if isOn {
            // Without JIT to begin with: most mods work, and no VPN has to stay
            // on while the game runs. The choice below the switch offers JIT.
            app.uiIsJITNeeded = false
            FlekGeode.useJITScript(for: app)
            download(for: app)
        } else {
            FlekGeode.stopUsingJITScript(for: app)
        }
    }

    func refresh(for app: LCAppModel) {
        version = app.uiSelectedContainer.flatMap { FlekGeode.installedVersion(in: $0.containerURL) }
    }

    /// Nothing to download into before the game has a data folder, which its
    /// first launch makes; that launch then downloads Geode itself.
    func download(for app: LCAppModel) {
        guard !isDownloading, let dataFolder = app.uiSelectedContainer?.containerURL else {
            return
        }
        isDownloading = true
        failure = nil
        Task {
            do {
                try await FlekGeode.prepare(app, dataFolder: dataFolder)
            } catch {
                failure = error.localizedDescription
            }
            isDownloading = false
            refresh(for: app)
        }
    }
}

/// Below Geode's switch while it is on: the version there, the download under
/// way or what kept it from finishing.
struct FlekGeodeStatusRow: View {
    @ObservedObject var geodeSwitch: FlekGeodeSwitch
    @ObservedObject var app: LCAppModel

    var body: some View {
        Group {
            if geodeSwitch.isDownloading {
                HStack {
                    Text("lc.flek.geode.downloading".loc)
                    Spacer()
                    ProgressView()
                }
            } else if let failure = geodeSwitch.failure {
                VStack(alignment: .leading, spacing: 6) {
                    Text(failure)
                        .foregroundColor(.secondary)
                    Button("lc.flek.retry".loc) {
                        geodeSwitch.download(for: app)
                    }
                }
            } else if let version = geodeSwitch.version {
                Text("lc.flek.geode.version %@".localizeWithFormat(version))
                    .foregroundColor(.secondary)
            } else {
                Button("lc.flek.geode.download".loc) {
                    geodeSwitch.download(for: app)
                }
            }
        }
        .onAppear {
            geodeSwitch.refresh(for: app)
        }
    }
}
