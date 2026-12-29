//
//  FlekJITSetup.swift
//  LiveContainerSwiftUI
//
//  Whether JIT can be enabled as things stand, asked before an app set to
//  launch with JIT is started. A guest enables JIT for itself as it launches,
//  so one started without a working setup fails there, and all the user gets
//  is an error the next time FlekDeck opens. Asked first, the same thing is a
//  warning that says where JIT is set up, and the app is not started.
//

import Network
import SwiftUI

/// What built-in JIT needs that can be told without trying to enable it.
enum FlekBuiltInJIT {
    /// Why built-in JIT cannot work in this copy of FlekDeck whatever the user
    /// sets up, or nil. Read once: none of it changes while the app runs.
    static let blocker: String? = {
#if targetEnvironment(simulator)
        return "lc.flek.jit.blocker.simulator".loc
#else
        guard #available(iOS 17.4, *) else {
            return "lc.flek.jit.blocker.os".loc
        }
        guard LCUtils.isBuiltInJITLoadable() else {
            return "lc.flek.jit.blocker.unavailable".loc
        }
        // A debugger only attaches to a process signed with get-task-allow, and
        // the signature is whatever this copy was last signed with. A guest
        // runs in LiveProcess when in a window, in the app itself otherwise.
        let liveProcess = Bundle.main.builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex/LiveProcess").path
        for executable in [Bundle.main.executablePath, liveProcess] {
            if let executable, let entitlements = FlekSignature.entitlements(ofExecutableAt: executable),
               entitlements["get-task-allow"] as? Bool != true {
                return "lc.flek.jit.blocker.entitlement".loc
            }
        }
        return nil
#endif
    }()

    /// Starts a copy that has never had an enabler chosen on built-in JIT, the
    /// one enabler that needs nothing outside FlekDeck. What it would start on
    /// otherwise, upstream's default, wants a server on a computer, and its
    /// address and a UDID are the first thing the JIT page then asks for.
    /// A copy with such an address filled in is left as it is.
    static func adoptWhereNothingIsChosen() {
        let defaults = LCUtils.appGroupUserDefault
        guard defaults.object(forKey: "LCJITEnablerType") == nil,
              (defaults.string(forKey: "LCSideJITServerAddress") ?? "").isEmpty,
              #available(iOS 17.4, *),
              // By its file rather than by loading it, which this is too early for.
              let frameworks = Bundle.main.privateFrameworksURL,
              FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("StikJITHeadless.framework/StikJITHeadless").path) else {
            return
        }
        defaults.set(JITEnablerType.StikJITHeadless.rawValue, forKey: "LCJITEnablerType")
    }

    static var hasPairingFile: Bool {
        (try? LCPath.pairingFilePath.checkResourceIsReachable()) ?? false
    }

    /// Whether the developer disk image has been downloaded, which the first
    /// check or start with JIT does, and which takes a network: without one
    /// either can only fail.
    static var hasDiskImage: Bool {
        let folder = LCUtils.builtInJITFolder().appendingPathComponent("DMG")
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return false
        }
        for case let file as URL in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            return true
        }
        return false
    }

    /// Whether a pairing file, read as a property list, holds a RemotePairing
    /// record, which is the one StikJIT connects with. A pairing file made by
    /// an older tool holds only a lockdown record.
    static func isUsablePairingFile(_ file: [String: Any]) -> Bool {
        file["public_key"] is Data && file["private_key"] is Data && file["identifier"] is String
    }

    /// Keeps `data` as the pairing file, if it is one built-in JIT can use.
    /// One that is not would otherwise fail much later, at an app's launch,
    /// with an error that says nothing about the file.
    static func storePairingFile(_ data: Data) throws {
        guard let file = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              isUsablePairingFile(file) else {
            throw "lc.flek.jit.pairingFile.wrongKind".loc
        }
        let destination = LCPath.pairingFilePath
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
    }

    /// What a pairing file made on this device carries besides its record.
    static let madeOnDeviceKey = "created_on_device"

    /// Whether the pairing file was made on this device rather than imported,
    /// for saying which. The file says so itself: a note of it kept anywhere
    /// else would be lost, or left behind, the moment the file is copied out
    /// and imported again.
    static var isPairingFileMadeOnDevice: Bool {
        guard let data = try? Data(contentsOf: LCPath.pairingFilePath),
              let record = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return false
        }
        return record[madeOnDeviceKey] as? Bool == true
    }

    /// Whether this device's pairing service answers through the VPN, on the
    /// port it was last found on or on 49152, which is also the only way to
    /// tell that LocalDevVPN is connected: another app's VPN cannot be asked
    /// about. Quick; a service that has moved is found by
    /// `FlekJITPort.search`.
    static func isDeviceReachable() async -> Bool {
        await FlekJITPort.find(search: false).found != nil
    }

    /// Where the pairing service answers, wherever it is: where it has moved
    /// off its port, that takes the search, which is only worth it where JIT
    /// can be started at all, not over mobile data, nor where the service
    /// turns connections down (`FlekJITPort.Lookup.turnedDownOn`). With mobile
    /// data in use beside Wi-Fi it is made: the service may have moved there as
    /// anywhere, and mobile data is the reason only where it is not found.
    /// - Parameter willSearch: Called on the main queue as the search begins.
    static func findMovedService(willSearch: (() -> Void)? = nil) async -> FlekJITPort.Lookup {
        let lookup = await FlekJITPort.find(search: false)
        guard lookup.found == nil, lookup.turnedDownOn == nil else {
            return lookup
        }
        let connection = await Self.connection()
        guard connection != .mobileData else {
            return lookup
        }
        // A launch that then waits for Mobile Data to go off asks this again
        // and again (LCAppListView), and searching each time would hold it up
        // for longer than the switching takes.
        let interval: TimeInterval = connection == .wifiAndMobileData ? 120 : 0
        return FlekJITPort.Lookup(found: await FlekJITPort.search(atMostEvery: interval, willSearch: willSearch),
                                  turnedDownOn: nil)
    }

    /// Whether StikJIT's error says that this iPhone turned the session down
    /// as it began: did not take FlekDeck's pairing, or dropped the
    /// connection, which it does to every host once it has none paired. A new
    /// pairing file is what may help.
    /// - Parameter stage: How far StikJIT had come, in StikJITPreflight's
    ///   stages: the tunnel to the device is opened by stage 1, checking the
    ///   disk image. A connection dropped later is more likely the network's,
    ///   on the way to Apple's server for the disk image.
    static func isPairingRefused(_ error: String, stage: Int) -> Bool {
        // StikJIT's errors read as Rust prints them: the error's name, and
        // for a socket the system's message.
        let refusals = ["PairVerifyFailed", "Pair verify failed", "PairingRejected",
                        "Pairing data contained error response", "InvalidHostID"]
        if refusals.contains(where: { error.contains($0) }) {
            return true
        }
        return stage <= 1 && (error.contains("ConnectionReset") || error.contains("Connection reset by peer"))
    }

    /// Where StikJIT's error says the developer disk image could not be had:
    /// the copy it downloads once, from GitHub, or the signature Apple's
    /// server gives it for this iPhone as it is mounted. A network with no
    /// internet, or one that blocks the server, is what keeps either.
    /// StikJITHeadless/main.m reads a launch's error the same way.
    enum DiskImageTrouble {
        /// From github.com, where StikJIT downloads it.
        case download
        /// From gs.apple.com, which signs it.
        case signing
    }

    static func diskImageTrouble(in error: String) -> DiskImageTrouble? {
        // StikJIT's own words for its download (StikJITError.ddiDownload).
        if error.contains("Failed to download Developer Disk Image") {
            return .download
        }
        // Apple's server, which idevice asks over plain HTTP: a name that could
        // not be looked up (the device itself is reached by its address), a
        // request that failed or was sent elsewhere, as by a Wi-Fi's sign-in
        // page, or an answer that was not Apple's. Not where Apple answered
        // and declined: the error says why, and another network would not help.
        let signing = ["gs.apple.com", "TSS", "Tss", "REQUEST_STRING", "request string",
                       "lookup address", "nodename nor servname", "HTTP request failed", "redirect"]
        if !error.contains("non-success value"), signing.contains(where: { error.contains($0) }) {
            return .signing
        }
        return nil
    }

    /// What the device is connected through, which decides whether JIT can be
    /// started. iOS takes the connection built-in JIT makes through the VPN
    /// while the device is on Wi-Fi or on nothing at all, as in Airplane Mode
    /// or with Mobile Data switched off, and never while it is on mobile
    /// data, which it takes the VPN to be part of. And a VPN cannot start on
    /// nothing, though one that is on stays on. So away from Wi-Fi the order
    /// is: the VPN on, then Airplane Mode on or Mobile Data off. Found on a
    /// device with iOS 27, and what StikJIT's guide says of Airplane Mode.
    enum Connection {
        case wifi
        case mobileData
        /// On Wi-Fi with mobile data in use as well, which iOS does by itself
        /// where Wi-Fi is slow or unusable: Connectivity Assist, in the Wi-Fi
        /// settings (Wi-Fi Assist before, under Cellular). Seen in a user's
        /// report on iOS 27.2.1, where JIT timed out as it does over mobile
        /// data; that iOS counts the VPN as on mobile data then is inferred
        /// from that, not tested. So mobile data is taken for the reason last,
        /// once nothing else is found to be.
        case wifiAndMobileData
        /// No connection at all, as in Airplane Mode.
        case offline
    }

    /// Asked only to explain a device that does not answer through the VPN.
    /// Nil where it cannot be told.
    static func connection() async -> Connection? {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let answer = OneAnswer<Connection?> { connection in
                monitor.cancel()
                continuation.resume(returning: connection)
            }
            monitor.pathUpdateHandler = { path in
                // Both, where iOS helps Wi-Fi out with mobile data. Plain
                // Wi-Fi has come as Wi-Fi alone in users' reports, though not
                // known to be with Mobile Data switched on.
                let onWiFi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
                let onMobileData = path.usesInterfaceType(.cellular)
                if onWiFi && onMobileData {
                    answer.give(.wifiAndMobileData)
                } else if onWiFi {
                    answer.give(.wifi)
                } else if onMobileData {
                    answer.give(.mobileData)
                } else if path.status == .satisfied {
                    answer.give(nil)
                } else {
                    answer.give(.offline)
                }
            }
            let queue = DispatchQueue.global(qos: .userInitiated)
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.5) {
                answer.give(nil)
            }
        }
    }

    /// Passes on the first answer it is given and drops the rest: the
    /// connection and the timeout both give one.
    private final class OneAnswer<Answer>: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: ((Answer) -> Void)?

        init(_ handler: @escaping (Answer) -> Void) {
            self.handler = handler
        }

        func give(_ answer: Answer) {
            lock.lock()
            let handler = self.handler
            self.handler = nil
            lock.unlock()
            handler?(answer)
        }
    }
}

