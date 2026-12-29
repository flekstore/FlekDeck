//
//  TabView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import ObjectiveC

struct LCTabView: View {
    @State var errorShow = false
    @State var crashReportShow = false
    @State var errorInfo = ""
    @AppStorage("LCBetaBannerOverride", store: LCUtils.appGroupUserDefault) private var betaBannerOverride: Int = 0
    
    @State var previousSelectedTab : LCTabIdentifier = .apps
    @State private var isBlocked = false
    @State private var hasCheckedBlockedStatus = false
    @State private var didFailBlockedStatusCheck = false
    @State private var didRunPostGateStartup = false
    @State private var isVerifyingAccess = false
    @State private var accessVerificationFailureMessage = "lc.flek.access.checkConnection".loc
    @State private var blockedReason = "lc.flek.access.unavailable".loc
    @State private var blockedMessage = "lc.flek.access.limited".loc
    @AppStorage("FSEncryptedUDID") private var encryptedUDID: String = ""
    /// The language screen of a new FlekDeck, in front of everything else
    /// until a language is picked. Asked before `.task` below marks FlekDeck as
    /// set up (FlekLanguageWelcomeView.swift).
    @State private var showsLanguageWelcome = FlekLanguageWelcome.isDue()

    @EnvironmentObject var sharedModel : SharedModel
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @State var shouldToggleMainWindowOpen = false
    @Environment(\.scenePhase) var scenePhase

    
    @StateObject var searchContextAppList = SearchContext()
    @StateObject var searchContextSource = SearchContext()
    
    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    
    var body: some View {
        Group {
            if showsLanguageWelcome {
                // The home screen is drawn only after it, so that it is drawn
                // in the language picked.
                FlekLanguageWelcomeView {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        showsLanguageWelcome = false
                    }
                }
                .transition(.opacity)
            } else if !hasCheckedBlockedStatus {
                ZStack {
                    Color.black.ignoresSafeArea()
                    ProgressView()
                        .tint(.white)
                }
            } else if didFailBlockedStatusCheck {
                AccessVerificationFailedView(message: accessVerificationFailureMessage) {
                    Task {
                        await verifyAccess(forceNetworkCheck: true)
                    }
                }
            } else if isBlocked {
                AccessBlockedView(reason: blockedReason, message: blockedMessage)
            } else {
                // FlekDeck: the springboard home screen replaces the old tab bar.
                // Settings and the Installer are now opened as full-screen pages from
                // the home screen instead of being separate tabs.
                LCAppListView(searchContext: searchContextAppList)
            }
        }
        .modifier(DeferBottomHomeGestureModifier())
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc) {}
            Button("lc.common.copy".loc) { copyError() }
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $crashReportShow) {
            NavigationView {
                ScrollView {
                    Text(errorInfo)
                        .font(.system(size: 12).monospaced())
                        .fixedSize(horizontal: false, vertical: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if #available(iOS 16.0, *) {
                            if let log = UserDefaults.lcShared().url(forKey: "LC32BitTranslationLayerLogFile") {
                                ShareLink(item: log)
                            } else {
                                ShareLink(item: errorInfo)
                            }
                        } else {
                            Button("lc.common.copy".loc) {
                                copyError()
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.ok".loc, action: {
                            crashReportShow = false
                        })
                    }
                }
                .navigationTitle("lc.common.error".loc)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task {
            // Before the line below marks FlekDeck as set up, which would
            // make a first install look like an update.
            FlekWhatsNew.shared.noteStart()
            setupInitialRepositoriesIfNeeded()
            Task { await MultiRepoSearchModel.prefetchAllRepos() }
            Task { await FlekUDIDProfile.collectUDID() }
            // Installed afresh: the device again, by the ID the keychain kept.
            Task { await FlekUDIDProfile.restoreDevice() }
            Task { await FlekPremium.confirmPendingPurchase() }
            // Mobile Data that the FlekJIT shortcut switched off for a launch
            // which never got as far as switching it back on.
            FlekMobileDataShortcut.shared.turnMobileDataBackOn()
            // The VPN goes off once JIT is on for an app in a window.
            FlekJITVPNWatch.shared.start()
            // Newer releases of the apps FlekSt0re installed, and of FlekDeck
            // where it is from there too, at most daily.
            FlekAppUpdates.shared.checkIfDue()
            FlekSelfUpdate.shared.checkIfDue()
            await verifyAccess()
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                if shouldToggleMainWindowOpen {
                    DataManager.shared.model.mainWindowOpened = false
                }
            }
        }
        .onChange(of: sharedModel.selectedTab) { newValue in
            if newValue != LCTabIdentifier.search {
                previousSelectedTab = newValue
            }
        }
        .onChange(of: betaBannerOverride) { _ in
            updateBetaOverlay()
        }
        .onChange(of: scenePhase) { newPhase in
            // `.task` fires once per process, so without this an app the user
            // never swipes away would be checked exactly once and never again:
            // a ban issued afterwards would not land until iOS happened to
            // terminate it. The 24h freshness test inside keeps this to at most
            // one request per day — every other foreground is served by cache
            // and makes no network call at all.
            guard newPhase == .active else {
                return
            }
            Task {
                await verifyAccess()
            }
            // The UDID profile is installed in Settings, with FlekDeck in the
            // background: back here is when to ask what it reported.
            Task {
                await FlekUDIDProfile.collectUDID()
            }
            // Premium paid for and not shown yet, from a checkout left for
            // another app, say.
            Task {
                await FlekPremium.confirmPendingPurchase()
            }
            // Like the access check, at most once a day: every other return
            // to the app asks nothing.
            FlekAppUpdates.shared.checkIfDue()
            FlekSelfUpdate.shared.checkIfDue()
        }
        .onOpenURL { url in
            dispatchURL(url: url)
        }
        .onChange(of: sharedModel.pendingOpenURL) { _ in
            processPendingURLIfNeeded()
        }
    }
    
    func dispatchURL(url: URL) {
        // The FlekJIT shortcut's way back, which is not a link to act on.
        if FlekMobileDataShortcut.shared.handle(url) {
            return
        }
        if isBlocked || didFailBlockedStatusCheck || !hasCheckedBlockedStatus {
            sharedModel.pendingOpenURL = url
            return
        }
        repeat {
            if url.isFileURL {
                sharedModel.selectedTab = .apps
                break
            }
            if url.scheme?.lowercased() == "sidestore" {
                sharedModel.selectedTab = .apps
                break
            }
            
            guard let host = url.host?.lowercased() else {
                return
            }
            
            switch host {
            case "livecontainer-launch", "install", "open-web-page", "open-url":
                sharedModel.selectedTab = .apps
            case "certificate":
                sharedModel.selectedTab = .settings
            case "udid", "device-registered":
                // The UDID profile's way back: the server that took the device's
                // answer redirects here, and the device is asked for. FlekSt0re's
                // sends device-registered.
                Task { await FlekUDIDProfile.handleReturn(from: url) }
                return
            case "premium":
                // The checkout's way back, paid for or cancelled.
                FlekPremium.handleCheckoutReturn(from: url)
                return
            case "source":
                sharedModel.selectedTab = .sources
            default:
                return
            }
            
        } while(false)
        
        sharedModel.deepLink = url
    }

    /// Takes whatever URL is waiting, if this window is in a state to act on it.
    /// Every window runs this, and the first one through clears the URL, so a
    /// window that is about to be closed as a duplicate can park a document and
    /// have the window that stays open install it.
    func processPendingURLIfNeeded() {
        guard hasCheckedBlockedStatus, !isBlocked, !didFailBlockedStatusCheck,
              let url = sharedModel.pendingOpenURL else {
            return
        }
        sharedModel.pendingOpenURL = nil
        dispatchURL(url: url)
    }
    
    // MARK: - Existing helper functions
    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }
    
    func checkLastLaunchError() {
        var errorStr = UserDefaults.standard.string(forKey: "error")
        if errorStr == nil && UserDefaults.standard.bool(forKey: "SigningInProgress") {
            errorStr = "lc.signer.crashDuringSignErr".loc
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }
        guard let errorStr else { return }
        UserDefaults.standard.removeObject(forKey: "error")
        errorInfo = errorStr
        crashReportShow = true
    }
    
    func copyError() { UIPasteboard.general.string = errorInfo }
    
    
    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if DataManager.shared.model.multiLCStatus != 2 {
                return
            }
            
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
            return
        }
        
        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }
        
        if DataManager.shared.model.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }
    
    func checkAndSaveBundleId() {
        if DataManager.shared.model.multiLCStatus == 2 {
            let scheme = UserDefaults.lcAppUrlScheme() ?? ""
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }
        
        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }
        
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil), let appIdentifier = value.takeRetainedValue() as? String else {
            errorInfo = "lc.flek.error.noAppIdentifier".loc
            errorShow = true
            return
        }
        
        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }
        
        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }
        
        if(bundleId != correctBundleId) {
            errorInfo = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
            //errorShow = true
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }
    
    func checkGetTaskAllow() {
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil), (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            errorInfo = "lc.settings.notDevCert".loc
            errorShow = true
            return
        }
    }
    
    /// Set on FlekDeck's first start, by every version: FlekWhatsNew reads it
    /// to tell an update from a first install.
    static let didSetupRepositoriesKey = "DidSetupDefaultRepositories"

    private func setupInitialRepositoriesIfNeeded() {
        let didSetupKey = Self.didSetupRepositoriesKey

        guard !UserDefaults.standard.bool(forKey: didSetupKey) else {
            return
        }
        
        let defaultApps: [AppRepository] = [
            AppRepository(
                name: "FlekSt0re Lib",
                iconUrl: "https://flekstore.com/pro_app/icons/apple-touch-icon.png",
                sourceURL: "Default app catalog",
                isSelected: true
            ),
            AppRepository(
                name: "Nabzclan - App Store",
                iconUrl: "https://cdn.nabzclan.vip/popupv3/imgs/logo-tras.png",
                sourceURL: "https://appstore.nabzclan.vip/repos/altstore.php",
                isSelected: false
            ),
            AppRepository(
                name: "AppTesters IPA Repo",
                iconUrl: "https://apptesters.org/apptesters-512x512.png",
                sourceURL: "https://repository.apptesters.org/",
                isSelected: false
            ),
            AppRepository(
                name: "Quantum Source",
                iconUrl: "https://quarksources.github.io/assets/ElementQ-Circled.png",
                sourceURL: "https://quarksources.github.io/dist/quantumsource.min.json",
                isSelected: false
            )
        ]
        
        if let data = try? JSONEncoder().encode(defaultApps) {
            UserDefaults.standard.set(data, forKey: "savedRepositories")
        }
        UserDefaults.standard.set(true, forKey: didSetupKey)
        
    }
    /// Single entry point for the access gate.
    ///
    /// The re-entrancy guard matters because the launch check and the first
    /// `.inactive` -> `.active` transition both land at cold start, and without
    /// it they would run two overlapping checks. Setting the flag before the
    /// first `await` is what makes the guard reliable.
    @MainActor
    private func verifyAccess(forceNetworkCheck: Bool = false) async {
        guard !isVerifyingAccess else {
            return
        }
        isVerifyingAccess = true
        await refreshBlockedStatus(forceNetworkCheck: forceNetworkCheck)
        runPostGateStartupIfNeeded()
        isVerifyingAccess = false
    }

    private func refreshBlockedStatus(forceNetworkCheck: Bool = false) async {
        #if targetEnvironment(simulator)
        await MainActor.run {
            isBlocked = false
            didFailBlockedStatusCheck = false
            hasCheckedBlockedStatus = true
        }
        return
        #endif

        // Without a FlekSt0re device ID there is nothing to ask the server about:
        // the build was not signed by FlekSt0re for this device. It opens as it
        // is, and General can only offer Premium, which is looked up by one.
        guard let resolvedEncryptedUDID = resolveEncryptedUDID() else {
            await MainActor.run {
                applyAccessGranted()
            }
            return
        }

        let cached = AccessVerdictStore.load(for: resolvedEncryptedUDID)

        // A ban is sticky: it applies with no network at all, so switching the
        // device offline is not a way around it. The background refresh below is
        // what lets a lifted ban clear.
        if let cached, cached.isBanned {
            await MainActor.run {
                applyBan(reason: cached.banReason, message: cached.banMessage)
            }
            refreshVerdictInBackground(for: resolvedEncryptedUDID)
            return
        }

        // A clean verdict opens the app immediately. Inside the refresh interval
        // the server is not contacted at all; past it we re-check, but in the
        // background, so a plane or a dead zone never keeps a user out of apps
        // they have already installed.
        if let cached, !forceNetworkCheck, cached.isWithinGraceWindow() {
            await MainActor.run {
                applyAccessGranted()
            }
            if !cached.isFresh() {
                refreshVerdictInBackground(for: resolvedEncryptedUDID)
            }
            return
        }

        // No usable verdict: a first launch, a new device, or a verdict older
        // than the grace window. Nothing opens until the server answers.
        switch await AccessVerificationService.fetchStatus(encryptedUDID: resolvedEncryptedUDID) {
        case .answered(let response):
            AccessVerdictStore.save(response, for: resolvedEncryptedUDID)
            FlekPremium.keep(response)
            await MainActor.run {
                if response.isBanned {
                    applyBan(reason: response.banReason, message: response.message)
                } else {
                    applyAccessGranted()
                }
            }
        case .unreachable:
            await MainActor.run {
                applyVerificationFailure("lc.flek.access.checkConnection".loc)
            }
        case .serviceError:
            await MainActor.run {
                applyVerificationFailure("lc.flek.access.serviceUnavailable".loc)
            }
        }
    }

    /// Re-checks the verdict without blocking the UI. Access has already been
    /// decided by this point, so a failed check changes nothing — only a
    /// definite answer from the server does.
    private func refreshVerdictInBackground(for encryptedUDID: String) {
        Task {
            guard case .answered(let response) = await AccessVerificationService.fetchStatus(
                encryptedUDID: encryptedUDID
            ) else {
                return
            }
            AccessVerdictStore.save(response, for: encryptedUDID)
            FlekPremium.keep(response)

            await MainActor.run {
                if response.isBanned {
                    applyBan(reason: response.banReason, message: response.message)
                } else {
                    applyAccessGranted()
                    runPostGateStartupIfNeeded()
                }
            }
        }
    }

    @MainActor
    private func applyBan(reason: String?, message: String?) {
        isBlocked = true
        blockedReason = formatBanReason(reason)
        blockedMessage = formatBanMessage(message)
        didFailBlockedStatusCheck = false
        hasCheckedBlockedStatus = true
    }

    @MainActor
    private func applyAccessGranted() {
        isBlocked = false
        didFailBlockedStatusCheck = false
        accessVerificationFailureMessage = "lc.flek.access.checkConnection".loc
        hasCheckedBlockedStatus = true
    }

    @MainActor
    private func applyVerificationFailure(_ message: String) {
        accessVerificationFailureMessage = message
        didFailBlockedStatusCheck = true
        hasCheckedBlockedStatus = true
    }

    /// One-time startup work that must not run until access is settled. It is
    /// idempotent because a lifted ban can open the app after the initial pass
    /// has already returned.
    @MainActor
    private func runPostGateStartupIfNeeded() {
        guard hasCheckedBlockedStatus, !isBlocked, !didFailBlockedStatusCheck, !didRunPostGateStartup else {
            return
        }
        didRunPostGateStartup = true

        sharedModel.selectedTab = .apps
        closeDuplicatedWindow()
        checkLastLaunchError()
        checkTeamId()
        checkAndSaveBundleId()
        checkGetTaskAllow()
        checkPrivateContainerBookmark()
        updateBetaOverlay()
        processPendingURLIfNeeded()
    }

    private func resolveEncryptedUDID() -> String? {
        let stored = encryptedUDID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty {
            return stored
        }

        if let bundleValue = Bundle.main.infoDictionary?["encryptedUdid"] as? String {
            let trimmed = bundleValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                encryptedUDID = trimmed
                return trimmed
            }
        }

        return nil
    }

    private func formatBanReason(_ rawReason: String?) -> String {
        let trimmed = rawReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "lc.flek.access.unavailable".loc }

        return trimmed.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func formatBanMessage(_ rawMessage: String?) -> String {
        let trimmed = rawMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "lc.flek.access.limited".loc }

        return trimmed
    }

    private func updateBetaOverlay() {
        if let scene = sceneDelegate.window?.windowScene {
            if BetaOverlayManager.isEnabled(override: betaBannerOverride) {
                BetaOverlayManager.shared.show(on: scene)
            } else {
                BetaOverlayManager.shared.hide()
            }
        }
    }

    func checkPrivateContainerBookmark() {
        if sharedModel.multiLCStatus == 2 {
            return
        }
        if LCUtils.appGroupUserDefault.object(forKey: "LCLaunchExtensionPrivateDocBookmark") != nil {
            return
        }
        
        guard let bookmark = LCUtils.bookmark(for: LCPath.docPath) else {
            errorInfo = "lc.flek.error.documentsBookmark".loc
            errorShow = true
            return
        }
        LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionPrivateDocBookmark")
    }
}
private struct AccessVerificationFailedView: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(.yellow)

                Text("lc.flek.access.verifyFailed".loc)
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(.body)
                    .foregroundStyle(Color.white.opacity(0.85))
                    .multilineTextAlignment(.center)

                Button(action: onRetry) {
                    Text("lc.flek.access.retry".loc)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .padding(.top, 8)
            }
            .padding(24)
            .frame(maxWidth: 420)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.white.opacity(0.10))
            )
            .padding(.horizontal, 24)
        }
    }
}

