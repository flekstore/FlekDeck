//
//  FlekAppDetailSheet.swift
//  LiveContainerSwiftUI
//
//  The app page behind an installer row: icon, developer, install button, the
//  app's setup warning, stat chips (version / size / updated / downloads),
//  screenshots and the full description.
//
//  On FlekSt0re's apps a version menu sits beside the install button, and
//  Install gets the one chosen: older versions are a Premium feature, asked
//  about as Install is tapped (FlekAppVersions). Only in a build that knows
//  the server keeping them (FlekDevServers). The menu is there from the
//  page's first frame, on Latest, and the older versions are filled in as the
//  page's own request answers: nothing is asked for ahead of the page. Over
//  an app installed in several copies, Install asks which one it replaces.
//
//  FlekDeck's own page installs nothing, as FlekDeck isn't to be installed
//  inside itself: its button shows the update, where there is one.
//
//  The header is drawn from the `FSAppModel` the row already holds, so it is on
//  screen the instant the sheet opens; everything below it comes from
//  `GET /app/{app_id}` and fades in when it lands. That endpoint is FlekSt0re's
//  own — a custom repo's `app_id` is only its index in that repo's catalog, so
//  for those the page is built from the row alone. It carries what the repo's
//  catalog said (`FSAppModel`'s custom-repo fields), which for the better-filled
//  repos is most of the same page: developer, size, release date, screenshots.
//

import SwiftUI
import Kingfisher

// MARK: - Loader

@MainActor
final class FlekAppDetailModel: ObservableObject {
    @Published private(set) var detail: FSAppDetail?
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    /// The description, parsed once on arrival. Re-parsing it in `body` would
    /// run a regex over several KB of markup on every redraw.
    @Published private(set) var descriptionBlocks: [FSDescriptionBlock] = []

    private var loadedID: Int?

    func load(appID: Int) async {
        // The sheet's `task` re-runs on re-entry; don't re-fetch what we have.
        guard loadedID != appID else { return }
        isLoading = true
        failed = false
        defer { isLoading = false }

        guard let url = URL(string: "\(FlekStoreAPI.base)/app/\(appID)") else {
            failed = true
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(FSAppDetail.self, from: data)
            guard !Task.isCancelled else { return }
            detail = decoded
            descriptionBlocks = FSDescriptionParser.blocks(from: decoded.description ?? "")
            loadedID = appID
        } catch {
            guard !Task.isCancelled else { return }
            failed = true
        }
    }

    func retry(appID: Int) async {
        loadedID = nil
        await load(appID: appID)
    }

    /// The older versions FlekSt0re keeps of the app, newest first, for the
    /// version menu, which is on the page before them: nil until they have
    /// come, empty where it keeps none.
    @Published private(set) var versions: [FSAppVersion]?
    /// No list came: the menu offers to ask again.
    @Published private(set) var versionsFailed = false
    private var versionsLoadedID: Int?

    func loadVersions(appID: Int) async {
        guard versionsLoadedID != appID else { return }
        versionsFailed = false
        let list = await FlekAppVersions.versions(appID: appID)
        guard !Task.isCancelled else { return }
        guard let list else {
            versionsFailed = true
            return
        }
        versions = list
        versionsLoadedID = appID
    }

    /// Custom repos have no detail page, so their listing description is used
    /// instead. It goes through the same parser, which leaves plain text alone
    /// but still copes with a repo that puts markup in the field.
    func useListingDescription(_ text: String) {
        guard descriptionBlocks.isEmpty else { return }
        descriptionBlocks = FSDescriptionParser.blocks(from: text)
    }

    /// Aspect (w/h) the screenshot row is laid out at, resolved from the first
    /// shot *before* the row is shown. Nil while it is still being worked out.
    @Published private(set) var galleryAspect: CGFloat?

    /// Assumed when the first screenshot can't be measured — a portrait phone.
    static let fallbackAspect: CGFloat = 0.46

    /// Measures the first screenshot so the row can be laid out at its final
    /// height immediately.
    ///
    /// The row can't just adopt each image's aspect as it decodes: with five
    /// shots that resizes the gallery up to five times, and again later when a
    /// shot the user scrolls to finally loads. Settling it once, off-screen,
    /// makes it a single layout instead of a staircase — and because the probe
    /// warms Kingfisher's cache, the first shot paints the moment it appears.
    func loadGalleryAspect(photos: [String]) async {
        guard galleryAspect == nil else { return }
        guard let first = photos.first, let url = URL(string: first) else {
            galleryAspect = Self.fallbackAspect
            return
        }
        let size = await Self.imageSize(url: url)
        guard !Task.isCancelled else { return }
        if let size, size.width > 0, size.height > 0 {
            galleryAspect = size.width / size.height
        } else {
            galleryAspect = Self.fallbackAspect
        }
    }

    private static func imageSize(url: URL) async -> CGSize? {
        await withCheckedContinuation { continuation in
            // Memory only, to match how the gallery and the viewer load these —
            // otherwise measuring the first shot would be the one thing that
            // writes a screenshot to disk. Decoded here too, and at the same
            // size, as the gallery's are, since the gallery then shows this copy.
            let decoding = FlekImageMemory.screenshotDecoding(height: FlekAppDetailSheet.maxScreenshotHeight)
            let options: KingfisherOptionsInfo = [.cacheMemoryOnly, .backgroundDecode,
                                                  .processor(decoding.processor), .scaleFactor(decoding.scale)]
            KingfisherManager.shared.retrieveImage(with: url, options: options) { result in
                continuation.resume(returning: (try? result.get())?.image.size)
            }
        }
    }
}

// MARK: - Sheet

struct FlekAppDetailSheet: View {
    let app: FSAppModel
    /// Only FlekSt0re apps have a detail page to fetch — see the file header.
    let isFlekstore: Bool
    let accent: Color
    /// Queues the install, with any pre-install changes chosen via the gear.
    var onInstall: (FlekInstallOverrides?) -> Void
    /// Update or Open, for an app FlekSt0re installed already.
    var onInstalled: (FlekAppUpdates.RowState) -> Void = { _ in }
    /// Queues a second copy of an app installed already, with the changes
    /// chosen via the gear: the button beside the gear, as the main one opens
    /// or updates the app.
    var onInstallCopy: ((FlekInstallOverrides?) -> Void)? = nil

    @StateObject private var model = FlekAppDetailModel()
    @ObservedObject private var installQueue = LCInstallQueue.shared
    @ObservedObject private var appUpdates = FlekAppUpdates.shared
    /// Watched for FlekDeck's own page.
    @ObservedObject private var selfUpdate = FlekSelfUpdate.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAdvanced = false
    /// Icon / name / bundle ID chosen via the gear, handed to the queue on install.
    ///
    /// The name is seeded with the app's own, so the gear's field holds real
    /// text the user can edit or clear rather than an empty box. Seeded here
    /// rather than in the gear sheet so that clearing it *stays* cleared when
    /// that sheet is reopened.
    @State private var overrides = FlekInstallOverrides()
    @State private var didSeedOverrides = false