enum FlekJITSetup {
    /// JIT cannot be enabled as things stand, with what to tell the user.
    struct NotReady: LocalizedError {
        var title = "lc.flek.jit.notReady.title".loc
        let message: String
        /// What to say instead where the launch is kept and started once the
        /// connection has changed, which is then all that is missing. Nil
        /// where something else is.
        var messageWhileWaiting: String?
        /// The device is on mobile data with FlekDeck's own VPN on, so that
        /// Mobile Data off is all that is missing, which the FlekJIT shortcut
        /// can see to (FlekMobileDataShortcut).
        var isOverMobileData = false
        /// All that is missing is FlekDeck's VPN, which the warning can see
        /// to itself and then start the app; nil where it cannot.
        var vpnFix: VPNFix?
        var errorDescription: String? { message }

        enum VPNFix {
            /// It went away after JIT had started, and is added back, which
            /// iOS asks the user to allow.
            case addBack
            /// It did not come up when turned on, and is turned on again.
            case turnOnAgain
        }
    }

    /// Says when what the device is connected through has changed, for a
    /// launch that waits on it: asked for Wi-Fi or Airplane Mode, the user
    /// changes it in Control Center or in Settings, and the app is to start
    /// when they have.
    final class ConnectionWatch {
        private let monitor = NWPathMonitor()
        private let queue = DispatchQueue(label: "FlekJITSetup.ConnectionWatch")
        private var hasSeenFirst = false

