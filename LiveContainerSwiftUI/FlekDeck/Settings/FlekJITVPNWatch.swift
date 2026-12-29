//
//  FlekJITVPNWatch.swift
//  LiveContainerSwiftUI
//
//  Turns FlekDeck's VPN off once JIT is on, for apps in windows and for the
//  check on the JIT page.
//
//  The VPN is only gone through while JIT is being started: the helper
//  reaches the device's debug service through it, and once the debugger has
//  let go the app needs no connection. Left on, it stood in for the user's own
//  VPN, as iOS runs one at a time, and showed as connected however things
//  stood. So it is turned on for each start, as before, and off again after
//  one that put JIT on. An app in single mode sees to that itself
//  (LCWatchForJITHelperDone in LCBootstrap); an app in a window cannot, as
//  only FlekDeck can reach its VPN, so the helper tells FlekDeck instead
//  (StikJITHeadless posts "com.flekdeck.jit.on" ahead of "…over").
//
//  It is kept on while another start is under way, which would lose its
//  connection; after a start that failed, as the user is likely to try again,
//  perhaps in Airplane Mode, where a VPN cannot be turned on; and where the
//  device is on nothing at all, for the same reason.
//

import Darwin
import Foundation
import notify

@MainActor
final class FlekJITVPNWatch {
    static let shared = FlekJITVPNWatch()

    /// When each start under way began. One that never ends, with a helper
    /// that crashed, is let go of after a while.
    private var underWay: [Date] = []
    /// The helper said JIT came on, for the start whose "over" comes next.
    private var helperSucceeded = false
    private var isWatching = false

    private static let longestStart: TimeInterval = 180

    /// From the start of the app, so that no window's start goes unseen.
    func start() {
        guard !isWatching else { return }
        isWatching = true
        // Posted by AppSceneViewController as it turns the VPN on for a window.
        NotificationCenter.default.addObserver(forName: Notification.Name("LCBuiltInJITWindowStarting"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.began() }
        }
        var token: Int32 = 0
        notify_register_dispatch("com.flekdeck.jit.on", &token, .main) { [weak self] _ in
            Task { @MainActor in self?.helperSucceeded = true }
        }
        notify_register_dispatch("com.flekdeck.jit.over", &token, .main) { [weak self] _ in
            // Read at once: the shortcut forgets it as it switches Mobile Data
            // back on, half a second from now (FlekMobileDataShortcut).
            let mobileDataComesBack = LCUtils.appGroupUserDefault.double(forKey: "FlekJITMobileDataOff") > 0
            Task { @MainActor in
                // "on" is posted first, but delivered on its own.
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self else { return }
                let succeeded = self.helperSucceeded
                self.helperSucceeded = false
                self.ended(succeeded: succeeded, mobileDataComesBack: mobileDataComesBack)
            }
        }
    }

    /// A start is under way.
    func began() {
        underWay.append(Date())
    }

    /// A start is over; `succeeded` where JIT came on, or the check passed.
    /// - Parameter mobileDataComesBack: The FlekJIT shortcut switched Mobile
    ///   Data off for it, and is about to switch it back on: the device is on
    ///   nothing for a moment only.
    func ended(succeeded: Bool, mobileDataComesBack: Bool = false) {
        if !underWay.isEmpty {
            underWay.removeFirst()
        }
        underWay.removeAll { -$0.timeIntervalSinceNow > Self.longestStart }
        guard succeeded, underWay.isEmpty, FlekLoopbackVPN.isAvailable else {
            return
        }
        Task {
            if !mobileDataComesBack, await FlekBuiltInJIT.connection() == .offline {
                return
            }
            // Another start may have begun in the meantime.
            guard underWay.isEmpty else { return }
            let vpn = FlekLoopbackVPN.shared
            await vpn.refresh()
            vpn.disconnect()
        }
    }
}
