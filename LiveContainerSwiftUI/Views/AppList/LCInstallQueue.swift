//
//  LCInstallQueue.swift
//  LiveContainerSwiftUI
//
//  Manages a queue of app downloads and installations.
//  Downloads run concurrently (up to 3 at a time); installations
//  run serially since extraction and signing touch shared filesystem state.
//

import Combine
import SwiftUI

// MARK: - InstallPhase

enum InstallPhase: Equatable {
    case queued
    case downloading
    case waitingForInstall
    case installing
    case completed
    case failed(String)
    case cancelled
}

// MARK: - InstallItem

@MainActor
final class InstallItem: Identifiable, Equatable {
    let id = UUID()
    let url: String
    let name: String?
    let iconURL: String?
    /// True when the user started this install by hand (Import IPA / Install from
    /// URL) instead of tapping an app in a catalog. Those installs have no row of
    /// their own in the installer list to show progress on, so the installer
    /// surfaces them in its own tray.
    let isManual: Bool
    /// Icon / name / bundle-ID changes chosen on the app's page, applied to the
    /// bundle as it is installed.
    let overrides: FlekInstallOverrides?
    /// FlekDeck's 32-bit support (LiveExec32, see `Flek32BitSupport`), fetched as
    /// a 32-bit app is opened or from Settings. It takes no slot on the home
    /// screen, where it would not stay: its progress is shown where it was asked
    /// for. And it replaces the copy there was without asking.
    let is32BitSupport: Bool
    /// The FlekSt0re catalog entry this install comes from, kept with the app
    /// once installed so that its updates can be found (`FlekCatalogRecord`).
    /// Nil for anything installed from a file, a link or another source.
    let catalog: FlekCatalogRef?
    /// The installed app this install replaces, by its folder: an update. It
    /// takes that app's place without asking whether to replace it.
    let replacing: String?
    /// A second copy of an app installed already, asked for as one (Install
    /// Copy on the app's page): it goes in a folder of its own beside the
    /// first, without asking whether to replace it.
    let isCopy: Bool
    /// The bundle ID the app has, where its catalog says (a custom repo's
    /// `bundleIdentifier`): which installed app it is can be known before the
    /// download.
    let bundleID: String?
    /// The installed app this install is shown on, by folder: the one it
    /// replaces, or is expected to. Its progress is drawn over that app's icon,
    /// and the app can't be opened meanwhile; with none, the install has a tile
    /// of its own on the home screen. Known from the start for an update, from
    /// the catalog's bundle ID or the IPA itself as soon as one of them is at
    /// hand, and for certain once the install has chosen what to replace
    /// (`LCInstallQueue.setTarget`).
    fileprivate(set) var target: String?

    var phase: InstallPhase = .queued
    /// Download progress 0…1
    var downloadProgress: Double = 0
    /// Bytes received and expected. `totalBytes` stays 0 when the server sends no
    /// length, and `downloadProgress` with it.
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    /// The name inside the bundle, once extraction has read it — the first real
    /// name a hand-started install has.
    var resolvedName: String?
    /// Install (decompress + sign) progress 0…1
    var installProgress: Double = 0

    /// The progress as the screen shows it: whole percents, and for a download
    /// whose size the server never gave, tenths of a megabyte. Ticks that agree
    /// on this look the same everywhere progress is drawn.
    struct ShownProgress: Equatable {
        var percent: Int
        var installPercent: Int
        var downloadedTenthsOfMB: Int64
    }

    var shownProgress: ShownProgress {
        ShownProgress(percent: Int((installState.fraction * 100).rounded()),
                      installPercent: Int((installProgress * 100).rounded()),
                      downloadedTenthsOfMB: totalBytes > 0 ? 0 : downloadedBytes / 100_000)
    }

    /// What the queue last told its observers this item's progress looked like.
    /// See `LCInstallQueue.progressDidChange`.
    var publishedProgress: ShownProgress?

