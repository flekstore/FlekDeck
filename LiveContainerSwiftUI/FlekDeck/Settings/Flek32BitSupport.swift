//
//  Flek32BitSupport.swift
//  LiveContainerSwiftUI
//
//  Opening apps made for 32-bit iPhones. FlekDeck marks such an app as it
//  installs it (LCAppInfo.is32bit: it has no 64-bit code) and starts it through
//  an emulator installed beside the other apps: LCBootstrap runs the emulator
//  in the app's place and hands it the app's path. The emulator is LiveExec32
//  (github.com/LiveContainer/LiveExec32, Apache License 2.0), which translates
//  the app's ARMv7 code while it runs, so a 32-bit app always starts with JIT.
//
//  LiveExec32 is not part of FlekDeck: its build carries Apple's iOS 10 system
//  files for the app to run on. It is fetched from the project's own release
//  instead, the first time a 32-bit app is opened or from Settings → Launch
//  Behavior, kept off the home screen (it is nothing to open by itself), and
//  used by every 32-bit app that has not been given another emulator.
//

import Combine
import SwiftUI

/// Where LiveExec32's builds come from.
private enum LiveExec32Release {
    static let bundleIdentifier = "com.kdt.LiveExec32"
    /// The project's AltStore source. The nightly's file is replaced with every
    /// build, so its address, size and date are read from here.
    static let sourceURL = URL(string: "https://github.com/LiveContainer/LiveExec32/releases/download/nightly/source.json")!
    /// Where the build has been, for when the source cannot be read.
    static let fallbackDownloadURL = "https://github.com/LiveContainer/LiveExec32/releases/download/nightly/com.kdt.liveexec32_0.0.1.ipa"

    /// The parts of the source this reads. A field that is missing or of
    /// another type is left out rather than failing the whole source.
    struct Source: Decodable {
        struct Version: Decodable {
            let downloadURL: String?
            let size: Int64?
            let date: String?

            private enum CodingKeys: String, CodingKey { case downloadURL, size, date }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                downloadURL = try? container.decodeIfPresent(String.self, forKey: .downloadURL)
                size = try? container.decodeIfPresent(Int64.self, forKey: .size)
                date = try? container.decodeIfPresent(String.self, forKey: .date)
            }
        }

        struct App: Decodable {
            let bundleIdentifier: String?
            let downloadURL: String?
            let size: Int64?
            let versionDate: String?
            let versions: [Version]?

            private enum CodingKeys: String, CodingKey {
                case bundleIdentifier, downloadURL, size, versionDate, versions
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                bundleIdentifier = try? container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
                downloadURL = try? container.decodeIfPresent(String.self, forKey: .downloadURL)
                size = try? container.decodeIfPresent(Int64.self, forKey: .size)
                versionDate = try? container.decodeIfPresent(String.self, forKey: .versionDate)
                versions = try? container.decodeIfPresent([Version].self, forKey: .versions)
            }
        }

        let apps: [App]
    }

    /// The current build as the source names it, nil where it cannot be read.
    static func read() async -> Flek32BitSupport.Release? {
        let request = URLRequest(url: sourceURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = try? JSONDecoder().decode(Source.self, from: data) else {
            return nil
        }
        let app = source.apps.first {
            $0.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
        } ?? source.apps.first
        guard let app else {
            return nil
        }
        let version = app.versions?.first
        guard let downloadURL = version?.downloadURL ?? app.downloadURL,
              URL(string: downloadURL) != nil else {
            return nil
        }
        let date = (version?.date ?? app.versionDate).flatMap { ISO8601DateFormatter().date(from: $0) }
        return Flek32BitSupport.Release(downloadURL: downloadURL, size: version?.size ?? app.size, date: date)
    }
}

@MainActor
final class Flek32BitSupport: ObservableObject {
    static let shared = Flek32BitSupport()

    static let projectURL = URL(string: "https://github.com/LiveContainer/LiveExec32")!
    /// The emulator a 32-bit app starts with unless it has its own: what
    /// Developer Settings offers as the default, and what LCBootstrap reads.
    private static let defaultEmulatorKey = "LCSelected32BitEmulator"

    struct Release: Equatable {
        let downloadURL: String
        /// In bytes, where the source says.
        let size: Int64?
        let date: Date?
    }

    enum Step: Equatable {
        case idle
        case waiting
        /// The percent done, nil while the server has not said how big it is.
        case downloading(Int?)
        case installing
    }