    /// Whether anything actually differs from what the app would install as.
    /// Clearing the name counts — that asks for the IPA's own name instead of
    /// the listing's, which is a deliberate change too.
    private var hasCustomisation: Bool {
        overrides.iconFileURL != nil
            || overrides.bundleID != nil
            || overrides.displayName != app.app_name
    }
    /// Brief "Installed" confirmation after a successful install, mirroring the
    /// row's checkmark. It is deliberately not sticky: the queue only remembers
    /// what was installed *this session*, so a permanent "Installed" here would
    /// claim something the app can't actually know about an app installed
    /// yesterday, and would leave a green button that silently re-installs.
    @State private var showDone = false
    /// The older version chosen in the version menu, which Install and
    /// Install Copy then install: nil for the catalog's own, the latest.
    @State private var chosenVersion: FSAppVersion?
    /// Premium and the chosen version's link are being asked for, before its
    /// install can be queued.
    @State private var preparingVersion = false
    /// The chosen version's install once queued, followed here as the
    /// latest's is: progress on the icon, Cancel on the button.
    @State private var versionInstall: InstallItem?
    /// Why installing the chosen version stopped, as an alert.
    @State private var versionNotice: VersionNotice?
    @State private var showsPremiumOffer = false
    /// The pop-up with FlekDeck's own update.
    @State private var showsSelfUpdate = false
    /// The version install Premium was offered for: carried on once Premium
    /// is bought there.
    @State private var versionWaitingOnPremium: VersionRequest?
    /// Which copy an older version replaces, while that is being asked.
    @State private var copyChoice: CopyChoice?
    /// The screenshot gallery opened full screen, if any.
    @State private var viewer: ViewerTarget?
    /// The shot the open viewer is on. Followed as the user pages, so the zoom
    /// transition returns to the thumbnail they are actually looking at rather
    /// than the one they came in from.
    @State private var viewerIndex = 0
    /// Ties each thumbnail to the viewer it opens, for the zoom transition.
    @Namespace private var screenshotZoom
    /// Which thumbnail the zoom transition grows out of and shrinks back into.
    ///
    /// Separate from `viewerIndex`, which the pager writes to directly: a
    /// `TabView(.page)` opened on a non-zero page briefly reports page 0 through
    /// its selection binding while it lays out, and read live that stray write
    /// reached the transition mid-flight — tapping the third shot could visibly
    /// start the animation from the first. This is set from the tap and left
    /// alone until the opening animation is over, after which it follows the
    /// pager so dismissing still returns to the shot actually on screen.
    @State private var zoomSourceID = 0
    /// False until the opening transition has finished, while `zoomSourceID`
    /// stays pinned to the thumbnail that was tapped.
    @State private var zoomSourceFollowsPager = false

    /// Which shot was tapped, and the set to page through from there.
    private struct ViewerTarget: Identifiable {
        let photos: [String]
        let index: Int
        var id: Int { index }
    }

    /// An older version to install: with the main button, over the copy
    /// installed already where there is one, or with Install Copy, beside it.
    private struct VersionRequest {
        let version: FSAppVersion
        let asCopy: Bool
        /// The copy it replaces, chosen where the app has several. Else the
        /// one the page stands for.
        var target: LCAppModel? = nil
    }

    /// An older version waiting on which copy it replaces.
    private struct CopyChoice {
        let request: VersionRequest
        let copies: [FlekAppUpdates.Installed]
    }

    /// Why installing an older version stopped.
    private enum VersionNotice {
        case premiumNeeded
        /// FlekDeck's answer says no Premium, and the server couldn't be asked.
        case premiumUnconfirmed
        /// No link for the version came back.
        case linkFailed
        /// The app it would go over is open, by name.
        case appIsOpen(String)

        /// Whether the alert leads to the Premium offer.
        var offersPremium: Bool {
            if case .premiumNeeded = self { return true }
            return false
        }

        var title: String {
            switch self {
            case .premiumNeeded, .premiumUnconfirmed: return "lc.flek.jit.premium.title".loc
            case .linkFailed: return "lc.common.error".loc
            case .appIsOpen(let name): return String(format: "lc.flek.versions.closeFirst %@".loc, name)
            }
        }

        var message: String? {
            switch self {
            case .premiumNeeded: return "lc.flek.versions.premium.needed".loc
            case .premiumUnconfirmed: return "lc.flek.jit.premium.unconfirmed".loc
            case .linkFailed: return "lc.flek.versions.linkFailed".loc
            case .appIsOpen: return nil
            }
        }
    }

    /// Sets the height of the whole header — the name/developer/button column is
    /// pinned to it. 130 is what a two-line app name needs to still fit beside
    /// it; at 116 the button was pushed ~6pt below the icon whenever the name
    /// wrapped.
    private static let iconSize: CGFloat = 130
    /// Tallest the screenshot row is allowed to get. Portrait shots reach it;
    /// landscape ones are limited by width instead.
    fileprivate static let maxScreenshotHeight: CGFloat = 380
    /// Gap between shots, shared with the skeleton row so the two are laid out
    /// alike and the swap from one to the other moves nothing.
    private static let gallerySpacing: CGFloat = 10
    private static let hPadding: CGFloat = 16
    /// The install capsule's width. Fixed, so the label is what gives way in a
    /// language that needs more room, not the button.
    private static let installButtonWidth: CGFloat = 80
    /// Between the icon and the column beside it.
    private static let headerSpacing: CGFloat = 16
    /// The gear and Install Copy, and the version menu where it is round.
    private static let roundButtonSize: CGFloat = 38
    /// As small as the round controls go where the row is short of room.
    private static let roundButtonMinSize: CGFloat = 34
    /// The version menu names the version chosen where Latest fits, shrunk
    /// no further than this, and is round where it doesn't: it keeps its form
    /// whichever is chosen.
    private static let versionLabelMinScale: CGFloat = 0.75
    /// As the install button's label.
    private static let versionLabelFontSize: CGFloat = 13
    /// The named menu's insets, and the gap before its chevron and the
    /// chevron itself (10 point bold).
    private static let versionPillInsets: CGFloat = 12 + 3 + 11 + 12
    /// Height of the pinned dismiss strip the content scrolls beneath.
    private static let headerStripHeight: CGFloat = 44

    private var detail: FSAppDetail? { model.detail }

    // The detail page's answer where there is one, the row's otherwise — a
    // custom repo's listing is the only source its page has.

    private var developer: String? {
        guard let name = detail?.developer ?? app.app_developer, !name.isEmpty else { return nil }
        return name
    }

    private var photos: [String] {
        if let photos = detail?.photos, !photos.isEmpty { return photos }
        return app.app_screenshots ?? []
    }

    private var installItem: InstallItem? { installQueue.item(for: app.install_url) ?? activeVersionInstall }
    private var isCompleted: Bool { installQueue.completedURLs.contains(app.install_url) }