    // Internal download state
    var downloadHelper: DownloadHelper?
    var downloadedFileURL: URL?
    var progressCancellable: AnyCancellable?
    var downloadingCancellable: AnyCancellable?

    init(url: String, name: String?, iconURL: String?, isManual: Bool = false,
         is32BitSupport: Bool = false, overrides: FlekInstallOverrides? = nil,
         catalog: FlekCatalogRef? = nil, replacing: String? = nil, isCopy: Bool = false,
         bundleID: String? = nil, target: String? = nil) {
        self.url = url
        self.name = name
        self.iconURL = iconURL
        self.isManual = isManual
        self.is32BitSupport = is32BitSupport
        self.overrides = overrides
        self.catalog = catalog
        self.replacing = replacing
        self.isCopy = isCopy
        self.bundleID = bundleID
        self.target = target
    }

    /// Snapshot for rendering in the UI (cards, rows, cells).
    var installState: FlekInstallState {
        let fraction: Double
        let indeterminate: Bool
        let isInstalling: Bool
        var failed = false
        var errorMessage: String? = nil

        switch phase {
        case .queued:
            fraction = 0
            indeterminate = true
            isInstalling = false
        case .downloading:
            fraction = 0.8 * downloadProgress
            indeterminate = false
            isInstalling = false
        case .waitingForInstall:
            fraction = 0.8
            indeterminate = true
            isInstalling = true
        case .installing:
            if downloadProgress > 0.01 {
                // Had a download phase → install fills 80%→100%
                fraction = 0.8 + 0.2 * installProgress
            } else {
                // Local-file install → 0%→100%
                fraction = installProgress
            }
            indeterminate = installProgress == 0
            isInstalling = true
        case .completed:
            fraction = 1.0
            indeterminate = false
            isInstalling = false
        case .failed(let message):
            fraction = 0
            indeterminate = false
            isInstalling = false
            failed = true
            errorMessage = message
        case .cancelled:
            fraction = 0
            indeterminate = true
            isInstalling = false
        }

        return FlekInstallState(
            name: name,
            iconURL: iconURL,
            fraction: fraction,
            indeterminate: indeterminate,
            isInstalling: isInstalling,
            installFraction: installProgress,
            failed: failed,
            errorMessage: errorMessage
        )
    }

    var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    nonisolated static func == (lhs: InstallItem, rhs: InstallItem) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - LCInstallQueue

@MainActor
final class LCInstallQueue: ObservableObject {
    static let shared = LCInstallQueue()

    @Published private(set) var items: [InstallItem] = []

    /// URLs that finished installing successfully (for checkmark animation).
    @Published var completedURLs: Set<String> = []

    private let maxConcurrentDownloads = 3
    private var isInstalling = false

    /// Progress arrives far faster than it can be seen to move: a download
    /// reports every 64 KB or so, an extraction every step it takes, and each
    /// `objectWillChange` redraws every view that watches the queue, the home
    /// screen and the Installer included. So a tick only records the new
    /// numbers; observers hear of them at most this often, and only once
    /// something they draw has changed. Phase changes are still sent at once.
    private static let progressInterval: UInt64 = 100_000_000 // 0.1 s
    private var progressFlushPending = false

    /// Sent at every flush, whether or not anything the screen draws has moved.
    /// For the background task, whose bar the system draws finer than the
    /// screen's whole percents: see `LCInstallBackgroundTaskManager.progressUnits`.
    let progressFlushed = PassthroughSubject<Void, Never>()

    /// Sent when an install comes to be shown on another installed app, or on
    /// none: the home screen moves it between that app's icon and a tile of
    /// its own.
    let targetChanged = PassthroughSubject<Void, Never>()

    /// Set by LCAppListView. Called (serially) when an item is ready
    /// for extraction + signing. The file to install is at
    /// `item.downloadedFileURL` (remote) or `URL(string: item.url)` (local).
    var installHandler: ((InstallItem) async throws -> Void)?

