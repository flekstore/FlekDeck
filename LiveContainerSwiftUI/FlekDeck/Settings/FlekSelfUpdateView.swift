//
//  FlekSelfUpdateView.swift
//  LiveContainerSwiftUI
//
//  Where FlekDeck tells of a newer version of itself (FlekSelfUpdate):
//
//  - the pop-up the home screen puts up once for each version, which is also
//    what Update on FlekDeck's own row in the Installer opens;
//  - the page it leads to, with everything that is new, which is also behind
//    the row at the top of Settings for as long as the update isn't installed.
//
//  Only a copy from FlekSt0re has any of it: any other has it only while the
//  preview is on in Developer Mode. The button leads to FlekSt0re, which
//  installs the update over this copy. What iOS cuts short by closing FlekDeck
//  to replace it is asked about first.
//
//  What puts the pop-up up also puts up What's New, once the update is
//  installed (FlekWhatsNewView), in every copy.
//

import Combine
import SwiftUI

// MARK: - The pop-up

/// Measures the pop-up, for the sheet to be as tall as it is.
private struct FlekSelfUpdateHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct FlekSelfUpdateSheet: View {
    /// How many of the changes it names. The page has them all.
    private static let highlightCount = 3
    private static let margin: CGFloat = 22

    @ObservedObject private var selfUpdate = FlekSelfUpdate.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage(FlekDeckKeys.glassStyle, store: LCUtils.appGroupUserDefault) private var glassStyle: FlekGlassStyle = .liquid
    @State private var sheetHeight: CGFloat = 430
    @State private var showsPage = false

    /// What this copy is behind. Kept as the sheet came up with it, which
    /// stays what it is about while it closes.
    @State private var release = FlekSelfUpdate.shared.update

    private var notes: [FlekReleaseNote] {
        FlekReleaseNote.notes(from: (selfUpdate.update ?? release)?.notes)
    }

    var body: some View {
        // As tall as what is in it, so it scrolls only where that doesn't
        // fit: in the Installer with the iPhone held sideways.
        ScrollView {
            content
        }
        .apply { view in
            if #available(iOS 16.4, *) {
                AnyView(view.scrollBounceBehavior(.basedOnSize))
            } else {
                AnyView(view)
            }
        }
        .onPreferenceChange(FlekSelfUpdateHeightKey.self) { height in
            if height > 0 { sheetHeight = height }
        }
        .onAppear { selfUpdate.noteAnnounced() }
        .task {
            await selfUpdate.loadNotes()
        }
        .sheet(isPresented: $showsPage) {
            NavigationView {
                // Off to update from there, the pop-up has nothing left to
                // say: closing it takes the page with it.
                FlekSelfUpdatePage { dismiss() }
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button {
                                showsPage = false
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .accessibilityLabel("lc.common.close".loc)
                        }
                    }
            }
            .navigationViewStyle(.stack)
        }
        .apply { sheet in
            // As the home screen's other pop-up has it: see
            // FlekGameWarningView for what each version of iOS takes.
            if #available(iOS 26.0, *), glassStyle == .liquid {
                AnyView(sheet.presentationDetents([.height(sheetHeight)])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(.clear))
            } else if #available(iOS 16.4, *) {
                AnyView(sheet.presentationDetents([.height(sheetHeight)])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(.regularMaterial))
            } else if #available(iOS 16.0, *) {
                AnyView(sheet.presentationDetents([.height(sheetHeight)])
                    .presentationDragIndicator(.visible))
            } else {
                AnyView(sheet)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                FlekSelfUpdateIcon(size: 64)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 51, height: 51)
                        .background(.thinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("lc.common.close".loc)
            }

            Text(String(format: "lc.flek.selfUpdate.available %@".loc, release?.version ?? ""))
                .font(.system(size: 20, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 20)

            highlights

            FlekSelfUpdateButton(isLarge: true) { dismiss() }
                .padding(.top, 24)
            Button { dismiss() } label: {
                Text("lc.flek.selfUpdate.later".loc)
                    .font(.system(size: 19, weight: .medium))
                    .frame(maxWidth: .infinity).frame(height: 56)
                    .background(Capsule().fill(Color(.tertiarySystemFill)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
        }
        .padding(.horizontal, Self.margin)
        .padding(.top, Self.margin)
        .padding(.bottom, 26)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: FlekSelfUpdateHeightKey.self, value: proxy.size.height)
            }
        )
    }

    /// The first few changes by name, and the way to the rest. Nothing where
    /// the release has no notes yet.
    @ViewBuilder
    private var highlights: some View {
        let names = FlekReleaseNote.changeNames(in: notes)
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(names.prefix(Self.highlightCount).enumerated()), id: \.offset) { _, name in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(emphasizing: name)
                            .lineLimit(1)
                    }
                }
            }
            .font(.system(size: 18))
            .padding(.top, 12)
            // Read here, they don't come again as What's New once installed.
            .onAppear { FlekWhatsNew.shared.noteRead((selfUpdate.update ?? release)?.version) }

            Button { showsPage = true } label: {
                // Not in blue, which is lost on glass over a wallpaper.
                HStack(spacing: 5) {
                    Text("lc.flek.selfUpdate.seeAll".loc)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
        }
    }
}