    /// The chosen version's install while it is under way. Its link is that
    /// version's own, so it isn't found by the row's.
    private var activeVersionInstall: InstallItem? {
        guard let item = versionInstall else { return nil }
        switch item.phase {
        case .completed, .failed, .cancelled: return nil
        default: return item
        }
    }

    private var versionInstallCompleted: Bool { versionInstall?.phase == .completed }

    /// Where FlekSt0re installed this app already. Its own page knows the
    /// newest version, where it has come.
    private var installed: FlekAppUpdates.RowState? {
        guard isFlekstore else { return nil }
        var row = app
        if let version = detail?.version, !version.isEmpty {
            row = FSAppModel(app_id: app.app_id, app_icon: app.app_icon, app_name: app.app_name,
                             app_version: version, app_short_description: app.app_short_description,
                             app_isAdult: app.app_isAdult, install_url: app.install_url)
        }
        return appUpdates.rowState(for: row, installed: appUpdates.installedByCatalogID(in: DataManager.shared.model))
    }

    private var isFlekDeck: Bool { isFlekstore && app.app_id == FlekSelfUpdate.catalogID }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                Color(.systemGroupedBackground).ignoresSafeArea()
                    // Beside no other sheet: see the gear's.
                    .sheet(isPresented: $showsSelfUpdate) {
                        FlekSelfUpdateSheet()
                    }

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        header(containerWidth: geo.size.width)
                        if let warning = detail?.warningText {
                            warningCard(warning)
                                .transition(.opacity)
                        }
                        statChips
                        screenshots(containerWidth: geo.size.width)
                        description
                        if model.failed {
                            loadFailed
                        }
                    }
                    .padding(.top, Self.headerStripHeight + 4)
                    .padding(.bottom, 40)
                    .animation(reduceMotion ? .easeInOut(duration: 0.2)
                                            : .spring(response: 0.4, dampingFraction: 0.9),
                               value: detail?.id)
                    // The skeleton stands at the portrait height; a landscape
                    // gallery comes in shorter. Settle into the measured height
                    // rather than snapping the page to it.
                    .animation(.easeInOut(duration: 0.25), value: model.galleryAspect)
                }

                dismissStrip
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task {
            if !didSeedOverrides {
                didSeedOverrides = true
                overrides.displayName = app.app_name
                overrides.listingName = app.app_name
            }
            guard isFlekstore else {
                model.useListingDescription(app.app_short_description)
                await model.loadGalleryAspect(photos: app.app_screenshots ?? [])
                return
            }
            await model.load(appID: app.app_id)
            // The page is what an update check asks for, so it is one.
            if let page = model.detail {
                appUpdates.notePage(page)
            }
            await model.loadGalleryAspect(photos: model.detail?.photos ?? [])
        }
        // Beside the page rather than after it: the menu needs only the list.
        .task {
            guard showsVersionMenu else { return }
            await model.loadVersions(appID: app.app_id)
        }
        .fullScreenCover(item: $viewer) { target in
            FlekScreenshotViewer(photos: target.photos, index: $viewerIndex,
                                 aspect: model.galleryAspect ?? FlekAppDetailModel.fallbackAspect)
                .screenshotZoomTransition(id: zoomSourceID, in: screenshotZoom)
                .onAppear {
                    // Long enough for the zoom to finish, which is the only
                    // window the pager's settling write can land in. Nobody
                    // pages a screenshot while it is still growing.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        zoomSourceFollowsPager = true
                    }
                }
                .onDisappear { zoomSourceFollowsPager = false }
        }
        .onChange(of: viewerIndex) { newValue in
            guard zoomSourceFollowsPager else { return }
            zoomSourceID = newValue
        }
        .onChange(of: isCompleted) { completed in
            guard completed else { return }
            flashDone()
        }
        .onChange(of: versionInstallCompleted) { completed in
            guard completed else { return }
            // Back to the latest, which the button now offers as an update.
            chosenVersion = nil
            versionInstall = nil
            flashDone()
        }
    }

    private func flashDone() {
        showDone = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { showDone = false }
    }

    // MARK: Dismiss strip

    private var dismissStrip: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "chevron.compact.down")
                // Larger than the plain chevron it replaces: the compact glyph
                // is a wide, shallow stroke, and at the old size it read as a
                // smudge rather than as a direction to pull the sheet in.
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Color(.tertiaryLabel))
                .frame(maxWidth: .infinity)
                .frame(height: Self.headerStripHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Opaque so the content scrolls cleanly beneath it rather than showing
        // through the chevron.
        .background(Color(.systemGroupedBackground))
        .accessibilityLabel("lc.common.close".loc)
    }

    // MARK: Header

    /// Icon on the left, with the name / developer / install button stacked
    /// beside it. The column is pinned to the icon's height so the icon frames
    /// the whole header — the title box is capped at two lines and the button
    /// sits on the baseline of the icon rather than hanging below it.
    private func header(containerWidth: CGFloat) -> some View {
        let columnWidth = containerWidth - Self.hPadding * 2 - Self.iconSize - Self.headerSpacing
        let layout = actionRowLayout(columnWidth: columnWidth)
        return HStack(alignment: .top, spacing: Self.headerSpacing) {
            // Progress rides on the icon, exactly as it does on a list row and
            // on the springboard, so an install looks the same wherever it is
            // being watched from.
            ZStack {
                if let state = installItem?.installState {
                    FlekInstallIcon(state: state, size: Self.iconSize, corner: 29)
                        .transition(.opacity)
                } else {
                    FlekRemoteIcon(url: app.app_icon, size: Self.iconSize, corner: 29)
                        .transition(.opacity)
                }
            }
            .frame(width: Self.iconSize, height: Self.iconSize)
            .animation(.easeInOut(duration: 0.2), value: installItem == nil)

            VStack(alignment: .leading, spacing: 2) {
                Text(app.app_name)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)

                if let developer {
                    Text(String(format: "lc.flek.detail.by %@".loc, developer))
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .transition(.opacity)
                }

                // Collapsible: with a two-line name there is nothing to spare,
                // and the button must still land on the icon's bottom edge.
                Spacer(minLength: 0)

                // Half a control's width between them, rather than the tight
                // pairing 10 gave: the gear reads as its own control instead of
                // an appendix to the install button.
                HStack(spacing: layout.gearGap) {
                    // The version menu chooses what the install button
                    // installs, so it goes with it.
                    HStack(spacing: layout.versionGap) {
                        // Alone in its row on FlekDeck's page, with room for
                        // "Installed".
                        installButton(width: isFlekDeck ? 100 : layout.installWidth)
                        if showsVersionMenu {
                            versionMenu(layout)
                        }
                    }
                    // Here rather than on the install button, which holds
                    // the version notices: one view puts up one at a time.
                    .confirmationDialog(copyChoiceTitle, isPresented: showsCopyChoice,
                                        titleVisibility: .visible, presenting: copyChoice) { choice in
                        ForEach(choice.copies.indices, id: \.self) { index in
                            Button(copyTitle(at: index, of: choice.copies)) {
                                installVersion(choice.request, over: choice.copies[index].app)
                            }
                        }
                        Button("lc.common.cancel".loc, role: .cancel) {}
                    } message: { _ in
                        Text("lc.flek.versions.whichCopy.message".loc)
                    }
                    // The round controls go together, apart from the install
                    // button: 184 wide in all, which a 375 point screen has.
                    if !isFlekDeck {
                        HStack(spacing: layout.roundGap) {
                            advancedButton(size: layout.roundSize)
                            if showsInstallCopy {
                                installCopyButton(size: layout.roundSize)
                            }
                        }
                    }
                }
            }
            .frame(height: Self.iconSize, alignment: .topLeading)
        }
        .padding(.horizontal, Self.hPadding)
    }

    private var showsInstallCopy: Bool { installed != nil && onInstallCopy != nil }

    /// How the install button, the version menu and the round controls share
    /// the column.
    private struct ActionRowLayout {
        var installWidth = FlekAppDetailSheet.installButtonWidth
        /// Between the install button and the version menu.
        var versionGap: CGFloat = 8
        /// Before the gear.
        var gearGap: CGFloat = 16
        /// Between the gear and Install Copy.
        var roundGap: CGFloat = 12
        /// The round controls' size: the version menu's, the gear's and
        /// Install Copy's.
        var roundSize = FlekAppDetailSheet.roundButtonSize
        /// The room the version menu has to name the version chosen, or nil
        /// where it is round.
        var versionPillRoom: CGFloat?
    }

    /// Away from FlekSt0re, the row as it always was. On its apps, the
    /// version menu comes between the install button and the gear: named
    /// where Latest fits, closing up the gaps for it if need be, and round
    /// otherwise, as beside Install Copy it mostly is. Short of room even for
    /// that, the gaps close up first and then the install button narrows,
    /// rather than the row running off the page; a 320 point phone still runs
    /// a little past. Worked out from what the page has as it opens, so the
    /// older versions coming in move nothing.
    private func actionRowLayout(columnWidth: CGFloat) -> ActionRowLayout {
        var layout = ActionRowLayout()
        guard showsVersionMenu else { return layout }
        layout.gearGap = 12
        let rounds: CGFloat = showsInstallCopy ? 2 : 1
        func used(_ row: ActionRowLayout, version: CGFloat) -> CGFloat {
            row.installWidth + row.versionGap + version + row.gearGap
                + row.roundSize * rounds + row.roundGap * (rounds - 1)
        }
        let pillNeeds = versionPillMinWidth
        for closedUp in [false, true] {
            var row = layout
            if closedUp {
                row.versionGap = 6
                row.gearGap = 8
                row.roundGap = 8
            }
            let room = columnWidth - used(row, version: 0)
            if room >= pillNeeds {
                row.versionPillRoom = room
                return row
            }
        }
        var excess = used(layout, version: layout.roundSize) - columnWidth
        func take(_ value: inout CGFloat, downTo least: CGFloat) {
            let cut = min(max(excess, 0), value - least)
            guard cut > 0 else { return }
            value -= cut
            excess -= cut
        }
        take(&layout.gearGap, downTo: 8)
        if showsInstallCopy {
            take(&layout.roundGap, downTo: 8)
        }
        take(&layout.versionGap, downTo: 6)
        // Then the round controls, before the install button: theirs are
        // glyphs, and its words run long in some languages ("AKTUALISIEREN",
        // "ІНСТАЛЮВАТИ"), which a narrower capsule shrinks past reading.
        let circles = rounds + 1
        let shrink = min(max(excess, 0) / circles, layout.roundSize - Self.roundButtonMinSize)
        if shrink > 0 {
            layout.roundSize -= shrink
            excess -= shrink * circles
        }
        // "Install" is 54 points wide.
        take(&layout.installWidth, downTo: 60)
        return layout
    }

    // MARK: Install button

    private func installButton(width: CGFloat) -> some View {
        Button {
            if let installItem {
                installQueue.cancel(installItem)
            } else if let chosenVersion {
                installVersion(VersionRequest(version: chosenVersion, asCopy: false))
            } else if case .flekDeck(let hasUpdate)? = installed {
                // From here, as this page would be in the way of the list's.
                showsSelfUpdate = hasUpdate
            } else if let installed {
                onInstalled(installed)
            } else {
                onInstall(overrides.isEmpty ? nil : overrides)
            }
        } label: {
            installButtonLabel
                .foregroundStyle(installButtonForeground)
            // Sized to its label rather than filling the column: the phase
            // labels ("Downloading…") are longer than "Install", so a minimum
            // width keeps the idle button from looking cramped without letting
            // it stretch the full width of the header.
            .padding(.horizontal, 3)
            .frame(width: width, height: 38)
            .background(Capsule().fill(installButtonFill))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(preparingVersion)
        // Nothing to tap, but not faded as a disabled button is: it says that
        // this is what the user has.
        .allowsHitTesting(installButtonState != .current)
        // A little bounce, so finishing reads as a flash of green rather than a
        // quiet recolour.
        .animation(reduceMotion ? .easeInOut(duration: 0.2)
                                : .spring(response: 0.32, dampingFraction: 0.6),
                   value: installButtonState)
        // On the button rather than the sheet's root, beside no other sheet:
        // see the gear's.
        .sheet(isPresented: $showsPremiumOffer, onDismiss: premiumOfferClosed) {
            FlekPremiumOfferView()
        }
        .alert(versionNotice?.title ?? "", isPresented: Binding(
            get: { versionNotice != nil },
            set: { if !$0 { versionNotice = nil } }
        ), presenting: versionNotice) { notice in
            if notice.offersPremium {
                Button("lc.flek.premium.get".loc) {
                    // Once the alert has gone: asked for while it is still
                    // going, the sheet may not come up at all.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        showsPremiumOffer = true
                    }
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    versionWaitingOnPremium = nil
                }
            } else {
                Button("lc.common.ok".loc, role: .cancel) {}
            }
        } message: { notice in
            if let message = notice.message {
                Text(message)
            }
        }
    }

    // MARK: Version menu

    /// The version menu beside the install button: the latest, and the older
    /// versions, which need Premium. Install and Install Copy install the one
    /// chosen. On the page before the older versions are, it says they are on
    /// their way, and where none came, offers to ask again.
    private func versionMenu(_ layout: ActionRowLayout) -> some View {
        Menu {
            Section {
                versionMenuItem(String(format: "lc.flek.versions.latest %@".loc, latestVersion),
                                isChosen: chosenVersion == nil) {
                    choose(nil)
                }
            }
            Section {
                if model.versions != nil {
                    if olderVersions.isEmpty {
                        Button("lc.common.none".loc) {}
                            .disabled(true)
                    } else {
                        ForEach(olderVersions) { version in
                            versionMenuItem(version.version, isChosen: chosenVersion?.id == version.id) {
                                choose(version)
                            }
                        }
                    }
                } else if model.versionsFailed {
                    Button {
                        Task { await model.loadVersions(appID: app.app_id) }
                    } label: {
                        Label("lc.flek.retry".loc, systemImage: "arrow.clockwise")
                    }
                } else {
                    Button("lc.common.loading".loc) {}
                        .disabled(true)
                }
            } header: {
                Text("lc.flek.versions.older".loc)
            }
        } label: {
            // Colours of their own: a menu's label takes the tint otherwise.
            if let room = layout.versionPillRoom {
                versionPill(room: room)
            } else {
                versionRoundButton(size: layout.roundSize)
            }
        }
        // What is installing, or about to, stays what was chosen.
        .disabled(versionMenuDisabled)
        .opacity(versionMenuDisabled ? 0.4 : 1)
        .accessibilityLabel("lc.flek.detail.version".loc)
        .accessibilityValue(versionLabelTitle)
    }

    private var versionMenuDisabled: Bool { installItem != nil || preparingVersion }

    /// What the menu names: Latest, or the older version chosen.
    private var versionLabelTitle: String {
        chosenVersion?.version ?? "lc.flek.versions.latest".loc
    }

    /// The version chosen, in the accent colour where it is an older one, as
    /// on the Version chip. As wide as the name, within the room there is.
    private func versionPill(room: CGFloat) -> some View {
        let title = versionPillTitle(textRoom: room - Self.versionPillInsets)
        return HStack(spacing: 3) {
            Text(title)
                .font(.system(size: Self.versionLabelFontSize, weight: .semibold))
                .foregroundStyle(chosenVersion == nil ? Color.primary : accent)
                .lineLimit(1)
                .minimumScaleFactor(Self.versionLabelMinScale)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.secondary)
        }
        .padding(.horizontal, 12)
        .frame(width: min(room, Self.versionPillInsets + Self.versionTextWidth(title)), height: 38)
        .detailSurface(Capsule(), interactive: true)
        .contentShape(Capsule())
    }

    /// The name on the named menu. An older version wider than the room
    /// leaves out the build some apps add in brackets, "0.441.1 (0.764)"
    /// coming out as "0.441.1"; one still too wide shrinks, then is cut
    /// short. The Version chip names it in full.
    private func versionPillTitle(textRoom: CGFloat) -> String {
        let title = versionLabelTitle
        guard chosenVersion != nil, Self.versionTextWidth(title) > textRoom else {
            return title
        }
        return Self.withoutBuild(title)
    }

    /// A version's name without the build in brackets at its end, or the
    /// name as it is where there is none, or nothing before it.
    private static func withoutBuild(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else {
            return name
        }
        let short = name[..<open].trimmingCharacters(in: .whitespaces)
        return short.isEmpty ? name : short
    }

    /// Where Latest doesn't fit, as beside Install Copy: marked, as the gear
    /// is, once an older version is chosen, which the Version chip names.
    private func versionRoundButton(size: CGFloat) -> some View {
        Image(systemName: "clock.arrow.circlepath")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(width: size, height: size)
            .detailSurface(Circle(), interactive: true)
            .overlay(alignment: .topTrailing) {
                if chosenVersion != nil {
                    Circle()
                        .fill(accent)
                        .frame(width: 9, height: 9)
                        .offset(x: 1, y: -1)
                }
            }
            .contentShape(Circle())
    }

    /// The least the named menu takes: Latest, shrunk as far as it may be.
    /// An older version is fitted into the room there is (versionPillTitle).
    private var versionPillMinWidth: CGFloat {
        Self.versionPillInsets + Self.versionTextWidth("lc.flek.versions.latest".loc) * Self.versionLabelMinScale
    }

    /// Worked out rather than left to the label, which a row would stretch to
    /// all the room it offers.
    private static func versionTextWidth(_ title: String) -> CGFloat {
        let font = UIFont.systemFont(ofSize: versionLabelFontSize, weight: .semibold)
        return ceil((title as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The named menu changes width with the name on it, so it goes there
    /// smoothly rather than in a jump.
    private func choose(_ version: FSAppVersion?) {
        withAnimation(.easeInOut(duration: 0.2)) {
            chosenVersion = version
        }
    }

    private func versionMenuItem(_ title: String, isChosen: Bool,
                                 choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            if isChosen {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    /// Installs an older version: asks whether Premium is active, then the
    /// server for the version's link, and queues it. Where the app is
    /// installed already, the main button puts it over the copy installed,
    /// as an update would, asking which where there are several; Install
    /// Copy puts it beside them.
    private func installVersion(_ request: VersionRequest) {
        guard !preparingVersion else { return }
        // Asked once Premium is known, so a device without it hears that
        // first rather than choosing for nothing.
        let copies = request.asCopy || request.target != nil ? [] : installedCopies
        let asksWhichCopy = copies.count > 1
        let replaced = request.asCopy ? nil : (request.target ?? installed?.app)
        // Replaced under a window open on it, the app would break.
        if !asksWhichCopy, let replaced, FlekAppUpdates.isOpen(replaced) {
            versionNotice = .appIsOpen(replaced.appInfo.displayName() ?? app.app_name)
            return
        }
        preparingVersion = true
        Task { @MainActor in
            defer { preparingVersion = false }
            switch await FlekPremium.confirm() {
            case .active:
                break
            case .inactive:
                versionWaitingOnPremium = request
                versionNotice = .premiumNeeded
                return
            case .unconfirmed:
                versionNotice = .premiumUnconfirmed
                return
            }
            // The server goes by the device's number, which an answer from
            // the status service brings where it isn't kept yet.
            if FlekPremium.deviceNumber == nil {
                await FlekPremium.refresh()
            }
            guard let deviceNumber = FlekPremium.deviceNumber else {
                versionNotice = .premiumUnconfirmed
                return
            }
            if asksWhichCopy {
                copyChoice = CopyChoice(request: request, copies: copies)
                return
            }
            switch await FlekAppVersions.downloadLink(versionID: request.version.id, deviceNumber: deviceNumber) {
            case .link(let link):
                // The changes chosen via the gear go with a new app or a
                // copy. An app replaced keeps its own, as with an update.
                let chosen = replaced == nil && !overrides.isEmpty ? overrides : nil
                versionInstall = FlekAppVersions.install(
                    request.version, of: app, from: link,
                    name: replaced?.appInfo.displayName() ?? chosen?.displayName ?? app.app_name,
                    overrides: chosen,
                    replacing: replaced?.appInfo.relativeBundlePath,
                    asCopy: request.asCopy,
                    latest: latestVersion
                )
                // As after the latest's copy: the queue owns the icon chosen.
                if request.asCopy {
                    overrides = FlekInstallOverrides(displayName: app.app_name, listingName: app.app_name)
                }
            case .notPremium:
                // FlekDeck's own answer was out of date. A new one, for the
                // next time Premium is asked about.
                Task { await FlekPremium.refresh() }
                versionWaitingOnPremium = request
                versionNotice = .premiumNeeded
            case .failed:
                versionNotice = .linkFailed
            }
        }
    }

    /// The Premium offer was closed: Premium bought there carries on with the
    /// install it was offered for.
    private func premiumOfferClosed() {
        guard let request = versionWaitingOnPremium else { return }
        versionWaitingOnPremium = nil
        if FlekPremium.isActive {
            installVersion(request)
        }
    }

    // MARK: Which copy

    /// Every copy FlekSt0re installed of the app that is on show, in the home
    /// screen's order.
    private var installedCopies: [FlekAppUpdates.Installed] {
        guard isFlekstore else { return [] }
        return appUpdates.installedByCatalogID(in: DataManager.shared.model)[app.app_id]?.copies ?? []
    }

    private var copyChoiceTitle: String {
        guard let choice = copyChoice else { return "" }
        return String(format: "lc.flek.versions.whichCopy %@".loc, choice.request.version.version)
    }

    private var showsCopyChoice: Binding<Bool> {
        Binding(get: { copyChoice != nil }, set: { if !$0 { copyChoice = nil } })
    }

    /// A copy by its name and the version it says it is, as on its long-press
    /// menu. Two that would read the same are told apart by when each was
    /// installed, or by place where that isn't known.
    private func copyTitle(at index: Int, of copies: [FlekAppUpdates.Installed]) -> String {
        func plain(_ copy: FlekAppUpdates.Installed) -> String {
            let name = copy.app.appInfo.displayName() ?? app.app_name
            let version = copy.app.appInfo.version()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return version.isEmpty ? name : String(format: "lc.flek.versions.copy %@ %@".loc, name, version)
        }
        let title = plain(copies[index])
        guard copies.filter({ plain($0) == title }).count > 1 else { return title }
        let installedAt = copies[index].record.installedAt
        let when = installedAt == .distantPast
            ? String(index + 1)
            : DateFormatter.localizedString(from: installedAt, dateStyle: .short, timeStyle: .short)
        return String(format: "lc.flek.versions.copy %@ %@".loc, title, when)
    }

    /// Goes on with the copy chosen once the question has gone: a notice
    /// asked for while it is still going may not come up.
    private func installVersion(_ request: VersionRequest, over copy: LCAppModel) {
        var request = request
        request.target = copy
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            installVersion(request)
        }
    }

    /// Every state's label laid out at once, all but the current one invisible,
    /// so the capsule is as wide as the widest of the three and holds that width
    /// throughout: a button that resizes under the finger pressing it reads as a
    /// different button, and the colour and the word have enough to do already.
    ///
    /// Measured rather than pinned to a number, because the number would have to
    /// be the widest label in the widest language — "Installieren" is half again
    /// "Install", and the finished state carries a checkmark besides — and every
    /// other language would then sit in a capsule sized for German.
    private var installButtonLabel: some View {
        ZStack {
            // The spinner is narrower than any word, and no use drawn hidden.
            ForEach(InstallButtonState.allCases.filter { $0 != .preparing }, id: \.self) { state in
                installButtonContent(state)
                    .hidden()
                    .accessibilityHidden(true)
            }
            installButtonContent(installButtonState)
        }
    }

    @ViewBuilder
    private func installButtonContent(_ state: InstallButtonState) -> some View {
        if state == .preparing {
            // Premium and the version's link being asked for.
            ProgressView()
                .controlSize(.small)
                .tint(Color(.systemBackground))
        } else {
            installButtonText(state)
        }
    }

    @ViewBuilder
    private func installButtonText(_ state: InstallButtonState) -> some View {
        if state == .done {
            // The mark alone, as on a list row: "Installed" with a mark before
            // it was the longest label the capsule had, and in many languages
            // ("ZAINSTALOWANO", "ΕΓΚΑΤΑΣΤΑΘΗΚΕ") more than it could hold.
            Image(systemName: "checkmark")
                .font(.system(size: 15, weight: .bold))
                // Arrives with the green rather than after it.
                .transition(reduceMotion ? .opacity
                                         : .scale.combined(with: .opacity))
                .accessibilityLabel(installButtonTitle(state))
        } else {
            Text(installButtonTitle(state))
                // Uppercased through `textCase` rather than in the string,
                // so each language is raised by its own rules.
                .textCase(.uppercase)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                // The capsule is a fixed 80 wide, and the labels are not: a
                // German "Installieren" is half again an English "Install".
                // Rather than let one language be clipped, the word gives way
                // and shrinks into the room there is.
                .minimumScaleFactor(0.6)
                .interpolatesContentIfAvailable()
        }
    }

    /// Opens the pre-install customisations. Badged once anything is set, so a
    /// change made here isn't invisible from the page it applies to.
    private func advancedButton(size: CGFloat) -> some View {
        Button {
            showAdvanced = true
        } label: {
            Image(systemName: "gear")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .detailSurface(Circle(), interactive: true)
                .overlay(alignment: .topTrailing) {
                    if hasCustomisation {
                        Circle()
                            .fill(accent)
                            .frame(width: 9, height: 9)
                            .offset(x: 1, y: -1)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("lc.flek.advanced.title".loc)
        // Attached here rather than to the sheet's root: two `.sheet` modifiers
        // on the same view is the classic way to end up with only one of them
        // ever presenting.
        .sheet(isPresented: $showAdvanced) {
            FlekAppAdvancedSheet(app: app, overrides: $overrides,
                                 isForCopy: installed != nil && onInstallCopy != nil)
        }
    }

    /// Install Copy, for an app installed already: the icon iOS uses for
    /// Duplicate. Off while this app is being installed or updated, which the
    /// main button shows and stops meanwhile.
    private func installCopyButton(size: CGFloat) -> some View {
        Button {
            installCopy()
        } label: {
            Image(systemName: "plus.square.on.square")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .detailSurface(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(installItem != nil || preparingVersion)
        .opacity(installItem != nil || preparingVersion ? 0.4 : 1)
        .accessibilityLabel("lc.flek.advanced.installCopy".loc)
    }

    /// A second copy beside the one installed, with what the gear chose, at
    /// the version chosen in the version menu. The gear starts over
    /// afterwards: the copy has taken its changes, and the icon file chosen
    /// is the queue's now, to clean up once it is done.
    private func installCopy() {
        if let chosenVersion {
            installVersion(VersionRequest(version: chosenVersion, asCopy: true))
            return
        }
        onInstallCopy?(overrides.isEmpty ? nil : overrides)
        overrides = FlekInstallOverrides(displayName: app.app_name, listingName: app.app_name)
    }

    private enum InstallButtonState: Hashable, CaseIterable { case idle, preparing, active, done, update, open, current }

    private var installButtonState: InstallButtonState {
        if installItem != nil { return .active }
        if preparingVersion { return .preparing }
        if showDone { return .done }
        // An older version is installed whether or not the app is there.
        if chosenVersion != nil { return .idle }
        switch installed {
        case .update?, .flekDeck(hasUpdate: true)?: return .update
        case .open?: return .open
        case .flekDeck?: return .current
        case nil: return .idle
        }
    }

    /// The button carries no progress of its own — that is on the icon. While an
    /// install runs it is simply the way to stop it, which matters here because
    /// the sheet covers the row that would otherwise offer that.
    private func installButtonTitle(_ state: InstallButtonState) -> String {
        switch state {
        case .idle, .preparing: return "lc.common.install".loc
        case .active: return "lc.common.cancel".loc
        case .done, .current: return "lc.flek.installed".loc
        case .update: return "lc.flek.updates.update".loc
        case .open:   return "lc.flek.updates.open".loc
        }
    }

    private var installButtonForeground: Color {
        switch installButtonState {
        case .idle, .preparing, .update: return Color(.systemBackground)   // inverse of the fill below
        case .active: return .white
        case .done: return .white
        // A quiet capsule: opening is no step forward.
        case .open: return .primary
        case .current: return .secondary
        }
    }

    /// One capsule that changes colour, rather than a capsule per state: a
    /// `switch` in a background builder hands SwiftUI a different view each
    /// time, which can only cross-dissolve one over the other. A single fill
    /// interpolates instead, so the button travels through the colours between
    /// — dark to red on tapping install, red to green on finishing.
    private var installButtonFill: Color {
        switch installButtonState {
        // The design's white-on-dark pill, mirrored for light mode.
        case .idle, .preparing, .update: return Color(.label)
        case .open, .current: return Color(.tertiarySystemFill)
        // Cancelling is the destructive half of this button, so it takes the
        // system's own destructive red rather than a hand-picked one — it
        // shifts with the display's appearance and accessibility contrast the
        // way every other red in iOS does.
        case .active: return Color(.systemRed)
        case .done: return .green
        }
    }

    // MARK: Warning

    private func warningCard(_ text: String) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 16))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(Color(.secondarySystemGroupedBackground)))
        .padding(.horizontal, Self.hPadding)
    }

    // MARK: Stats

    private struct Stat: Identifiable {
        let id = UUID()
        let value: String
        let label: String
        /// An older version chosen, in the accent colour.
        var highlighted = false
    }

    private var stats: [Stat] {
        // The version and size of what Install gets: the version chosen in
        // the menu on the install capsule, where it isn't the latest.
        var out: [Stat] = [
            Stat(value: chosenVersion?.version ?? latestVersion, label: "lc.flek.detail.version".loc,
                 highlighted: chosenVersion != nil)
        ]
        let size: String? = chosenVersion.map(\.formattedSize) ?? (detail?.formattedSize ?? app.formattedSize)
        if let size {
            out.append(Stat(value: size, label: "lc.flek.detail.size".loc))
        }
        if let date = detail?.formattedDate ?? app.formattedDate {
            out.append(Stat(value: date, label: "lc.flek.detail.updated".loc))
        }
        if let downloads = detail?.formattedDownloads ?? app.formattedDownloads {
            out.append(Stat(value: downloads, label: "lc.flek.detail.downloads".loc))
        }
        return out
    }

    private var statChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(stats) { stat in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stat.value)
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(stat.highlighted ? accent : Color.primary)
                            .lineLimit(1)
                        Text(stat.label)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 15)
                    .detailSurface(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }
            .padding(.horizontal, Self.hPadding)
        }
    }

    // MARK: Versions

    /// The catalog's own version: the latest, which Install gets unless an
    /// older one is chosen.
    private var latestVersion: String { detail?.version ?? app.app_version }

    /// The older versions the menu offers: the server's, less one that is the
    /// catalog's own.
    private var olderVersions: [FSAppVersion] {
        let latest = latestVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        return (model.versions ?? []).filter { $0.version.caseInsensitiveCompare(latest) != .orderedSame }
    }

    /// Only FlekSt0re's apps have older versions, where this build knows the
    /// server keeping them: their page has the menu from the start, whether
    /// or not any come. FlekDeck's own is for no version of it.
    private var showsVersionMenu: Bool { isFlekstore && FlekAppVersions.isAvailable && !isFlekDeck }

    // MARK: Screenshots

    /// One height for the whole row, with each shot's width following its own
    /// aspect — the way a system gallery behaves.
    ///
    /// The height can't be a constant: at a portrait height a landscape
    /// screenshot comes out wider than the screen, so a single shot fills the
    /// row and is clipped on both sides. It is derived from the first shot's
    /// aspect, resolved before the row is laid out.
    private func galleryHeight(aspect: CGFloat, containerWidth: CGFloat) -> CGFloat {
        // Leave a sliver of the next shot visible, so the row reads as scrollable.
        let maxItemWidth = max(containerWidth - Self.hPadding * 2 - 28, 120)
        return min(Self.maxScreenshotHeight, maxItemWidth / max(aspect, 0.05))
    }

    @ViewBuilder
    private func screenshots(containerWidth: CGFloat) -> some View {
        if !photos.isEmpty {
            if let aspect = model.galleryAspect {
                let height = galleryHeight(aspect: aspect, containerWidth: containerWidth)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Self.gallerySpacing) {
                        ForEach(Array(photos.enumerated()), id: \.offset) { position, photo in
                            Button {
                                viewerIndex = position
                                zoomSourceID = position
                                zoomSourceFollowsPager = false
                                viewer = ViewerTarget(photos: photos, index: position)
                            } label: {
                                FlekScreenshotThumb(photo: photo,
                                                    slotWidth: height * aspect,
                                                    height: height)
                            }
                            .buttonStyle(FlekScreenshotPressStyle())
                            .screenshotZoomSource(id: position, in: screenshotZoom)
                        }
                    }
                    .padding(.horizontal, Self.hPadding)
                }
                .frame(height: height)
            } else {
                // Measuring the first shot. Held at the portrait height so the
                // page doesn't reflow twice — once here and again on arrival.
                skeletonGallery(containerWidth: containerWidth)
            }
        } else if isFlekstore && model.isLoading {
            skeletonGallery(containerWidth: containerWidth)
        }
    }

    /// The row before there is anything to put in it — blocks the shape the
    /// shots will be, rather than a spinner alone in 380pt of empty page.
    ///
    /// They are the same blocks each shot then holds its own slot with, laid out
    /// at the same spacing and inset, so when the real row takes over nothing
    /// jumps: the images simply arrive on top of the blocks already there.
    private func skeletonGallery(containerWidth: CGFloat) -> some View {
        let aspect = FlekAppDetailModel.fallbackAspect
        let height = galleryHeight(aspect: aspect, containerWidth: containerWidth)
        let itemWidth = height * aspect
        // One past what fits, so the row is cut off at the edge the way the real
        // one is and reads as scrollable before it can be scrolled.
        let count = max(2, Int((containerWidth / (itemWidth + Self.gallerySpacing)).rounded(.up)) + 1)

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Self.gallerySpacing) {
                ForEach(Array(0..<count), id: \.self) { _ in
                    FlekImagePlaceholder(cornerRadius: 14)
                        .frame(width: itemWidth, height: height)
                }
            }
            .padding(.horizontal, Self.hPadding)
        }
        // There is nothing here to scroll to yet, and nothing to tap.
        .allowsHitTesting(false)
        .frame(height: height)
    }

    // MARK: Description

    @ViewBuilder
    private var description: some View {
        if !model.descriptionBlocks.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("lc.flek.detail.description".loc)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.primary)

                // Tight by default so consecutive bullets read as one list;
                // paragraphs and headings add their own leading space below.
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.descriptionBlocks) { block in
                        descriptionBlock(block)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.hPadding)
            // Links carry the app's accent rather than the system blue.
            .tint(accent)
        }
    }

    @ViewBuilder
    private func descriptionBlock(_ block: FSDescriptionBlock) -> some View {
        switch block.kind {
        case .paragraph:
            Text(block.text)
                .foregroundStyle(.primary)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        case .heading:
            Text(block.text)
                // The source's own heading font is ignored — sizing it here
                // keeps headings consistent whatever the editor emitted.
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        case .listItem(let marker):
            // Hanging indent, so a wrapped bullet lines up under its own text
            // instead of under the marker.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .font(.system(size: FSDescriptionParser.baseSize))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 14, alignment: .leading)
                Text(block.text)
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 2)
        }
    }

    // MARK: Failure

    private var loadFailed: some View {
        VStack(spacing: 12) {
            Text("lc.flek.detail.loadFailed".loc)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                Task { await model.retry(appID: app.app_id) }
            } label: {
                Text("lc.flek.retry".loc)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 20)
                    .frame(height: 38)
                    .background(Capsule().fill(Color(.secondarySystemGroupedBackground)))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .padding(.horizontal, Self.hPadding)
    }
}