    /// Items that should occupy a slot on the home screen: everything still in
    /// flight PLUS failed installs, which stay (shown as a failed icon) until the
    /// user taps them and chooses Delete. Completed/cancelled items are gone.
    /// One shown on an installed app is among them, but the home screen draws
    /// it on that app's own icon (`installShown(on:)`).
    var activeItems: [InstallItem] {
        items.filter { item in
            if item.is32BitSupport {
                return false
            }
            switch item.phase {
            case .completed, .cancelled: return false
            default: return true
            }
        }
    }

    /// Whether anything is being downloaded or installed, or waits to be.
    var isBusy: Bool {
        items.contains(where: isActive)
    }

    /// Hand-started installs (Import IPA / Install from URL), including ones that
    /// just finished or failed — those linger in `items` for a few seconds so the
    /// UI can show the final state before they disappear.
    var manualItems: [InstallItem] {
        items.filter { $0.isManual }
    }

    /// Those waiting for an item to come to its end, by item.
    private var finishWaiters: [UUID: [CheckedContinuation<InstallPhase, Never>]] = [:]

    // MARK: Public API

    /// Queues the download and install, and returns the item that follows it:
    /// the one already under way where the same address is queued.
    @discardableResult
    func enqueue(url: String, name: String?, iconURL: String?, isManual: Bool = false,
                 is32BitSupport: Bool = false,
                 overrides: FlekInstallOverrides? = nil,
                 catalog: FlekCatalogRef? = nil, replacing: String? = nil,
                 isCopy: Bool = false, bundleID: String? = nil,
                 target knownTarget: String? = nil) -> InstallItem {
        // The same install already under way is followed rather than started
        // again: the same link, replacing the same app, or making a new app or
        // a new copy as that one does. Two copies of an app updated at once
        // share a link and are two installs.
        if let queued = items.first(where: {
            $0.url == url && isActive($0) && $0.replacing == replacing && $0.isCopy == isCopy
        }) {
            return queued
        }
        let target = knownTarget ?? replacing
            ?? expectedTarget(url: url, bundleID: bundleID, overrides: overrides,
                              isCopy: isCopy, is32BitSupport: is32BitSupport)
        // An earlier install shown on the same app that failed gives way to
        // this one, so the app's icon shows this one's progress, not that
        // failure.
        if let target {
            for failed in items where failed.target == target && failed.isFailed {
                dismissFailed(failed)
            }
        }
        let item = InstallItem(url: url, name: name, iconURL: iconURL, isManual: isManual,
                               is32BitSupport: is32BitSupport, overrides: overrides,
                               catalog: catalog, replacing: replacing, isCopy: isCopy,
                               bundleID: bundleID, target: target)
        items.append(item)
        // Called from a foreground user action, which is the only point the system
        // accepts a continued-processing submission from.
        LCInstallBackgroundTask.begin(for: item)
        startNextDownloads()
        updateIdleTimer()
        return item
    }

    /// Waits until `item` has been installed, has failed or been cancelled, and
    /// says which.
    func waitUntilFinished(_ item: InstallItem) async -> InstallPhase {
        switch item.phase {
        case .completed, .failed, .cancelled:
            return item.phase
        default:
            return await withCheckedContinuation { continuation in
                finishWaiters[item.id, default: []].append(continuation)
            }
        }
    }

    func cancel(_ item: InstallItem) {
        // An app being installed cannot be stopped halfway. Letting the queue
        // go on meanwhile would install two at once, and this one would be
        // installed all the same.
        guard item.phase != .installing else { return }
        item.downloadHelper?.cancel()
        item.progressCancellable = nil
        item.downloadingCancellable = nil
        item.phase = .cancelled
        items.removeAll { $0.id == item.id }
        objectWillChange.send()
        finished(item)
        startNextDownloads()
        processInstallQueue()
        updateIdleTimer()
    }

