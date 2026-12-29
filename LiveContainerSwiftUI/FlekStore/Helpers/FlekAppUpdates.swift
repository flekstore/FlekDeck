//
//  FlekAppUpdates.swift
//  LiveContainerSwiftUI
//
//  Whether FlekSt0re has a newer release of an app installed from it, and the
//  update itself.
//
//  What the catalog last said about each app is kept here, by catalog ID. What
//  is installed is read from the apps' own records (FlekCatalogRecord) every
//  time, so an app updated or deleted counts at once, with nothing to fetch.
//
//  The catalog is asked at most once a day, a few seconds after FlekDeck is
//  opened or brought back: one small request per app FlekSt0re installed, for
//  its page (/app/{id}). A check that failed is tried again on a later return,
//  but not within the hour. Between checks, FlekSt0re's list and every app
//  page the user opens refresh it at no cost, and pulling the Installer's list
//  down asks at once.
//
//  An update is an install that names the app it replaces: no "replace or keep
//  both" question, and the app keeps its data, its settings, and the name,
//  icon and bundle ID it was given.
//

import Foundation
import UIKit

final class FlekAppUpdates: ObservableObject {
    static let shared = FlekAppUpdates()

    /// What the catalog last said about an app.
    struct Release: Codable, Equatable {
        var version: String
        /// The catalog's "Updated" date, from the app's page.
        var date: String?
        var name: String
        var icon: String
        /// The download link, where one of FlekSt0re's rows gave it.
        var link: String?
        /// The file the app's page names: the end of the download link, which
        /// keeps its name from one version to the next.
        var fileName: String?
    }

    /// An installed app the catalog has a newer release of.
    struct Update: Identifiable {
        let app: LCAppModel
        let record: FlekCatalogRecord
        let release: Release
        var id: String { app.appInfo.relativeBundlePath ?? "\(record.appID)" }
    }

    /// An app FlekSt0re installed, with its record. For a catalog ID, the
    /// first copy, which Open opens, with every copy in `copies`, it among them.
    struct Installed {
        let app: LCAppModel
        let record: FlekCatalogRecord
        var copies: [Installed] = []
    }

    /// What one of the catalog's rows stands for on this device, where it is
    /// installed: an update to offer, an app to open, or FlekDeck itself.
    enum RowState: Equatable {
        case update(LCAppModel)
        case open(LCAppModel)
        /// FlekDeck's own row. It is neither installed from here nor opened:
        /// an update of it is shown, where there is one (FlekSelfUpdate).
        case flekDeck(hasUpdate: Bool)

        /// The app installed, where the row is one's.
        var app: LCAppModel? {
            switch self {
            case .update(let app), .open(let app): return app
            case .flekDeck: return nil
            }
        }

        var isUpdate: Bool {
            switch self {
            case .update: return true
            case .open: return false
            case .flekDeck(let hasUpdate): return hasUpdate
            }
        }

        /// FlekDeck's own row with no update to show: nothing to do there.
        var isCurrentFlekDeck: Bool { self == .flekDeck(hasUpdate: false) }
    }

    /// How starting an update went.
    enum UpdateStart {
        case started
        /// The app has a window open, or is opening: replacing its bundle under
        /// it would break it.
        case appIsOpen
        /// No download link could be found for the release.
        case notFound
    }

    @Published private(set) var releases: [Int: Release] = [:]
    /// Versions the user chose to skip, by catalog ID. A later version is
    /// offered again.
    @Published private(set) var skipped: [Int: String] = [:]
    @Published private(set) var isChecking = false

    private var lastCheckedAt: Date?
    private var lastTriedAt: Date?
    private var checkScheduled = false

    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let retryInterval: TimeInterval = 60 * 60
    /// How long after FlekDeck comes to the front a check waits, so as not to
    /// compete with what opening has to do.
    private static let checkDelay: UInt64 = 5_000_000_000
    private static let concurrentRequests = 4