/// One shot in the gallery: a skeleton block the image then fades in over.
///
/// The crossfade is held here rather than left to Kingfisher's own placeholder
/// and `.fade`, which drop the placeholder the frame the image lands and fade
/// the image up from whatever is behind it — grey, then bare page, then the
/// shot. Keeping the block underneath gives the image something to arrive on.
private struct FlekScreenshotThumb: View {
    let photo: String
    /// What the skeleton holds: the row's aspect, since this shot's own isn't
    /// known until it decodes.
    let slotWidth: CGFloat
    let height: CGFloat

    /// Deliberately not gated on Reduce Motion: a cross-dissolve is what that
    /// setting asks for in place of movement, not something it asks to remove.
    private static let fadeDuration: TimeInterval = 0.28

    @State private var loaded = false
    @State private var failed = false

    private static let decoding = FlekImageMemory.screenshotDecoding(height: FlekAppDetailSheet.maxScreenshotHeight)

    var body: some View {
        ZStack {
            // A shot that never arrives keeps its block but stops breathing —
            // a pulse outlasting the request would read as still loading.
            FlekImagePlaceholder(cornerRadius: 14, pulses: !failed)
                // Collapses as the image takes over, so a shot narrower than
                // the row's slot isn't left padded out to it afterwards.
                .frame(width: loaded ? 0 : slotWidth, height: height)
                .opacity(loaded ? 0 : 1)

            KFImage(URL(string: photo))
                // Kingfisher's own placeholder is left clear — the block above
                // is the one on show. It still stands in the slot, at the full
                // size: `scaledToFit` below reads its ratio off whatever is in
                // here while the shot is loading, and a placeholder with no
                // height of its own gives it a wild one, which blows the item
                // up to thousands of points wide and pushes the rest of the row
                // off the screen.
                .placeholder { Color.clear.frame(width: slotWidth, height: height) }
                // Full size, unless the phone is short of memory: see
                // `FlekImageMemory.screenshotDecoding`.
                .setProcessor(Self.decoding.processor)
                .scaleFactor(Self.decoding.scale)
                // Never written to disk. Screenshots are far larger than icons,
                // and browsing app pages would fill the disk cache with images
                // only worth keeping while the page is open.
                .cacheMemoryOnly()
                // Decoded on Kingfisher's queue rather than by the first frame
                // that draws it, on the main thread: a full-size shot is some
                // 14 MB of pixels.
                .backgroundDecode()
                .cancelOnDisappear(true)
                .onSuccess { _ in reveal() }
                // Scrolling a shot off the row cancels its request; that isn't a
                // failure, and it will start again when it comes back.
                .onFailure { error in failed = !error.isTaskCancelled }
                .resizable()
                .scaledToFit()
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .opacity(loaded ? 1 : 0)
        }
    }