    func cancel(url: String) {
        guard let item = items.first(where: { $0.url == url && isActive($0) }) else { return }
        cancel(item)
    }

    /// Look up an active item by its install URL.
    func item(for url: String) -> InstallItem? {
        items.first { $0.url == url && isActive($0) }
    }

    /// The install under way that is shown on the installed app in `folder`.
    func item(targeting folder: String) -> InstallItem? {
        items.first { $0.target == folder && isActive($0) }
    }

    /// The install the icon of the app in `folder` shows: one under way, else
    /// one that failed and hasn't been dismissed yet.
    func installShown(on folder: String) -> InstallItem? {
        item(targeting: folder) ?? items.last { $0.target == folder && $0.isFailed }
    }

    /// Moves `item` to the installed app in `folder`, or to a tile of its own
    /// for nil: what the install chose to replace, or what its IPA turned out
    /// to be.
    func setTarget(_ folder: String?, of item: InstallItem) {
        guard item.target != folder else { return }
        item.target = folder
        objectWillChange.send()
        targetChanged.send()
    }

    /// The same install once more, after it failed, shown where it was.
    @discardableResult
    func retry(_ failed: InstallItem) -> InstallItem {
        enqueue(url: failed.url, name: failed.name, iconURL: failed.iconURL, isManual: failed.isManual,
                is32BitSupport: failed.is32BitSupport, overrides: failed.overrides,
                catalog: failed.catalog, replacing: failed.replacing, isCopy: failed.isCopy,
                bundleID: failed.bundleID, target: failed.target)
    }

    /// The installed app an install is expected to replace, before it starts:
    /// by the bundle ID chosen for it on the app's page, else the one its
    /// catalog gave, else the one in the IPA where that is a file at hand.
    private func expectedTarget(url: String, bundleID: String?, overrides: FlekInstallOverrides?,
                                isCopy: Bool, is32BitSupport: Bool) -> String? {
        guard !isCopy, !is32BitSupport else { return nil }
        if let chosen = overrides?.bundleID, !chosen.isEmpty {
            return installedFolder(forBundleID: chosen, matchingOriginals: false)
        }
        if let bundleID, !bundleID.isEmpty {
            return installedFolder(forBundleID: bundleID)
        }
        guard let fileURL = URL(string: url), fileURL.isFileURL else { return nil }
        return installedFolder(forBundleID: FlekIPABundleID.read(fromIPAAt: fileURL))
    }

    /// The one app on the home screen with this bundle ID, or made from an app
    /// with it and given another at install: the one an install of it would
    /// replace. None where there are several, which the install asks about.
    private func installedFolder(forBundleID bundleID: String?, matchingOriginals: Bool = true) -> String? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        let model = DataManager.shared.model
        let visible = model.apps + (model.isHiddenAppUnlocked ? model.hiddenApps : [])
        let matches = visible.filter { app in
            app.appInfo.bundleIdentifier() == bundleID
                || (matchingOriginals && FlekInstallOverrides.originalBundleId(of: app.appInfo) == bundleID)
        }
        guard matches.count == 1 else { return nil }
        return matches[0].appInfo.relativeBundlePath
    }

    /// Called by the install handler to report extraction/signing progress.
    func updateInstallProgress(_ item: InstallItem, fraction: Double) {
        item.installProgress = fraction
        progressDidChange()
    }

    /// Called by the install handler when install succeeds.
    func markCompleted(_ item: InstallItem) {
        item.phase = .completed
        completedURLs.insert(item.url)
        cleanupItem(item)
        isInstalling = false
        objectWillChange.send()
        finished(item)
        processInstallQueue()
        startNextDownloads()
        updateIdleTimer()
    }