    private enum Keys {
        static let releases = "FlekAppUpdatesReleases"
        static let skipped = "FlekAppUpdatesSkipped"
        static let checkedAt = "FlekAppUpdatesCheckedAt"
        static let triedAt = "FlekAppUpdatesTriedAt"
    }

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Keys.releases),
           let stored = try? JSONDecoder().decode([String: Release].self, from: data) {
            releases = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
                Int(key).map { ($0, value) }
            })
        }
        if let stored = defaults.dictionary(forKey: Keys.skipped) as? [String: String] {
            skipped = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
                Int(key).map { ($0, value) }
            })
        }
        lastCheckedAt = defaults.object(forKey: Keys.checkedAt) as? Date
        lastTriedAt = defaults.object(forKey: Keys.triedAt) as? Date
    }

    // MARK: What is installed

    /// The apps the user can see: hidden ones only while they are unlocked, so
    /// that a count or a list never gives away that they exist.
    private func visibleApps(in model: SharedModel) -> [LCAppModel] {
        model.isHiddenAppUnlocked ? model.apps + model.hiddenApps : model.apps
    }

    /// The visible apps FlekSt0re installed, by catalog ID: the first copy,
    /// with all of them, where there are more.
    func installedByCatalogID(in model: SharedModel) -> [Int: Installed] {
        var installed: [Int: Installed] = [:]
        for app in visibleApps(in: model) {
            guard let record = app.appInfo.flekCatalogRecord, record.isFlekstore else { continue }
            let copy = Installed(app: app, record: record)
            if installed[record.appID] == nil {
                installed[record.appID] = Installed(app: app, record: record, copies: [copy])
            } else {
                installed[record.appID]?.copies.append(copy)
            }
        }
        return installed
    }

    /// The copies FlekSt0re installed of a row's app that are behind its
    /// version: those Update on the row, or on the app's page, updates.
    func outdatedCopies(for row: FSAppModel, in model: SharedModel) -> [LCAppModel] {
        (installedByCatalogID(in: model)[row.app_id]?.copies ?? [])
            .filter { isBehind($0.app, record: $0.record, version: row.app_version) }
            .map(\.app)
    }

    /// Whether an installed copy is behind `version`: its record says an
    /// older one, and the app doesn't say it is that version already. It
    /// does where its link gave a newer build than the record names: an older
    /// version's link that serves the newest file, or a row older than the
    /// file behind it. A record Pretend Outdated set is behind whatever the
    /// app says.
    private func isBehind(_ app: LCAppModel, record: FlekCatalogRecord, version: String) -> Bool {
        guard FlekCatalogVersion.isNewer(version, than: record.version) else { return false }
        guard record.version != Self.pretendVersion else { return true }
        let own = app.appInfo.version()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return own.caseInsensitiveCompare(version.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame
    }

    /// The version Pretend Outdated gives an app's record.
    private static let pretendVersion = "0"

    /// Every catalog ID an installed app came from, hidden apps included: they
    /// are checked like any other, just not shown.
    private func trackedIDs() -> Set<Int> {
        let model = DataManager.shared.model
        return Set((model.apps + model.hiddenApps).compactMap { app in
            app.appInfo.flekCatalogRecord.flatMap { $0.isFlekstore ? $0.appID : nil }
        })
    }

    /// The visible apps with a newer release that wasn't skipped, by name.
    func updates(in model: SharedModel) -> [Update] {
        visibleApps(in: model).compactMap(update(for:))
            .sorted {
                ($0.app.appInfo.displayName() ?? "")
                    .localizedCaseInsensitiveCompare($1.app.appInfo.displayName() ?? "") == .orderedAscending
            }
    }

    /// The newer release of `app` that wasn't skipped, if there is one: what
    /// the Updates section, the counts and the badges go by. The catalog's
    /// rows and the app's page go by `rowState`.
    func update(for app: LCAppModel) -> Update? {
        guard let record = app.appInfo.flekCatalogRecord, record.isFlekstore,
              let release = releases[record.appID],
              isBehind(app, record: record, version: release.version),
              skipped[record.appID] != release.version else { return nil }
        return Update(app: app, record: record, release: release)
    }

    /// The number on the Installer's icon. Worked out each time the home screen
    /// is drawn, so without sorting.
    func badgeCount(in model: SharedModel) -> Int {
        guard !releases.isEmpty else { return 0 }
        return visibleApps(in: model).filter { update(for: $0) != nil }.count
    }

    /// Whether `app`'s own icon has the update badge: asked for in the app's
    /// settings, and an update of it is waiting.
    func showsIconBadge(for app: LCAppModel) -> Bool {
        app.appInfo.flekUpdateBadge && update(for: app) != nil
    }

    /// Puts the update badge on `app`'s own icon, or takes it off.
    func setIconBadge(_ on: Bool, for app: LCAppModel) {
        // The home screen and the app's settings read the choice from the
        // app's info, which nothing watches.
        objectWillChange.send()
        app.appInfo.flekUpdateBadge = on
    }

    /// What a row of FlekSt0re's stands for here: Update while any copy of its
    /// app is behind the row's version, else Open, for the first copy. A
    /// skipped version is still offered on its own row: the user went looking
    /// for it. FlekDeck's own row goes by what FlekDeck knows of itself.
    func rowState(for row: FSAppModel, installed: [Int: Installed]) -> RowState? {
        if row.app_id == FlekSelfUpdate.catalogID {
            return .flekDeck(hasUpdate: FlekSelfUpdate.shared.update != nil)
        }
        guard let match = installed[row.app_id] else { return nil }
        if let behind = match.copies.first(where: { isBehind($0.app, record: $0.record, version: row.app_version) }) {
            return .update(behind.app)
        }
        return .open(match.app)
    }

    // MARK: What the catalog says

    /// Rows of FlekSt0re's list, which carry each app's version and link.
    func noteRows(_ rows: [FSAppModel]) {
        FlekSelfUpdate.shared.noteRows(rows)
        let tracked = trackedIDs()
        guard !tracked.isEmpty else { return }
        var changed = false
        for row in rows where tracked.contains(row.app_id) {
            let version = row.app_version.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !version.isEmpty else { continue }
            let kept = releases[row.app_id]
            var release = kept ?? Release(version: version, name: row.app_name, icon: row.app_icon)
            if release.version != version {
                // The date was the old version's.
                release.date = nil
            }
            release.version = version
            release.name = row.app_name
            release.icon = row.app_icon
            release.link = row.install_url
            release.fileName = URL(string: row.install_url)?.lastPathComponent ?? release.fileName
            if release != kept {
                releases[row.app_id] = release
                changed = true
            }
        }
        if changed {
            save()
        }
    }

    /// An app's page, opened by the user or asked for by a check.
    func notePage(_ page: FSAppDetail) {
        guard trackedIDs().contains(page.id) else { return }
        apply(page)
        save()
    }

    /// A catalog install that has just ended. An older version chosen on the
    /// app's page has an update waiting, offered at once: where it is the
    /// first copy, what the page said came before there was an app to keep it
    /// for, and nothing else would say it before the next check.
    func noteInstalled(_ ref: FlekCatalogRef) {
        guard let latest = ref.latest, !latest.isEmpty else { return }
        if let kept = releases[ref.appID], !FlekCatalogVersion.isNewer(latest, than: kept.version) { return }
        releases[ref.appID] = Release(version: latest, name: ref.name, icon: ref.icon, link: ref.catalogLink,
                                      fileName: ref.catalogLink.flatMap { URL(string: $0)?.lastPathComponent })
        save()
    }

    private func apply(_ page: FSAppDetail) {
        guard let version = page.version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else { return }
        let kept = releases[page.id]
        var release = kept ?? Release(version: version, name: page.name ?? "", icon: page.icon ?? "")
        release.version = version
        release.date = page.date
        if let name = page.name, !name.isEmpty {
            release.name = name
        }
        if let icon = page.icon, !icon.isEmpty {
            release.icon = icon
        }
        if let file = page.install_url?.trimmingCharacters(in: .whitespacesAndNewlines), !file.isEmpty {
            release.fileName = file
        }
        if release != kept {
            releases[page.id] = release
        }
    }

    /// The install's catalog entry, at the newest version the catalog is known
    /// to have. The file behind a FlekSt0re link keeps its name from one
    /// version to the next, so a download gets the newest build whatever
    /// version the row it was started from showed, and a row can be older
    /// than what a check or the app's page has said since. An older version
    /// chosen on the app's page has a link of its own, and stays as it is.
    func freshest(_ ref: FlekCatalogRef) -> FlekCatalogRef {
        guard !ref.isExactVersion, let release = releases[ref.appID],
              FlekCatalogVersion.isNewer(release.version, than: ref.version) else { return ref }
        return FlekCatalogRef(appID: ref.appID, version: release.version, date: release.date,
                              name: ref.name, icon: ref.icon)
    }

    /// Stops offering this version. The next one is offered again.
    func skip(_ update: Update) {
        skipped[update.record.appID] = update.release.version
        save()
    }

    /// For trying updates out, from Developer Mode: the app's record is set to
    /// version 0, so whatever the catalog has counts as newer, and the catalog
    /// is asked at once.
    @MainActor
    func pretendOutdated(_ app: LCAppModel) async {
        guard let record = app.appInfo.flekCatalogRecord else { return }
        let older = FlekCatalogRef(appID: record.appID, version: Self.pretendVersion, date: nil,
                                   name: record.name, icon: record.icon)
        app.appInfo.setFlekCatalogRecord(FlekCatalogRecord(ref: older, installURL: record.installURL,
                                                           installedAt: record.installedAt))
        app.appInfo.save()
        skipped[record.appID] = nil
        save()
        await check()
        // The record isn't watched by anyone; this is.
        objectWillChange.send()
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

    /// For a moment FlekDeck is opened or brought back: checks the catalog, a
    /// few seconds later, if the last check is a day old.
    func checkIfDue() {
        guard !checkScheduled, isDue(at: Date()) else { return }
        checkScheduled = true
        Task { @MainActor [self] in
            try? await Task.sleep(nanoseconds: Self.checkDelay)
            checkScheduled = false
            guard UIApplication.shared.applicationState == .active, isDue(at: Date()) else { return }
            await check()
        }
    }

    /// Asks the catalog about every app it installed, whenever it was last asked.
    @MainActor
    func check() async {
        guard !isChecking else { return }
        let ids = trackedIDs()
        guard !ids.isEmpty else { return }
        isChecking = true
        let answers = await Self.fetchPages(Array(ids))
        isChecking = false

        var failed = false
        for answer in answers.values {
            switch answer {
            case .page(let page):
                apply(page)
            case .absent:
                break
            case .failed:
                failed = true
            }
        }
        let now = Date()
        lastTriedAt = now
        if !failed {
            lastCheckedAt = now
        }
        // What the catalog said about apps no longer installed is of no use.
        let current = trackedIDs()
        releases = releases.filter { current.contains($0.key) }
        skipped = skipped.filter { current.contains($0.key) }
        save()
    }

    private enum PageAnswer: Sendable {
        case page(FSAppDetail)
        /// Not in the catalog now, or no page that can be read.
        case absent
        /// No answer: the connection, or the server.
        case failed
    }

    /// A short wait for each answer, and nothing kept by the URL cache: a
    /// cached page would only say what was already known.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private static func fetchPages(_ ids: [Int]) async -> [Int: PageAnswer] {
        await withTaskGroup(of: (Int, PageAnswer).self) { group in
            var pending = ids.makeIterator()
            for _ in 0 ..< min(Self.concurrentRequests, ids.count) {
                if let id = pending.next() {
                    group.addTask { (id, await Self.fetchPage(id)) }
                }
            }
            var answers: [Int: PageAnswer] = [:]
            while let (id, answer) = await group.next() {
                answers[id] = answer
                if let next = pending.next() {
                    group.addTask { (next, await Self.fetchPage(next)) }
                }
            }
            return answers
        }
    }

    private static func fetchPage(_ id: Int) async -> PageAnswer {
        guard let url = URL(string: "\(FlekStoreAPI.base)/app/\(id)") else { return .absent }
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            if status >= 500 {
                return .failed
            }
            guard (200 ..< 300).contains(status),
                  let page = try? JSONDecoder().decode(FSAppDetail.self, from: data) else { return .absent }
            return .page(page)
        } catch {
            return .failed
        }
    }

    // MARK: Updating

    /// Starts updating `app` to the newer release the catalog has.
    @MainActor
    func startUpdate(_ update: Update) async -> UpdateStart {
        await startUpdate(of: update.app, appID: update.record.appID, to: update.release)
    }

    /// Starts updating `app` to the release one of FlekSt0re's rows shows.
    @MainActor
    func startUpdate(of app: LCAppModel, toRow row: FSAppModel) async -> UpdateStart {
        let release = Release(version: row.app_version, name: row.app_name, icon: row.app_icon,
                              link: row.install_url,
                              fileName: URL(string: row.install_url)?.lastPathComponent)
        return await startUpdate(of: app, appID: row.app_id, to: release)
    }

    /// Starts updating every copy of the row's app that is behind it. Gives the
    /// first that couldn't start, one open before one whose release wasn't
    /// found, for saying why: nil where each one started.
    @MainActor
    func startUpdates(toRow row: FSAppModel, in model: SharedModel) async -> (result: UpdateStart, app: LCAppModel)? {
        var firstOpen: LCAppModel?
        var firstMissing: LCAppModel?
        for app in outdatedCopies(for: row, in: model) {
            switch await startUpdate(of: app, toRow: row) {
            case .started:
                break
            case .appIsOpen:
                firstOpen = firstOpen ?? app
            case .notFound:
                firstMissing = firstMissing ?? app
            }
        }
        if let firstOpen { return (.appIsOpen, firstOpen) }
        if let firstMissing { return (.notFound, firstMissing) }
        return nil
    }

    @MainActor
    private func startUpdate(of app: LCAppModel, appID: Int, to release: Release) async -> UpdateStart {
        guard let folder = app.appInfo.relativeBundlePath,
              let record = app.appInfo.flekCatalogRecord else { return .notFound }
        if LCInstallQueue.shared.item(targeting: folder) != nil {
            return .started
        }
        if Self.isOpen(app) {
            return .appIsOpen
        }
        guard let link = await Self.downloadLink(for: release, appID: appID, installedFrom: record.installURL) else {
            return .notFound
        }
        LCInstallQueue.shared.enqueue(
            url: link,
            name: app.appInfo.displayName() ?? release.name,
            iconURL: release.icon,
            catalog: FlekCatalogRef(appID: appID, version: release.version, date: release.date,
                                    name: release.name, icon: release.icon),
            replacing: folder
        )
        FlekstoreAppsListViewModel.recordDownload(appId: appID)
        return .started
    }

    /// For the question an install from anywhere but FlekSt0re asks before it
    /// replaces an app: a line for each of the apps it offers to replace that
    /// FlekSt0re updates, as replacing it ends that. Nil where there is none.
    static func endsUpdatesNote(replacing apps: [LCAppModel]) -> String? {
        let lines = apps
            .filter { $0.appInfo.flekCatalogRecord?.isFlekstore == true }
            .map { String(format: "lc.flek.updates.replaceEnds %@".loc, $0.appInfo.displayName() ?? "") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Whether the app has a window open, or is being opened.
    static func isOpen(_ app: LCAppModel) -> Bool {
        if app.isAppRunning {
            return true
        }
        guard #available(iOS 16.0, *), let folder = app.appInfo.relativeBundlePath else { return false }
        return MultitaskDockManager.shared.apps.contains { $0.appInfo?.relativeBundlePath == folder }
    }

    /// The release's download link: the one a row gave; else the file the page
    /// names, beside the link the app was installed from, once the server says
    /// it is there; else the link FlekSt0re's search gives for the app.
    private static func downloadLink(for release: Release, appID: Int, installedFrom installURL: String) async -> String? {
        if let given = release.link, !given.isEmpty {
            return given
        }
        var unconfirmed: String?
        if let file = release.fileName, let built = Self.link(toFile: file, besideLink: installURL) {
            switch await exists(built) {
            case true?:
                return built
            case nil:
                // No answer at all, so no search would get one either: the
                // download says what is wrong.
                unconfirmed = built
            case false?:
                break
            }
        }
        if let found = await searchLink(appID: appID, name: release.name) {
            return found
        }
        return unconfirmed
    }

    /// The link to `file` in the folder `link` is in.
    static func link(toFile file: String, besideLink link: String) -> String? {
        let file = file.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !file.isEmpty, !file.contains("/"), let url = URL(string: link),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        // Left alone when it is already escaped.
        let escaped = file.removingPercentEncoding != file
            ? file
            : (file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file)
        return url.deletingLastPathComponent().absoluteString + escaped
    }

    /// Whether the server has the file: nil where it gave no answer.
    private static func exists(_ link: String) async -> Bool? {
        guard let url = URL(string: link) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 10
        do {
            let (_, response) = try await session.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
            return (200 ..< 400).contains(status)
        } catch {
            return nil
        }
    }

    /// The download link of FlekSt0re's row for the app, found by its name.
    private static func searchLink(appID: Int, name: String) async -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, var components = URLComponents(string: "\(FlekStoreAPI.base)/app/with-link") else {
            return nil
        }
        components.queryItems = [
            .init(name: "filter", value: "updates"),
            .init(name: "page", value: "0"),
            .init(name: "search", value: name),
        ]
        guard let url = components.url,
              let (data, _) = try? await session.data(from: url),
              let rows = try? JSONDecoder().decode([FSAppModel].self, from: data) else { return nil }
        return rows.first { $0.app_id == appID }?.install_url
    }

    // MARK: Keeping

    private func save() {
        let defaults = UserDefaults.standard
        let stored = Dictionary(uniqueKeysWithValues: releases.map { (String($0.key), $0.value) })
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: Keys.releases)
        }
        defaults.set(Dictionary(uniqueKeysWithValues: skipped.map { (String($0.key), $0.value) }),
                     forKey: Keys.skipped)
        defaults.set(lastCheckedAt, forKey: Keys.checkedAt)
        defaults.set(lastTriedAt, forKey: Keys.triedAt)
    }
}