// MARK: - The page

/// Everything that is new in the update, over the button that leads to it.
struct FlekSelfUpdatePage: View {
    /// The button has led out of FlekDeck.
    var onLeave: () -> Void = {}

    @ObservedObject private var selfUpdate = FlekSelfUpdate.shared
    /// See FlekSelfUpdateSheet.release.
    @State private var release = FlekSelfUpdate.shared.update

    private var newest: FlekRelease? { selfUpdate.update ?? release }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                FlekSelfUpdateIcon(size: 84)
                Text(verbatim: "FlekDeck \(newest?.version ?? "")")
                    .font(.system(size: 26, weight: .bold))
                    .padding(.top, 14)
                Text(String(format: "lc.flek.selfUpdate.installed %@".loc, FlekSelfUpdate.installedVersion))
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                whatsNew
                    .padding(.top, 24)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: FlekReadableColumn.width)
            .frame(maxWidth: .infinity)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { Text("lc.flek.selfUpdate.title".loc).font(.headline) } }
        // Opened from Settings, the home screen has nothing left to tell.
        .onAppear { selfUpdate.noteAnnounced() }
        .task {
            await selfUpdate.loadNotes()
        }
    }

    @ViewBuilder
    private var whatsNew: some View {
        let notes = FlekReleaseNote.notes(from: newest?.notes)
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text("lc.flek.selfUpdate.whatsNew".loc)
                        .font(.system(size: 20, weight: .bold))
                    Spacer(minLength: 12)
                    if let date = FSCatalogFormat.date(newest?.date) {
                        Text(date)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(notes) { note in
                    FlekReleaseNoteRow(note: note)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(FlekSetupCardBackground())
            .transition(.opacity)
            .onAppear { FlekWhatsNew.shared.noteRead(newest?.version) }
        } else if selfUpdate.isLoadingNotes {
            ProgressView()
                .padding(.top, 24)
        }
    }

    /// The button, always at hand. The notes fade out beneath.
    private var footer: some View {
        FlekSelfUpdateButton(isLarge: false, onLeave: onLeave)
            .padding(.horizontal, 16)
            .padding(.top, 24)
            .padding(.bottom, 12)
            .frame(maxWidth: FlekReadableColumn.width)
            .frame(maxWidth: .infinity)
            .background(
                LinearGradient(stops: [
                    .init(color: Color(UIColor.systemGroupedBackground).opacity(0), location: 0),
                    .init(color: Color(UIColor.systemGroupedBackground), location: 0.25),
                ], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            )
    }
}

// MARK: - Pieces

/// FlekDeck's own icon, as the home screen has it. Here and on What's New.
struct FlekSelfUpdateIcon: View {
    let size: CGFloat

    var body: some View {
        if let icon = FlekAboutView.appIcon {
            Image(uiImage: icon)
                .resizable()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: (size * 0.2237).rounded(), style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

/// Leads to FlekDeck's page on FlekSt0re, which installs the update over this
/// copy, as long as this one isn't deleted first. Asks first where apps are
/// open or installs under way.
private struct FlekSelfUpdateButton: View {
    /// As tall as the home screen's pop-ups have them.
    let isLarge: Bool
    /// The button has led out of FlekDeck, to FlekSt0re.
    var onLeave: () -> Void

    @State private var interruption: FlekSelfUpdate.Interruption?

    var body: some View {
        VStack(spacing: 10) {
            Button(action: tap) {
                Text("lc.flek.selfUpdate.from.flekstore".loc)
                    .font(.system(size: isLarge ? 19 : 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity)
                    .frame(height: isLarge ? 56 : 50)
                    .background(Capsule().fill(Color.accentColor))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            Text("lc.flek.selfUpdate.keepsApps".loc)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .alert("lc.flek.selfUpdate.closes.title".loc, isPresented: Binding(
            get: { interruption != nil },
            set: { if !$0 { interruption = nil } }
        ), presenting: interruption) { _ in
            Button("lc.common.continue".loc) { leave() }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: { interruption in
            Text(message(for: interruption))
        }
    }

    private func message(for interruption: FlekSelfUpdate.Interruption) -> String {
        switch interruption {
        case .apps: return "lc.flek.selfUpdate.closes.apps".loc
        case .installs: return "lc.flek.selfUpdate.closes.installs".loc
        case .both: return "lc.flek.selfUpdate.closes.both".loc
        }
    }

    private func tap() {
        if let interruption = FlekSelfUpdate.shared.interruption {
            self.interruption = interruption
        } else {
            leave()
        }
    }

    private func leave() {
        FlekSelfUpdate.shared.openUpdate()
        onLeave()
    }
}

// MARK: - Settings

/// The row at the top of Settings while there is an update, as iOS puts its
/// own at the top of its Settings. It has the red mark General has for the
/// certificate, as the Settings icon counts the update until it is installed.
struct FlekSelfUpdateSection: View {
    @ObservedObject private var selfUpdate = FlekSelfUpdate.shared

    var body: some View {
        if let update = selfUpdate.update {
            Section {
                NavigationLink {
                    FlekSelfUpdatePage()
                } label: {
                    HStack(spacing: 0) {
                        FlekDeckSettingsLabel(
                            title: String(format: "lc.flek.selfUpdate.available %@".loc, update.version))
                        Spacer(minLength: 8)
                        // The row says what it is for.
                        FlekAttentionMark()
                    }
                }
            }
        }
    }
}

/// A row of Settings about FlekDeck itself, with its icon where the others have
/// their tile.
struct FlekDeckSettingsLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 10) {
            if let icon = FlekAboutView.appIcon {
                Image(uiImage: icon)
                    .resizable()
                    .frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            Text(title)
        }
    }
}

/// Puts up FlekDeck's own pop-ups by themselves, at a moment the home screen
/// is in front with nothing over it: What's New the first time after an
/// update (FlekWhatsNew), and the pop-up telling of a newer version, once for
/// each version. One at a time, What's New first: the other waits for a later
/// moment. And the update's pop-up whenever it is asked for.
struct FlekSelfUpdateAnnouncement: ViewModifier {
    /// Set to put it up, from the home screen's search say.
    @Binding var isShown: Bool
    /// Whether the home screen is taken up with something of its own, which
    /// nothing presented over it would say: edit mode, the search.
    let isHomeBusy: Bool

    @ObservedObject private var selfUpdate = FlekSelfUpdate.shared
    @ObservedObject private var whatsNew = FlekWhatsNew.shared
    /// `isHomeBusy` as it is when the wait is over, rather than as it began.
    @State private var isBusyNow = false
    @State private var isWaiting = false
    /// What's New, with the notes it shows, while it is up.
    @State private var newRelease: FlekRelease?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isShown) {
                FlekSelfUpdateSheet()
            }
            // On a view of its own: one view presents one sheet.
            .background(
                Color.clear.sheet(item: $newRelease) { release in
                    FlekWhatsNewPage(release: release)
                        .onAppear { whatsNew.noteShown() }
                }
            )
            .onAppear {
                isBusyNow = isHomeBusy
                announceSoon()
            }
            .onChange(of: isHomeBusy) { isBusy in
                isBusyNow = isBusy
                announceSoon()
            }
            .onChange(of: selfUpdate.isUnannounced) { _ in announceSoon() }
            .onChange(of: whatsNew.isDue) { _ in announceSoon() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                announceSoon()
            }
            .onReceive(homeStateChanges) { _ in announceSoon() }
    }

    /// The last window going home, or closing.
    private var homeStateChanges: AnyPublisher<Bool, Never> {
        if #available(iOS 16.0, *) {
            return MultitaskDockManager.shared.$isHomeState.eraseToAnyPublisher()
        }
        return Empty().eraseToAnyPublisher()
    }

    /// After a moment, for what is closing to have gone, and for an app the
    /// user was about to open to have come up.
    private func announceSoon() {
        guard whatsNew.isDue || selfUpdate.isUnannounced, !isShown, newRelease == nil, !isWaiting else { return }
        isWaiting = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // With what is new, where that is still to be asked for, so that
            // the pop-up doesn't grow as it stands there. What's New without
            // its notes yet leaves the moment to the update's pop-up.
            var release: FlekRelease?
            if isHomeInFront {
                release = await whatsNew.releaseToShow()
                if release == nil {
                    await selfUpdate.loadNotes()
                }
            }
            isWaiting = false
            guard isHomeInFront, !isShown, newRelease == nil else { return }
            if let release {
                newRelease = release
            } else if selfUpdate.isUnannounced {
                isShown = true
            }
        }
    }

    /// Whether the home screen is what the user is looking at.
    @MainActor
    private var isHomeInFront: Bool {
        guard !isBusyNow, UIApplication.shared.applicationState == .active else { return false }
        if #available(iOS 16.0, *) {
            let windows = MultitaskDockManager.shared
            guard windows.apps.isEmpty || windows.isHomeState, !windows.isAppSwitcherOpen else { return false }
        }
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController
        return root != nil && root?.presentedViewController == nil
    }
}

// MARK: - Developer Mode

/// What the check for a newer FlekDeck found last, and a button to ask again
/// at once. Only a copy from FlekSt0re checks.
struct FlekSelfUpdateCheckRow: View {
    @ObservedObject private var selfUpdate = FlekSelfUpdate.shared
    @State private var isChecking = false

    private var status: String {
        guard FlekSelfUpdate.isFromFlekstore else { return "Doesn’t check: this copy isn’t from FlekSt0re" }
        guard let release = selfUpdate.release else { return "Never checked" }
        let when = selfUpdate.lastCheckedAt.map { " · \($0.formatted(.relative(presentation: .numeric)))" } ?? ""
        return "In the catalog: \(release.version)\(when)"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.app")
                .font(.system(size: 20))
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .background(Color.green)
                .cornerRadius(8)

            VStack(alignment: .leading, spacing: 2) {
                Text("FlekDeck Update")
                    .font(.body)
                Text(status)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if isChecking {
                ProgressView()
            } else if FlekSelfUpdate.isFromFlekstore {
                Button {
                    isChecking = true
                    Task { @MainActor in
                        await selfUpdate.check()
                        isChecking = false
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 18))
                        .foregroundColor(.blue)
                }
                .accessibilityLabel("Check Now")
            }
        }
        .padding(.vertical, 6)
    }
}

/// The preview's switch. The pop-up comes as the home screen is next in front.
struct FlekSelfUpdatePreviewToggle: View {
    @ObservedObject private var selfUpdate = FlekSelfUpdate.shared

    var body: some View {
        Toggle(isOn: $selfUpdate.isPreviewOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Preview FlekDeck Update")
                Text("Pretends \(FlekSelfUpdate.previewVersion) is out")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }
}