    /// Called by the install handler when install fails. The item is kept on the
    /// home screen as a failed icon (not auto-removed) until the user taps it and
    /// chooses Delete via `dismissFailed`, so only its resources are released here.
    func markFailed(_ item: InstallItem, error: String) {
        item.phase = .failed(error)
        item.progressCancellable = nil
        item.downloadingCancellable = nil
        if let fileURL = item.downloadedFileURL {
            try? FileManager.default.removeItem(at: fileURL)
            item.downloadedFileURL = nil
        }
        item.overrides?.cleanUpStagedIcon()
        isInstalling = false
        objectWillChange.send()
        finished(item)
        processInstallQueue()
        startNextDownloads()
        updateIdleTimer()
    }

    /// Called by the install when the user called it off on its way: gone, as
    /// a cancelled download is, not kept as a failure. Shown on an installed
    /// app's icon, it would otherwise leave the failed mark on an app the user
    /// had just chosen to keep as it was.
    private func markCancelled(_ item: InstallItem) {
        item.phase = .cancelled
        item.progressCancellable = nil
        item.downloadingCancellable = nil
        if let fileURL = item.downloadedFileURL {
            try? FileManager.default.removeItem(at: fileURL)
            item.downloadedFileURL = nil
        }
        item.overrides?.cleanUpStagedIcon()
        items.removeAll { $0.id == item.id }
        isInstalling = false
        objectWillChange.send()
        finished(item)
        processInstallQueue()
        startNextDownloads()
        updateIdleTimer()
    }

    /// Remove a failed item from the queue (and thus the home screen) when the
    /// user dismisses it from the failed-install alert.
    func dismissFailed(_ item: InstallItem) {
        item.progressCancellable = nil
        item.downloadingCancellable = nil
        if let fileURL = item.downloadedFileURL {
            try? FileManager.default.removeItem(at: fileURL)
            item.downloadedFileURL = nil
        }
        item.overrides?.cleanUpStagedIcon()
        items.removeAll { $0.id == item.id }
        objectWillChange.send()
        updateIdleTimer()
    }

    // MARK: Internal

    private func isActive(_ item: InstallItem) -> Bool {
        switch item.phase {
        case .completed, .failed, .cancelled: return false
        default: return true
        }
    }

    /// Keeps the display awake while any download or install is in flight.
    /// Called on every queue state change: the idle (auto-lock) timer stays
    /// disabled as long as at least one item is still active (queued /
    /// downloading / waiting / installing), and is re-enabled once the queue
    /// drains. Note this only suppresses the *automatic* idle lock — it can't
    /// stop a manual lock (power button) or keep work running once the app is
    /// actually suspended in the background. The timer is shared with other
    /// waits, so it goes through FlekKeepAwake rather than being set here.
    private func updateIdleTimer() {
        FlekKeepAwake.set(items.contains { isActive($0) }, for: .installs)
    }

    /// Tells those waiting on `item` that it has come to its end.
    private func finished(_ item: InstallItem) {
        finishWaiters.removeValue(forKey: item.id)?.forEach { $0.resume(returning: item.phase) }
    }

