//
//  FlekSelfUpdate.swift
//  LiveContainerSwiftUI
//
//  Whether there is a newer FlekDeck than this one, for a copy installed from
//  FlekSt0re.
//
//  FlekDeck can't replace itself: iOS puts an app over another only from a
//  build signed like it, and FlekSt0re signs these. So a copy from there goes
//  by FlekSt0re's catalog, and leads back to it. A copy from anywhere else
//  neither asks nor tells.
//
//  Asked at most once a day, a moment after FlekDeck is opened or brought
//  back. Each version is told about once on the home screen, and for as long
//  as it isn't installed at the top of Settings, on FlekDeck's own row in the
//  Installer, and in the count on the Settings icon (SharedModel), as iOS
//  counts its own software update.
//
//  The catalog says only which version there is. What is new in it is in the
//  release's notes (FlekReleases), asked for as the update is shown. A version
//  can be in the catalog before its notes are there.
//

import Foundation
import UIKit

final class FlekSelfUpdate: ObservableObject {
    static let shared = FlekSelfUpdate()

    /// FlekDeck's own entry in FlekSt0re's catalog. Its download link leads
    /// nowhere on purpose: FlekDeck isn't to be installed inside FlekDeck.
    static let catalogID = 1565
    /// FlekDeck's page on FlekSt0re, where it is installed again over this
    /// copy. Until FlekSt0re reads the number, this opens its catalog at the
    /// front. The number follows a # because the site asks to be added to the
    /// Home Screen: after a ? the icon would keep it, and start at this page
    /// every time.
    private static let flekstorePage = URL(string: "https://flekstore.com/pro_app/#app=\(catalogID)")!

    /// Whether FlekSt0re signed this copy, and so signs the next one.
    static let isFromFlekstore = Bundle.main.flekStoreDeviceID != nil

    /// The newest release this copy knows of, newer than itself or not.
    @Published private(set) var release: FlekRelease?
    /// An update there isn't, while the preview is on.
    @Published private var preview: FlekRelease?
    /// The version the user has been told of, so that the home screen does
    /// so once.
    @Published private(set) var announcedVersion: String?
    @Published private(set) var isLoadingNotes = false

    private(set) var lastCheckedAt: Date?
    private var lastTriedAt: Date?
    private var checkScheduled = false
    private var isChecking = false

    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let retryInterval: TimeInterval = 60 * 60
    /// How long after FlekDeck comes to the front a check waits: little, as
    /// it is one small request, and in Single Mode FlekDeck is left for the
    /// app being opened within seconds.
    private static let checkDelay: UInt64 = 2_000_000_000

    private enum Keys {
        static let release = "FlekSelfUpdateRelease"
        static let checkedAt = "FlekSelfUpdateCheckedAt"
        static let triedAt = "FlekSelfUpdateTriedAt"
        static let announced = "FlekSelfUpdateAnnounced"
        static let preview = "FlekSelfUpdatePreview"
    }

    private init() {
        let defaults = UserDefaults.standard
        release = defaults.data(forKey: Keys.release)
            .flatMap { try? JSONDecoder().decode(FlekRelease.self, from: $0) }
        preview = defaults.bool(forKey: Keys.preview) ? FlekRelease(version: Self.previewVersion) : nil
        announcedVersion = defaults.string(forKey: Keys.announced)
        lastCheckedAt = defaults.object(forKey: Keys.checkedAt) as? Date
        lastTriedAt = defaults.object(forKey: Keys.triedAt) as? Date
    }

    // MARK: What there is

    /// This copy's own version.
    static let installedVersion =
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

    /// The release this copy is behind, where it is behind one. None for a
    /// copy that isn't from FlekSt0re, unless the preview is on, nor for one
    /// that isn't the primary, which is updated along with it.
    var update: FlekRelease? {
        guard DataManager.shared.model.multiLCStatus != 2,
              let newest = preview ?? (Self.isFromFlekstore ? release : nil),
              FlekRelease.isNewer(newest.version, than: Self.installedVersion) else { return nil }
        return newest
    }

    /// Whether the user has yet to be told of the update.
    var isUnannounced: Bool {
        guard let update else { return false }
        return update.version != announcedVersion
    }

    /// The user is looking at it, wherever they opened it from.
    func noteAnnounced() {
        guard isUnannounced else { return }
        announcedVersion = update?.version
        save()
    }

    // MARK: Installing it

    /// Leads to FlekSt0re, in the browser rather than on a page inside
    /// FlekDeck: iOS closes FlekDeck as it puts the new one in its place.
    func openUpdate() {
        UIApplication.shared.open(Self.flekstorePage)
    }

    /// What installing the update would cut short, as iOS closes FlekDeck to
    /// replace it: the apps open in its windows, and installs under way.
    enum Interruption {
        case apps, installs, both
    }