/// Requires a double-swipe to trigger the bottom system edge gesture
/// (swipe-up-to-home), preventing accidental exits.
///
/// The home indicator is intentionally left VISIBLE. iOS treats hiding the
/// indicator and deferring the home gesture as mutually exclusive: the deferral
/// works by revealing the indicator on the first swipe and only performing the
/// gesture on the second, so if the indicator is already hidden a single swipe
/// exits and the deferral has no effect. Showing the indicator is therefore a
/// hard requirement for the two-swipe behaviour — do not re-add
/// `.persistentSystemOverlays(.hidden)` here.
private struct DeferBottomHomeGestureModifier: ViewModifier {
    // Erased to AnyView: `defersSystemGestures` is iOS 16+, and an opaque return
    // type would bake its modifier type into Body. The runtime resolves Body
    // before the availability check ever runs, so iOS 15 would trap here.
    func body(content: Content) -> AnyView {
        if #available(iOS 16.0, *) {
            return AnyView(
                content
                    .defersSystemGestures(on: .bottom)
                    // SwiftUI's `.defersSystemGestures(on:)` frequently fails to
                    // propagate `preferredScreenEdgesDeferringSystemGestures` to the
                    // window's view controllers, so also install it directly on the
                    // hosting controller at runtime as a reliable backstop.
                    .background(BottomEdgeGestureDeferralInstaller())
            )
        }
        return AnyView(content)
    }
}