        init(onChange: @escaping @MainActor () -> Void) {
            monitor.pathUpdateHandler = { [weak self] _ in
                guard let self else { return }
                // The first is the connection as it is, not a change of it.
                guard self.hasSeenFirst else {
                    self.hasSeenFirst = true
                    return
                }
                Task { @MainActor in onChange() }
            }
            monitor.start(queue: queue)
        }

        deinit {
            monitor.cancel()
        }
    }

    /// Where the setup stands, for showing it outside its own page.
    enum Standing: Equatable {
        case notStarted
        /// Some of its three steps are done, this many.
        case underWay(stepsDone: Int)
        case ready
        /// Set up, and Premium, which built-in JIT is used with, has ended.
        case needsPremium
        /// This copy cannot use built-in JIT, for the reason given.
        case unavailable(String)
        /// Another enabler is chosen, named here. Whether that one is ready
        /// cannot be told from FlekDeck.
        case external(String)
    }

    /// The steps counted here are the built-in section's first three; the
    /// fourth, choosing apps, is use rather than setup.
    @MainActor
    static var standing: Standing {
        let shared = LCUtils.appGroupUserDefault
        let enabler = JITEnablerType(rawValue: shared.integer(forKey: "LCJITEnablerType")) ?? .SideJITServer
        switch enabler {
        case .StikJITHeadless:
            break
        case .SideJITServer:
            // What an older copy starts on, with nothing filled in.
            let address = shared.string(forKey: "LCSideJITServerAddress") ?? ""
            let udid = shared.string(forKey: "LCDeviceUDID") ?? ""
            return address.isEmpty || udid.isEmpty ? .notStarted : .external(enabler.displayName)
        default:
            return .external(enabler.displayName)
        }
        // Another FlekDeck uses the primary one's setup, none of which it can
        // see, so it says nothing of it.
        guard DataManager.shared.model.multiLCStatus == 0 else {
            return .notStarted
        }
        if let blocker = FlekBuiltInJIT.blocker {
            return .unavailable(blocker)
        }
        let hasFile = FlekBuiltInJIT.hasPairingFile
        // As the VPN's model last found it, which it notes for guests.
        let hasVPN = shared.bool(forKey: "LCBuiltInVPNConfigured")
        guard hasFile || hasVPN else {
            return .notStarted
        }
        // Only of a setup there is: one never started is still the invitation
        // to start, and what that takes is said where it is started.
        if !FlekPremium.isActive {
            return .needsPremium
        }
        let steps = [
            hasFile,
            // Another app's VPN where FlekDeck has none, and not to be seen.
            hasVPN || !FlekLoopbackVPN.isAvailable,
            hasFile && UserDefaults.standard.double(forKey: "FlekJITReadyAt") > 0,
        ]
        let done = steps.filter { $0 }.count
        return done == steps.count ? .ready : .underWay(stepsDone: done)
    }