    @Published private(set) var step: Step = .idle
    /// The current build, once the source has been read.
    @Published private(set) var latest: Release?

    private var lastRead: Date?
    private var reading: Task<Release, Never>?
    private var item: InstallItem?
    private var cancelled = false
    private var queueWatch: AnyCancellable?

    // MARK: Emulators

    /// The emulators installed, LiveExec32 first.
    var emulators: [LCAppModel] {
        let all = DataManager.shared.model.arm32EmuApps
        return all.filter(Self.isLiveExec32) + all.filter { !Self.isLiveExec32($0) }
    }

    /// The emulator Settings shows and removes.
    var installed: LCAppModel? {
        emulators.first
    }

    var isBusy: Bool {
        step != .idle
    }

    /// Whether the source offers a newer LiveExec32 than the one installed.
    var isUpdateAvailable: Bool {
        guard let released = latest?.date,
              let installed, Self.isLiveExec32(installed),
              let installedOn = installed.appInfo.installationDate else {
            return false
        }
        return released > installedOn
    }

    private static func isLiveExec32(_ app: LCAppModel) -> Bool {
        app.appInfo.bundleIdentifier()?.caseInsensitiveCompare(LiveExec32Release.bundleIdentifier) == .orderedSame
    }

    /// The emulator `app` starts with: its own choice, else the default, else
    /// the first one installed, which then becomes the default. A choice whose
    /// emulator has been removed since is let go on the way.
    func emulator(for app: LCAppModel) -> LCAppModel? {
        let emulators = self.emulators
        func installed(at path: String) -> LCAppModel? {
            emulators.first { $0.appInfo.relativeBundlePath == path }
        }
        let own = app.uiSelected32BitEmulator
        if !own.isEmpty {
            if let emulator = installed(at: own) {
                return emulator
            }
            app.uiSelected32BitEmulator = ""
        }
        let defaults = LCUtils.appGroupUserDefault
        if let chosen = defaults.string(forKey: Self.defaultEmulatorKey), !chosen.isEmpty {
            if let emulator = installed(at: chosen) {
                return emulator
            }
            defaults.removeObject(forKey: Self.defaultEmulatorKey)
        }
        guard let first = emulators.first else {
            return nil
        }
        defaults.set(first.appInfo.relativeBundlePath, forKey: Self.defaultEmulatorKey)
        return first
    }

    // MARK: Launching

    /// Called as a 32-bit app is launched. With no emulator installed it offers
    /// to fetch LiveExec32, following the download in an alert, and returns
    /// false where the user would rather not. The emulator is signed again if
    /// the certificate has changed: it is loaded into the app's process, and
    /// nothing else signs it, as it is never opened by itself.
    static func prepare(for app: LCAppModel) async throws -> Bool {
        let support = shared
        if support.emulator(for: app) == nil {
#if !targetEnvironment(simulator)
            // Nothing is offered for an app that could not start anyway: what
            // JIT still lacks is said first, as for any app with JIT.
            try await FlekJITSetup.ensureReady(for: app)
#endif
            guard try await support.offerDownload(for: app) else {
                return false
            }
        }
        guard let emulator = support.emulator(for: app) else {
            throw "lc.flek.bit32.inSettings".loc
        }
        try await emulator.signApp(force: false)
        return true
    }

    private func offerDownload(for app: LCAppModel) async throws -> Bool {
        let name = app.appInfo.displayName() ?? ""
        let alert = UIAlertController(title: "lc.flek.bit32.needed.title".loc,
                                      message: Self.neededMessage(name: name, size: latest?.size),
                                      preferredStyle: .alert)
        let answer = Answer()
        alert.addAction(UIAlertAction(title: "lc.common.cancel".loc, style: .cancel) { _ in
            answer.give(false)
        })
        let download = UIAlertAction(title: "lc.flek.bit32.download".loc, style: .default) { _ in
            answer.give(true)
        }
        alert.addAction(download)
        alert.preferredAction = download
        // Launched with nothing of FlekDeck's on screen, from a link or a shortcut.
        guard await Self.present(alert) else {
            throw "lc.flek.bit32.inSettings".loc
        }
        // The size follows once the source has been read.
        Task { [weak alert] in
            let release = await self.refreshLatest()
            alert?.message = Self.neededMessage(name: name, size: release.size)
        }
        guard await answer.value else {
            return false
        }
        return try await installShowingProgress()
    }