    private func reveal() {
        guard !loaded else { return }
        failed = false
        withAnimation(.easeOut(duration: Self.fadeDuration)) { loaded = true }
    }
}

private extension View {
    /// iOS 16+: a label whose text changes morphs into the new one in place —
    /// the glyphs are interpolated rather than one word being swapped for
    /// another between frames while the capsule around it is still travelling.
    /// Below that the text changes on the same beat as the colour, without it.
    // Erased to AnyView: an opaque return type would bake the iOS 16-only
    // modifier type into this function's static type, which the runtime
    // resolves before the availability check runs — the same hazard the
    // installer's own availability helpers document.
    func interpolatesContentIfAvailable() -> AnyView {
        if #available(iOS 16.0, *) { return AnyView(self.contentTransition(.interpolate)) }
        return AnyView(self)
    }

    /// See `DetailSurface`.
    func detailSurface<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        modifier(DetailSurface(shape: shape, interactive: interactive))
    }
}

/// The page's control and tile surface: Liquid Glass in dark mode on the systems
/// that have it, and the grouped-background fill everywhere else.
///
/// A modifier rather than a plain `View` extension so it can read the
/// appearance itself — the surfaces then follow a switch between light and dark
/// without the page having to thread the colour scheme down to each of them.
///
/// `interactive` is for the ones that are buttons, whose glass then responds to
/// a press the way every other system control does.
private struct DetailSurface<S: Shape>: ViewModifier {
    let shape: S
    var interactive: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(FlekDeckKeys.glassStyle, store: LCUtils.appGroupUserDefault) private var glassStyle: FlekGlassStyle = .liquid

    // Returns AnyView rather than an opaque type, so the iOS 26-only type
    // `glassEffect` produces stays out of this modifier's static type — the
    // runtime resolves that before the availability check runs, and traps on
    // older systems where the type is absent.
    func body(content: Content) -> AnyView {
        if #available(iOS 26, *), colorScheme == .dark, glassStyle == .liquid {
            return AnyView(content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape))
        }
        return AnyView(content.background(shape.fill(Color(.secondarySystemGroupedBackground))))
    }
}