    /// Throws `NotReady` where starting an app with JIT would only fail.
    /// - Parameter app: The app about to be started, whose icon shows the
    ///   search for this iPhone's pairing service where it has moved off its
    ///   port: that takes more than ten seconds where nothing is found, with
    ///   nothing else on the screen meanwhile.
    @MainActor
    static func ensureReady(for app: LCAppModel? = nil) async throws {
        // Installed with TrollStore, an app has JIT from the start, and no
        // enabler is asked for it whatever is chosen here.
        if access("\(Bundle.main.bundlePath)/../_TrollStore", F_OK) == 0 {
            return
        }
        let defaults = LCUtils.appGroupUserDefault
        guard let enabler = JITEnablerType(rawValue: defaults.integer(forKey: "LCJITEnablerType")) else {
            return
        }
        switch enabler {
        case .StikJITHeadless:
            defer { app?.isLookingForJIT = false }
            try await ensureBuiltInReady {
                app?.isLookingForJIT = true
            }
        case .SideJITServer:
            // What a fresh install is set to, with nothing filled in.
            let address = defaults.string(forKey: "LCSideJITServerAddress") ?? ""
            let udid = defaults.string(forKey: "LCDeviceUDID") ?? ""
            if address.isEmpty || udid.isEmpty {
                throw NotReady(message: "lc.flek.jit.notReady.setUp".loc)
            }
        default:
            // Another app enables JIT, and whether it will cannot be told here.
            return
        }
    }