    /// Fetches LiveExec32 under an alert that follows the download and can stop it.
    private func installShowingProgress() async throws -> Bool {
        let alert = UIAlertController(title: "lc.flek.bit32.name".loc,
                                      message: Self.progressText(.waiting),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "lc.common.cancel".loc, style: .cancel) { [weak self] _ in
            self?.cancel()
        })
        await Self.present(alert)
        // Sent as the step changes, with the new one.
        let watch = $step.sink { [weak alert] step in
            alert?.message = Self.progressText(step)
        }
        defer { watch.cancel() }
        do {
            let installed = try await install()
            await Self.dismiss(alert)
            return installed
        } catch {
            await Self.dismiss(alert)
            throw error
        }
    }

    // MARK: Installing

    /// The current build, from the source, read again after a while.
    @discardableResult
    func refreshLatest() async -> Release {
        if let latest, let lastRead, Date().timeIntervalSince(lastRead) < 10 * 60 {
            return latest
        }
        if let reading {
            return await reading.value
        }
        let task = Task {
            await LiveExec32Release.read()
                ?? Release(downloadURL: LiveExec32Release.fallbackDownloadURL, size: nil, date: nil)
        }
        reading = task
        let release = await task.value
        reading = nil
        latest = release
        lastRead = Date()
        return release
    }

    /// Downloads the current LiveExec32 and installs it in place of the copy
    /// there was, then makes it the default where none is chosen. Returns false
    /// where the download was stopped. While one is under way, waits for it
    /// rather than starting another.
    @discardableResult
    func install() async throws -> Bool {
        let queue = LCInstallQueue.shared
        if let item {
            return try await finish(item, in: queue)
        }
        cancelled = false
        step = .waiting
        let release = await refreshLatest()
        guard !cancelled else {
            step = .idle
            return false
        }
        let item = queue.enqueue(url: release.downloadURL, name: "lc.flek.bit32.name".loc,
                                 iconURL: nil, is32BitSupport: true)
        self.item = item
        queueWatch = queue.objectWillChange
            .merge(with: queue.progressFlushed)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.follow() }
        follow()
        return try await finish(item, in: queue)
    }

    /// Stops the download. One already being installed goes on to its end, as
    /// the queue cannot stop it halfway, but the app it was for is not opened.
    func cancel() {
        cancelled = true
        if let item {
            LCInstallQueue.shared.cancel(item)
        }
    }

    /// Removes LiveExec32. A 32-bit app asks for it again when next opened.
    func remove() throws {
        guard let emulator = installed else {
            return
        }
        try emulator.uninstall(removingContainers: true)
        DataManager.shared.model.arm32EmuApps.removeAll { $0 == emulator }
        let defaults = LCUtils.appGroupUserDefault
        if defaults.string(forKey: Self.defaultEmulatorKey) == emulator.appInfo.relativeBundlePath {
            defaults.removeObject(forKey: Self.defaultEmulatorKey)
        }
    }

    private func finish(_ item: InstallItem, in queue: LCInstallQueue) async throws -> Bool {
        let phase = await queue.waitUntilFinished(item)
        if self.item === item {
            self.item = nil
            queueWatch = nil
            step = .idle
        }
        switch phase {
        case .completed:
            makeDefaultWhereNoneIsChosen()
            return !cancelled
        case .failed(let message):
            queue.dismissFailed(item)
            throw "lc.flek.bit32.failed %@".localizeWithFormat(message)
        default:
            return false
        }
    }

    private func follow() {
        guard let item else {
            return
        }
        let next: Step
        switch item.phase {
        case .queued:
            next = .waiting
        case .downloading:
            next = .downloading(item.totalBytes > 0 ? min(99, Int((item.downloadProgress * 100).rounded())) : nil)
        case .waitingForInstall, .installing:
            next = .installing
        default:
            return
        }
        if step != next {
            step = next
        }
    }

    private func makeDefaultWhereNoneIsChosen() {
        let defaults = LCUtils.appGroupUserDefault
        let chosen = defaults.string(forKey: Self.defaultEmulatorKey) ?? ""
        let emulators = self.emulators
        if !emulators.contains(where: { $0.appInfo.relativeBundlePath == chosen }), let first = emulators.first {
            defaults.set(first.appInfo.relativeBundlePath, forKey: Self.defaultEmulatorKey)
        }
    }

    // MARK: Text

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func neededMessage(name: String, size: Int64?) -> String {
        if let size {
            return "lc.flek.bit32.needed.message %@ %@".localizeWithFormat(name, sizeText(size))
        }
        return "lc.flek.bit32.needed.message %@".localizeWithFormat(name)
    }

    static func progressText(_ step: Step) -> String {
        switch step {
        case .idle, .waiting:
            return "lc.flek.bit32.waiting".loc
        case .downloading(let percent?):
            return "lc.flek.bit32.downloading %lld".localizeWithFormat(percent)
        case .downloading(nil):
            return "lc.flek.bit32.downloading".loc
        case .installing:
            return "lc.flek.bit32.installing".loc
        }
    }

    // MARK: Alerts

    /// The answer an alert's buttons give, waited for once it is up.
    @MainActor
    private final class Answer {
        private var continuation: CheckedContinuation<Bool, Never>?
        private var given: Bool?

        var value: Bool {
            get async {
                if let given {
                    return given
                }
                return await withCheckedContinuation { continuation = $0 }
            }
        }

        func give(_ answer: Bool) {
            guard given == nil else {
                return
            }
            given = answer
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }

    /// The top of the key window's presentations, leaving out one on its way
    /// off screen, such as the alert that led here.
    private static func topViewController() -> UIViewController? {
        var top = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .windows.first { $0.isKeyWindow }?
            .rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    /// Presents `controller` once what is on screen has finished coming or
    /// going, as a presentation during a transition is refused. False where
    /// there is nothing to present it from.
    @discardableResult
    private static func present(_ controller: UIViewController) async -> Bool {
        for _ in 0..<5 {
            guard let top = topViewController() else {
                return false
            }
            if let coordinator = top.transitionCoordinator {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    coordinator.animate(alongsideTransition: nil) { _ in continuation.resume() }
                }
                continue
            }
            top.present(controller, animated: true)
            return true
        }
        return false
    }

    /// Takes down `controller` if the user has not already, once it is fully up.
    private static func dismiss(_ controller: UIViewController) async {
        if let coordinator = controller.transitionCoordinator {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                coordinator.animate(alongsideTransition: nil) { _ in continuation.resume() }
            }
        }
        guard controller.presentingViewController != nil, !controller.isBeingDismissed else {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            controller.dismiss(animated: true) { continuation.resume() }
        }
    }
}