    @MainActor
    var interruption: Interruption? {
        var hasOpenApps = false
        if #available(iOS 16.0, *) {
            hasOpenApps = MultitaskDockManager.shared.apps.contains { !$0.isInternalPage }
        }
        switch (hasOpenApps, LCInstallQueue.shared.isBusy) {
        case (true, true): return .both
        case (true, false): return .apps
        case (false, true): return .installs
        case (false, false): return nil
        }
    }

    // MARK: Checking

    private func isDue(at now: Date) -> Bool {
        func elapsed(since date: Date?, atLeast interval: TimeInterval) -> Bool {
            guard let date else { return true }
            // A clock set back makes a past check look like one from the future.
            return date > now || now.timeIntervalSince(date) >= interval
        }
        return elapsed(since: lastCheckedAt, atLeast: Self.checkInterval)
            && elapsed(since: lastTriedAt, atLeast: Self.retryInterval)
    }

    /// For a moment FlekDeck is opened or brought back: asks, a little later,
    /// if the last answer is a day old.
    func checkIfDue() {
        guard Self.isFromFlekstore, DataManager.shared.model.multiLCStatus != 2,
              !checkScheduled, isDue(at: Date()) else { return }
        checkScheduled = true
        Task { @MainActor [self] in
            try? await Task.sleep(nanoseconds: Self.checkDelay)
            checkScheduled = false
            guard UIApplication.shared.applicationState == .active, isDue(at: Date()) else { return }
            await check()
        }
    }

    /// Asks, whenever it was last asked. One that got no answer is tried again
    /// on a later return to FlekDeck, but not within the hour.
    @MainActor
    func check() async {
        guard Self.isFromFlekstore, !isChecking else { return }
        isChecking = true
        let version = await Self.catalogVersion()
        isChecking = false
        lastTriedAt = Date()
        if let version {
            lastCheckedAt = lastTriedAt
            take(version)
        }
        save()
    }

    /// The version the catalog has. The same one again leaves the notes found
    /// for it where they are. One that is an update ends the preview, which
    /// would hide it.
    private func take(_ version: String) {
        guard release?.version != version else { return }
        release = FlekRelease(version: version)
        if isPreviewOn, FlekRelease.isNewer(version, than: Self.installedVersion) {
            isPreviewOn = false
        }
    }

    /// FlekDeck's own row in FlekSt0re's list or search, which says what
    /// version the catalog has at no cost. Only a newer one than is known: a
    /// list can be behind what the last check found.
    func noteRows(_ rows: [FSAppModel]) {
        guard Self.isFromFlekstore,
              let row = rows.first(where: { $0.app_id == Self.catalogID }) else { return }
        let version = FlekRelease.version(fromTag: row.app_version)
        guard FlekRelease.isNewer(version, than: release?.version ?? Self.installedVersion) else { return }
        take(version)
        save()
    }

    /// Asks for what is new in the update, where that isn't known yet. The
    /// preview has no notes of its own, and borrows the latest release's.
    @MainActor
    func loadNotes() async {
        guard !isLoadingNotes, let wanted = update, wanted.notes == nil else { return }
        func known() -> FlekRelease? {
            FlekReleases.shared.all.first { $0.notes != nil && (isPreviewOn || $0.version == wanted.version) }
        }
        if known() == nil {
            isLoadingNotes = true
            await FlekReleases.shared.load()
            isLoadingNotes = false
        }
        guard let found = known(), update?.version == wanted.version else { return }
        if isPreviewOn {
            preview?.notes = found.notes
            preview?.date = found.date
        } else {
            release = found
            save()
        }
    }

    // MARK: Asking

    /// A short wait for each answer, and nothing kept by the URL cache: a
    /// cached one would only say what was already known.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func answer<Answer: Decodable>(_ type: Answer.Type, from address: String) async -> Answer? {
        guard let url = URL(string: address), let (data, response) = try? await session.data(from: url),
              (200 ..< 300).contains((response as? HTTPURLResponse)?.statusCode ?? 0) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// The version FlekSt0re's catalog has. Nil where it gave no answer.
    private static func catalogVersion() async -> String? {
        let entry = await answer(FSAppDetail.self, from: "\(FlekStoreAPI.base)/app/\(catalogID)")
        let version = FlekRelease.version(fromTag: entry?.version ?? "")
        return version.isEmpty ? nil : version
    }

    // MARK: The preview

    /// Developer Mode's switch for seeing how FlekDeck tells of an update
    /// while there is none, in a copy from anywhere. Off unless turned on.
    /// Either way forgets what the home screen has told of, so it tells of the
    /// preview each time, and of a real update afterwards.
    var isPreviewOn: Bool {
        get { preview != nil }
        set {
            preview = newValue ? FlekRelease(version: Self.previewVersion) : nil
            announcedVersion = nil
            save()
        }
    }

    /// The version the preview pretends is out: the next minor one.
    static let previewVersion: String = {
        var parts = FlekCatalogVersion.parts(of: installedVersion)?.first ?? []
        while parts.count < 3 {
            parts.append(0)
        }
        parts[1] += 1
        parts[2] = 0
        return parts.map(String.init).joined(separator: ".")
    }()

    // MARK: Keeping

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(release.flatMap { try? JSONEncoder().encode($0) }, forKey: Keys.release)
        defaults.set(isPreviewOn, forKey: Keys.preview)
        defaults.set(announcedVersion, forKey: Keys.announced)
        defaults.set(lastCheckedAt, forKey: Keys.checkedAt)
        defaults.set(lastTriedAt, forKey: Keys.triedAt)
    }
}