/// Zero-size helper that, once attached to a window, forces iOS to defer the
/// bottom screen-edge system gesture (swipe-up-to-home) by installing
/// `preferredScreenEdgesDeferringSystemGestures` directly on SwiftUI's
/// UIHostingController base class. This is the reliable path when the SwiftUI
/// `.defersSystemGestures` modifier is ignored.
///
/// Caveat: this preference is advisory. iOS still overrides it whenever it
/// decides the user clearly intends to go home, so a firm, deliberate swipe may
/// still leave in a single gesture on some devices / iOS versions — Apple
/// intentionally protects the home gesture and this cannot be fully defeated.
private struct BottomEdgeGestureDeferralInstaller: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = InstallerView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}

    private final class InstallerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let root = window?.rootViewController else { return }
            ScreenEdgeGestureDeferrer.install(fromRoot: root)
        }
    }
}

/// Runtime swizzler that makes every SwiftUI `UIHostingController` report the
/// bottom edge as deferring system gestures.
private enum ScreenEdgeGestureDeferrer {
    /// Hosting classes already swizzled, so repeated installs are no-ops.
    private static var swizzledClasses = Set<ObjectIdentifier>()

    static func install(fromRoot root: UIViewController) {
        let base = hostingControllerBaseClass(of: root) ?? object_getClass(root)
        swizzle(hostingBase: base)
        refresh(from: root)
    }

