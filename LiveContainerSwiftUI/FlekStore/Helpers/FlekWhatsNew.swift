//
//  FlekWhatsNew.swift
//  LiveContainerSwiftUI
//
//  What is new in the FlekDeck just installed, told once on the home screen,
//  the first time it is in front after an update (FlekWhatsNewPage).
//
//  In every copy, wherever it was updated from: not after a first install,
//  nor where the update's own pop-up or page showed the same notes already.
//  The notes are those of the version's release on GitHub (FlekReleases).
//  Where that isn't out yet, later starts look again, for a week.
//

import Foundation

final class FlekWhatsNew: ObservableObject {
    static let shared = FlekWhatsNew()

    /// How long an update waits for its release notes to come out.
    private static let patience: TimeInterval = 7 * 24 * 60 * 60

    private enum Keys {
        static let lastVersion = "FlekWhatsNewLastVersion"
        static let pending = "FlekWhatsNewPending"
        static let pendingSince = "FlekWhatsNewPendingSince"
        static let read = "FlekWhatsNewRead"
    }

    /// The version installed, where it came as an update whose notes are
    /// still to be shown.
    @Published private(set) var pendingVersion: String?
    /// Developer Mode's preview, until it is shown. Not kept over a restart.
    @Published private(set) var isPreviewRequested = false

    private var pendingSince: Date?
    /// The version whose notes the update's pop-up or page has shown.
    private var readVersion: String?
    private var hasStarted = false
    /// Whether this run has asked GitHub for the notes. Once is enough: the
    /// next start asks again.
    private var hasAsked = false

    private init() {
        let defaults = UserDefaults.standard
        pendingVersion = defaults.string(forKey: Keys.pending)
        pendingSince = defaults.object(forKey: Keys.pendingSince) as? Date
        readVersion = defaults.string(forKey: Keys.read)
    }

    // MARK: Starting

    /// Whether this start of FlekDeck is its first after an update. Called
    /// before LCTabView marks FlekDeck as set up: versions up to 0.3.0 kept
    /// no version, and that mark is how they tell they were used. Every one
    /// of them set it on its first start.
    func noteStart() {
        guard !hasStarted else { return }
        hasStarted = true
        let defaults = UserDefaults.standard
        let installed = FlekSelfUpdate.installedVersion
        guard !installed.isEmpty else { return }

        let last = defaults.string(forKey: Keys.lastVersion)
        if last != installed {
            let isUpdate = last.map { FlekRelease.isNewer(installed, than: $0) }
                ?? defaults.bool(forKey: LCTabView.didSetupRepositoriesKey)
            pendingVersion = isUpdate && readVersion != installed ? installed : nil
            pendingSince = pendingVersion == nil ? nil : Date()
            defaults.set(installed, forKey: Keys.lastVersion)
            save()
        } else if let pending = pendingVersion,
                  pending != installed || abs(pendingSince?.timeIntervalSinceNow ?? .infinity) > Self.patience {
            // A clock set back makes the update look as if it came from the
            // future: that ends the wait too.
            pendingVersion = nil
            pendingSince = nil
            save()
        }
    }

    // MARK: Showing

    /// Whether the home screen has What's New to put up. Not in a copy that
    /// isn't the primary, which is updated along with it.
    var isDue: Bool {
        (isPreviewRequested || pendingVersion != nil) && DataManager.shared.model.multiLCStatus != 2
    }

    /// What's New to put up, with its notes. Asks GitHub where they aren't
    /// known yet. Nil while they aren't there.
    @MainActor
    func releaseToShow() async -> FlekRelease? {
        guard isDue else { return nil }
        if known() == nil, isPreviewRequested || !hasAsked {
            hasAsked = true
            await FlekReleases.shared.load()
        }
        return isDue ? known() : nil
    }

    /// The installed version's release, where its notes are known. The
    /// preview borrows the latest release's notes where this version has
    /// none yet.
    private func known() -> FlekRelease? {
        let version = FlekSelfUpdate.installedVersion
        let releases = FlekReleases.shared.all
        if let own = releases.first(where: { $0.version == version && $0.notes != nil }) {
            return own
        }
        guard isPreviewRequested, let latest = releases.first(where: { $0.notes != nil }) else { return nil }
        return FlekRelease(version: version, notes: latest.notes, date: latest.date)
    }

    /// What's New is up: it doesn't come again.
    func noteShown() {
        isPreviewRequested = false
        guard pendingVersion != nil else { return }
        readVersion = pendingVersion
        pendingVersion = nil
        pendingSince = nil
        save()
    }

    /// The update's pop-up or page has shown the notes of `version`, which
    /// is then installed without them coming again. Not the preview's, which
    /// are another version's.
    func noteRead(_ version: String?) {
        guard let version, !FlekSelfUpdate.shared.isPreviewOn, readVersion != version else { return }
        readVersion = version
        save()
    }

    // MARK: The preview

    /// Developer Mode's way to see What's New without an update: the home
    /// screen puts it up as after one, next time it is in front.
    func preview() {
        isPreviewRequested = true
    }

    // MARK: Keeping

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(pendingVersion, forKey: Keys.pending)
        defaults.set(pendingSince, forKey: Keys.pendingSince)
        defaults.set(readVersion, forKey: Keys.read)
    }
}