    /// - Parameter willSearch: Called on the main queue as a search for the
    ///   pairing service begins.
    @MainActor
    private static func ensureBuiltInReady(willSearch: @escaping () -> Void) async throws {
        if let blocker = FlekBuiltInJIT.blocker {
            throw NotReady(message: blocker)
        }
        // Ahead of the setup: without Premium there is none to send anyone to.
        try await ensurePremium()
        // Another FlekDeck uses the primary one's pairing file, which it
        // cannot see.
        if DataManager.shared.model.multiLCStatus == 0, !FlekBuiltInJIT.hasPairingFile {
            throw NotReady(message: "lc.flek.jit.notReady.setUp".loc)
        }
        // A first start with no network could only fail where it downloads
        // the developer disk image, whatever else is in place. Asked of the
        // FlekDeck that holds the setup only: another one has no disk image of
        // its own.
        if FlekBuiltInJIT.hasPairingFile, !FlekBuiltInJIT.hasDiskImage,
           await FlekBuiltInJIT.connection() == .offline {
            throw connectionNotReady("lc.flek.jit.notReady.noNetwork")
        }
        let vpn = FlekLoopbackVPN.shared
        if FlekLoopbackVPN.isAvailable {
            await vpn.refresh()
            if vpn.isConfigured {
                do {
                    try await vpn.connect()
                } catch {
                    // On no connection at all a VPN cannot start, and needs
                    // one for a moment.
                    if await FlekBuiltInJIT.connection() == .offline {
                        throw connectionNotReady("lc.flek.jit.notReady.offline")
                    }
                    // Tried a few times over already (FlekLoopbackVPN.connect),
                    // and the warning offers to try again rather than send the
                    // user to the switch on the JIT page, which does the same.
                    throw NotReady(message: "lc.flek.jit.notReady.vpn".loc, vpnFix: .turnOnAgain)
                }
                // With the VPN up the device still does not answer over mobile
                // data, and a launch would end in the helper's timeout, which
                // asks about the VPN. The VPN is left on, so that Airplane
                // Mode is all that is still needed. Anywhere else the service
                // may have moved off its port, and is looked for. On no network
                // one that still is not found leaves the launch nothing to start
                // JIT through, and a network is asked for; on Wi-Fi alone that
                // is left to the launch, as it was.
                let lookup = await FlekBuiltInJIT.findMovedService(willSearch: willSearch)
                if lookup.found == nil {
                    // As it is once the search is over, which takes a while:
                    // iOS starts and stops using mobile data beside Wi-Fi by
                    // itself.
                    let connection = await FlekBuiltInJIT.connection()
                    if connection == .mobileData {
                        var notReady = connectionNotReady("lc.flek.jit.notReady.mobileData")
                        notReady.isOverMobileData = true
                        throw notReady
                    }
                    // A service that turns every connection down has no host
                    // paired, FlekDeck included, and the launch would only end
                    // in a socket error.
                    if lookup.turnedDownOn != nil {
                        throw NotReady(message: "lc.flek.jit.notReady.pairingGone".loc)
                    }
                    // Found on no port, with mobile data in use beside Wi-Fi:
                    // the user is on Wi-Fi already, and only Mobile Data is to
                    // go off, which the FlekJIT shortcut does where it is set
                    // up.
                    if connection == .wifiAndMobileData {
                        var notReady = connectionNotReady("lc.flek.jit.notReady.wifiAndMobileData")
                        notReady.isOverMobileData = true
                        throw notReady
                    }
                    if connection == .offline {
                        throw connectionNotReady("lc.flek.jit.notReady.noNetwork")
                    }
                }
                return
            }
        }
        // No VPN of FlekDeck's own, which leaves LocalDevVPN.
        let lookup = await FlekBuiltInJIT.findMovedService(willSearch: willSearch)
        if lookup.found == nil {
            // Turned down: no host paired. Over mobile data the rest decides,
            // as JIT cannot start there whatever is paired.
            let connection = await FlekBuiltInJIT.connection()
            if lookup.turnedDownOn != nil, connection != .mobileData {
                throw NotReady(message: "lc.flek.jit.notReady.pairingGone".loc)
            }
            if FlekLoopbackVPN.isAvailable {
                // JIT has started before, and its VPN has gone since, deleted
                // in the Settings app or with its network settings reset. The
                // warning offers to add it back (LCAppListView) rather than
                // send the user through the setup again.
                if DataManager.shared.model.multiLCStatus == 0, FlekBuiltInJIT.hasPairingFile,
                   UserDefaults.standard.double(forKey: "FlekJITReadyAt") > 0 {
                    throw NotReady(message: "lc.flek.jit.notReady.vpnGone".loc, vpnFix: .addBack)
                }
                throw NotReady(message: "lc.flek.jit.notReady.setUp".loc)
            }
            // Whether LocalDevVPN is connected cannot be told, so over mobile
            // data both it and Airplane Mode are asked for, in their order.
            if connection == .mobileData {
                throw connectionNotReady("lc.flek.jit.notReady.mobileData.other")
            }
            // With Wi-Fi in use as well, only Mobile Data is to go off, unless
            // no VPN is up at all: then that is what is missing, as on Wi-Fi.
            if connection == .wifiAndMobileData, FlekJITPort.isRoutedThroughTunnel() {
                throw connectionNotReady("lc.flek.jit.notReady.wifiAndMobileData")
            }
            throw NotReady(message: "lc.flek.jit.notReady.vpn".loc)
        }
    }

    /// Not ready for what the device is connected through, which the user is
    /// about to change: said one way where they are to try again, and another
    /// where the app starts by itself once they have.
    private static func connectionNotReady(_ key: String) -> NotReady {
        NotReady(message: key.loc, messageWhileWaiting: "\(key).waiting".loc)
    }

    /// Built-in JIT is used with Premium only, at every launch and not just
    /// while it is being set up: Premium bought for a day would otherwise set
    /// up JIT for good.
    @MainActor
    private static func ensurePremium() async throws {
        // What a guest goes by where it starts without this having been asked.
        FlekPremium.publish()
        switch await FlekPremium.confirm() {
        case .active:
            FlekPremium.noteConfirmedForLaunch()
        case .inactive:
            throw NotReady(title: "lc.flek.jit.premium.title".loc, message: "lc.flek.jit.premium.needed".loc)
        case .unconfirmed:
            throw NotReady(title: "lc.flek.jit.premium.title".loc, message: "lc.flek.jit.premium.unconfirmed".loc)
        }
    }
}