    /// Walks up the class hierarchy of `vc` and returns the highest-level class
    /// whose name identifies it as a SwiftUI `UIHostingController` — the base
    /// that every specialised `UIHostingController<Content>` inherits from, so
    /// swizzling it covers the root screen and every full-screen cover alike.
    private static func hostingControllerBaseClass(of vc: UIViewController) -> AnyClass? {
        var result: AnyClass? = nil
        var cls: AnyClass? = object_getClass(vc)
        while let c = cls {
            if String(cString: class_getName(c)).contains("UIHostingController") {
                result = c
            }
            cls = class_getSuperclass(c)
        }
        return result
    }

    private static func swizzle(hostingBase cls: AnyClass?) {
        guard let cls else { return }
        let id = ObjectIdentifier(cls)
        guard !swizzledClasses.contains(id) else { return }
        swizzledClasses.insert(id)

        // preferredScreenEdgesDeferringSystemGestures → previous value ∪ .bottom
        let preferredSel = #selector(getter: UIViewController.preferredScreenEdgesDeferringSystemGestures)
        if let method = class_getInstanceMethod(cls, preferredSel) {
            let previousIMP = method_getImplementation(method)
            let typeEnc = method_getTypeEncoding(method)
            let block: @convention(block) (UIViewController) -> UIRectEdge = { obj in
                typealias Getter = @convention(c) (UIViewController, Selector) -> UIRectEdge
                let previous = unsafeBitCast(previousIMP, to: Getter.self)(obj, preferredSel)
                return previous.union(.bottom)
            }
            class_replaceMethod(cls, preferredSel, imp_implementationWithBlock(block), typeEnc)
        }

        // childForScreenEdgesDeferringSystemGestures → nil, so the system reads
        // each hosting controller's own (now-deferred) preference instead of
        // forwarding to a child SwiftUI never wired up. This is a distinct path
        // from the home-indicator-hidden forwarding, which is left untouched.
        let childSel = #selector(getter: UIViewController.childForScreenEdgesDeferringSystemGestures)
        if let method = class_getInstanceMethod(cls, childSel) {
            let typeEnc = method_getTypeEncoding(method)
            let block: @convention(block) (UIViewController) -> UIViewController? = { _ in nil }
            class_replaceMethod(cls, childSel, imp_implementationWithBlock(block), typeEnc)
        }
    }

    /// Asks the current controller stack to re-query the now-swizzled prefs.
    private static func refresh(from root: UIViewController) {
        var vc: UIViewController? = root
        while let current = vc {
            current.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            vc = current.presentedViewController
        }
    }
}
