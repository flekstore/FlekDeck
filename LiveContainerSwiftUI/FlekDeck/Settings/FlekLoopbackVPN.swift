//
//  FlekLoopbackVPN.swift
//  LiveContainerSwiftUI
//
//  The app's side of FlekDeck's own VPN, the one built-in JIT connects through;
//  LoopbackTunnelProvider says what the VPN does and why JIT needs it. Here are
//  the configuration iOS asks the user to allow, and turning the VPN on and off
//  from Settings.
//
//  A guest's launch turns it on without any of this, through
//  LCSharedUtils.startBuiltInVPN, which goes by the flag kept here.
//

@preconcurrency import NetworkExtension

/// What an executable of this app was last signed with.
enum FlekSignature {
    /// Nil where the signature could not be read, which rules nothing out: a
    /// Simulator build keeps its entitlements elsewhere.
    static func entitlements(ofExecutableAt path: String) -> [String: Any]? {
        guard let xml = getExecutableEntitlementXML(path) else {
            return nil
        }
        return try? PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil) as? [String: Any]
    }
}

@MainActor
final class FlekLoopbackVPN: ObservableObject {
    static let shared = FlekLoopbackVPN()

    /// Whether this copy of FlekDeck can provide the VPN at all. It takes the
    /// extension, which some installers leave out, and the Network Extensions
    /// entitlement on both the app and the extension, which is up to whatever
    /// signed this copy. Read once: none of it changes while the app runs.
    static let isAvailable: Bool = {
#if targetEnvironment(simulator)
        return false
#else
        guard let tunnel = extensionBundle?.executablePath, let app = Bundle.main.executablePath else {
            return false
        }
        return [app, tunnel].allSatisfy { executable in
            guard let entitlements = FlekSignature.entitlements(ofExecutableAt: executable) else {
                return true
            }
            let providers = entitlements["com.apple.developer.networking.networkextension"] as? [String]
            return providers?.contains("packet-tunnel-provider") == true
        }
#endif
    }()

    /// Read from the bundle: a re-signed copy has its own bundle IDs.
    private static var extensionBundle: Bundle? {
        Bundle.main.builtInPlugInsURL.flatMap { Bundle(url: $0.appendingPathComponent("LoopbackVPN.appex")) }
    }

    /// Whether the user has allowed the VPN configuration.
    @Published private(set) var isConfigured = false
    @Published private(set) var status = NEVPNStatus.invalid

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    /// On, or on its way there.
    var isOn: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    /// Finds the configuration again: it is kept by iOS, not by the app.
    func refresh() async {
        // A read that failed says nothing of whether there is one, and what
        // was known is kept. Taken for none, it would have a launch ask for
        // the setup again, and a guest's launch leave the VPN off.
        guard let managers = try? await NETunnelProviderManager.loadAllFromPreferences() else {
            return
        }
        // An app is only ever given its own configurations, and FlekDeck has
        // the one.
        adopt(managers.first)
    }

    /// Adds the configuration, which is when iOS asks the user to allow it.
    func setUp() async throws {
        guard let provider = Self.extensionBundle?.bundleIdentifier else {
            throw "lc.flek.jit.vpn.didNotStart".loc
        }
        let manager = try await NETunnelProviderManager.loadAllFromPreferences().first ?? NETunnelProviderManager()
        let tunnel = NETunnelProviderProtocol()
        tunnel.providerBundleIdentifier = provider
        // Shown in Settings where another VPN names its server.
        tunnel.serverAddress = "lc.flek.jit.vpn.server".loc
        manager.protocolConfiguration = tunnel
        // The name it goes by in the Settings app, among other apps' VPNs.
        manager.localizedDescription = "FlekDeck"
        manager.isEnabled = true
        try await manager.saveToPreferences()
        // What was saved cannot be started until it has been read back.
        try await manager.loadFromPreferences()
        adopt(manager)
    }

    /// Turns the VPN on and returns once it is up.
    ///
    /// A start that comes to nothing is made again, from the configuration as
    /// iOS has it by then, up to three times in twelve seconds. With one start
    /// only, a launch whose start did not come up said the VPN was not
    /// connected, and the user had to turn it on on the JIT page, where it
    /// then came up. Not on no network at all, where no start can come up and
    /// the launch says so at once.
    func connect() async throws {
        let deadline = Date().addingTimeInterval(12)
        var tries = 0
        while true {
            tries += 1
            do {
                try await startTunnel(waitingUntil: min(deadline, Date().addingTimeInterval(5)))
                return
            } catch {
                // The next one is given two seconds at least.
                guard tries < 3, deadline.timeIntervalSinceNow > 3,
                      await FlekBuiltInJIT.connection() != .offline else {
                    throw error
                }
            }
            // A moment for whatever stopped that start to clear.
            try await Task.sleep(nanoseconds: 1_000_000_000)
            await refresh()
        }
    }

    /// One start: returns once the VPN is up, and throws where iOS refused
    /// it, it came to nothing, or it is not up by `deadline`.
    private func startTunnel(waitingUntil deadline: Date) async throws {
        guard let manager else {
            throw "lc.flek.jit.vpn.didNotStart".loc
        }
        if !manager.isEnabled {
            // Another VPN has been chosen in Settings since, and iOS only
            // starts the chosen one.
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        let connection = manager.connection
        // A stop still under way, such as the one after the last launch's JIT
        // came on, is let finish first, as a start asked for meanwhile may be
        // dropped.
        while connection.status == .disconnecting, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        // One on its way, from an earlier try, may yet come up.
        if ![.connected, .connecting, .reasserting].contains(connection.status) {
            try connection.startVPNTunnel()
        }
        // It is up within a second as a rule.
        var hasBeenConnecting = false
        while Date() < deadline {
            let current = connection.status
            if current == .connected {
                break
            }
            if current == .connecting || current == .reasserting {
                hasBeenConnecting = true
            } else if hasBeenConnecting {
                // Back down: this start has failed, and waiting on it would
                // not bring it up.
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        status = connection.status
        guard status == .connected else {
            throw "lc.flek.jit.vpn.didNotStart".loc
        }
    }

    func disconnect() {
        manager?.connection.stopVPNTunnel()
    }

    func remove() async throws {
        try await manager?.removeFromPreferences()
        adopt(nil)
    }

    private func adopt(_ manager: NETunnelProviderManager?) {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
        statusObserver = nil
        self.manager = manager
        isConfigured = manager != nil
        status = manager?.connection.status ?? .invalid
        // What a guest's launch goes by when it turns the VPN on.
        LCUtils.appGroupUserDefault.set(isConfigured, forKey: "LCBuiltInVPNConfigured")
        guard let manager else {
            return
        }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: manager.connection, queue: .main
        ) { [weak self] notification in
            guard let status = (notification.object as? NEVPNConnection)?.status else {
                return
            }
            Task { @MainActor in
                self?.status = status
            }
        }
    }
}