/// Settings → Launch Behavior: whether 32-bit apps can be opened, and the
/// download, update and removal of what opens them.
struct Flek32BitSupportSection: View {
    @ObservedObject private var support = Flek32BitSupport.shared
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var errorMessage: String?
    @State private var confirmingRemoval = false

    var body: some View {
        // Read from the shared model, so the section follows installs.
        let isInstalled = !sharedModel.arm32EmuApps.isEmpty
        Section {
            HStack {
                Text("lc.flek.bit32.name".loc)
                Spacer()
                Text(status(isInstalled: isInstalled))
                    .foregroundStyle(.secondary)
            }
            if support.isBusy {
                Button("lc.common.cancel".loc) {
                    support.cancel()
                }
            } else if !isInstalled {
                Button(withSize("lc.flek.bit32.download")) {
                    start()
                }
            } else {
                if support.isUpdateAvailable {
                    Button(withSize("lc.flek.bit32.update")) {
                        start()
                    }
                }
                Button("lc.flek.bit32.remove".loc, role: .destructive) {
                    confirmingRemoval = true
                }
            }
        } header: {
            Text("lc.flek.bit32.section".loc)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("lc.flek.bit32.footer".loc)
                // In the footer's own size, on one line: a Link takes the body
                // font and centres the lines it wraps to.
                Link("lc.flek.bit32.credit".loc, destination: Flek32BitSupport.projectURL)
                    .font(.footnote)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .task {
            _ = await support.refreshLatest()
        }
        .confirmationDialog("lc.flek.bit32.remove.title".loc, isPresented: $confirmingRemoval,
                            titleVisibility: .visible) {
            Button("lc.flek.bit32.remove".loc, role: .destructive) {
                do {
                    try support.remove()
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } message: {
            Text("lc.flek.bit32.remove.message".loc)
        }
        .alert("lc.common.error".loc, isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func status(isInstalled: Bool) -> String {
        if support.isBusy {
            return Flek32BitSupport.progressText(support.step)
        }
        return isInstalled ? "lc.flek.bit32.installed".loc : "lc.flek.bit32.notInstalled".loc
    }

    /// The button's title, with the download's size once the source has said.
    private func withSize(_ key: String) -> String {
        guard let size = support.latest?.size else {
            return key.loc
        }
        return "\(key) %@".localizeWithFormat(Flek32BitSupport.sizeText(size))
    }

    private func start() {
        Task {
            do {
                try await support.install()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