    /// Called on every progress tick. See `progressInterval`.
    private func progressDidChange() {
        guard !progressFlushPending else { return }
        progressFlushPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: LCInstallQueue.progressInterval)
            self?.flushProgress()
        }
    }

    private func flushProgress() {
        progressFlushPending = false
        var moved = false
        for item in items {
            let shown = item.shownProgress
            if shown != item.publishedProgress {
                item.publishedProgress = shown
                moved = true
            }
        }
        if moved {
            objectWillChange.send()
        }
        progressFlushed.send()
    }

    private func cleanupItem(_ item: InstallItem) {
        item.progressCancellable = nil
        item.downloadingCancellable = nil
        if let fileURL = item.downloadedFileURL {
            try? FileManager.default.removeItem(at: fileURL)
            item.downloadedFileURL = nil
        }
        item.overrides?.cleanUpStagedIcon()
        // Remove completed/failed items from the list after a short delay
        // so the UI has time to show the final state.
        let itemId = item.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds
            self?.items.removeAll { $0.id == itemId }
        }
    }

    private func startNextDownloads() {
        let activeDownloads = items.filter { $0.phase == .downloading }.count
        let slotsAvailable = maxConcurrentDownloads - activeDownloads
        guard slotsAvailable > 0 else { return }

        let queued = items.filter { $0.phase == .queued }
        for item in queued.prefix(slotsAvailable) {
            startDownload(item)
        }
    }

    private func startDownload(_ item: InstallItem) {
        guard let url = URL(string: item.url) else {
            item.phase = .failed("lc.appList.urlInvalidError".loc)
            objectWillChange.send()
            finished(item)
            updateIdleTimer()
            return
        }

        // Local file — skip download, go straight to install queue
        if url.isFileURL {
            item.phase = .waitingForInstall
            objectWillChange.send()
            processInstallQueue()
            return
        }

        // Validate file extension
        let lc = url.lastPathComponent.lowercased()
        if !lc.hasSuffix(".ipa") && !lc.hasSuffix(".tipa") {
            // Allow — the server may redirect to a valid IPA
        }

        item.phase = .downloading
        let helper = DownloadHelper()
        item.downloadHelper = helper
        objectWillChange.send()

        // Observe download progress via Combine
        item.progressCancellable = helper.$downloadProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item, weak helper] progress in
                guard let self, let item else { return }
                item.downloadProgress = Double(progress)
                if let helper {
                    item.downloadedBytes = helper.downloadedSize
                    item.totalBytes = helper.totalSize
                }
                self.progressDidChange()
            }

        Task { [weak self] in
            guard let self else { return }

            let fm = FileManager.default
            let dest = fm.temporaryDirectory
                .appendingPathComponent("\(item.id.uuidString)_\(url.lastPathComponent)")
            if fm.fileExists(atPath: dest.path) {
                try? fm.removeItem(at: dest)
            }

            do {
                try await helper.download(url: url, to: dest)
                if helper.cancelled {
                    item.phase = .cancelled
                    self.items.removeAll { $0.id == item.id }
                    self.objectWillChange.send()
                    self.finished(item)
                    self.startNextDownloads()
                    self.updateIdleTimer()
                    return
                }
                item.downloadedFileURL = dest
                // The IPA is here now, and says which app it is, where
                // nothing else did: an install of an app on the home screen
                // goes on over that app's icon. A bundle ID chosen for it
                // decides that instead.
                if item.target == nil, !item.isCopy, !item.is32BitSupport,
                   item.overrides?.bundleID?.isEmpty ?? true {
                    let found = await Task.detached { FlekIPABundleID.read(fromIPAAt: dest) }.value
                    guard item.phase == .downloading else {
                        // Cancelled while it was read.
                        try? fm.removeItem(at: dest)
                        item.downloadedFileURL = nil
                        return
                    }
                    self.setTarget(self.installedFolder(forBundleID: found), of: item)
                }
                item.phase = .waitingForInstall
                item.progressCancellable = nil
                self.objectWillChange.send()
                self.processInstallQueue()
            } catch {
                item.phase = .failed(error.localizedDescription)
                item.progressCancellable = nil
                self.objectWillChange.send()
                self.finished(item)
            }

            self.startNextDownloads()
            self.updateIdleTimer()
        }
    }

    private func processInstallQueue() {
        guard !isInstalling else { return }
        guard let nextItem = items.first(where: { $0.phase == .waitingForInstall }) else { return }

        isInstalling = true
        nextItem.phase = .installing
        nextItem.installProgress = 0
        objectWillChange.send()

        Task { [weak self] in
            guard let self else { return }

            do {
                try await self.installHandler?(nextItem)
                self.markCompleted(nextItem)
            } catch is CancellationError {
                // Declined by the user: the replace question, the bundle ID
                // asked for, or the unlock a locked app needs.
                self.markCancelled(nextItem)
            } catch {
                self.markFailed(nextItem, error: error.localizedDescription)
            }
        }
    }
}
