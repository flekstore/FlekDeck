//
//  FlekUpdatesSection.swift
//  LiveContainerSwiftUI
//
//  The apps FlekSt0re has newer releases of, at the top of its list in the
//  Installer: each with the version it goes from and to and an Update button,
//  and Update All above them. Shown only while there is something to update.
//  A long press on a row skips that version.
//
//  Its title folds the rows away and brings them back, with the count beside
//  it to say what is folded; FlekDeck remembers which the user left it as.
//  Each installed copy of an app is a row of its own, by the version it is at.
//  It sits on a grey panel, so the apps to update read as one group, apart
//  from the store's own list of what it updated lately below it.
//

import SwiftUI

struct FlekUpdatesSection: View {
    let updates: [FlekAppUpdates.Update]
    let accent: Color
    /// Opens the app's page in the catalog.
    var onOpen: (FlekAppUpdates.Update) -> Void
    var onUpdate: (FlekAppUpdates.Update) -> Void
    var onUpdateAll: () -> Void
    var onSkip: (FlekAppUpdates.Update) -> Void

    @ObservedObject private var installQueue = LCInstallQueue.shared
    /// The rows folded away, from one launch to the next.
    @AppStorage("FlekUpdatesCollapsed") private var isCollapsed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
                        isCollapsed.toggle()
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("lc.flek.updates.title".loc)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.primary)
                        // Folded or not, so the title stays put.
                        Text(verbatim: "\(updates.count)")
                            .font(.system(size: 17, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // The title keeps its line; Update All gives way beside it.
                .layoutPriority(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue((isCollapsed ? "lc.flek.updates.collapsed" : "lc.flek.updates.expanded").loc)
                Spacer(minLength: 8)
                if waitingCount > 1 {
                    Button(action: onUpdateAll) {
                        Text("lc.flek.updates.updateAll".loc)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
            }
            // In line with the rows' icons.
            .padding(.horizontal, 8)
            .animation(.easeInOut(duration: 0.2), value: waitingCount > 1)

            if !isCollapsed {
                rows
            }
        }
        .padding(.horizontal, Self.panelInset)
        .padding(.top, 12)
        // Folded, the title sits in the middle of the panel.
        .padding(.bottom, isCollapsed ? 12 : Self.panelInset)
        .background(RoundedRectangle(cornerRadius: 22 + Self.panelInset, style: .continuous)
            .fill(Self.panelFill))
        .animation(.spring(response: 0.4, dampingFraction: 0.9), value: updates.map(\.id))
    }

    /// Between the panel's edge and the rows, whose corners (22) its own run
    /// alongside.
    private static let panelInset: CGFloat = 8

    /// Between the page and the rows in either mode, so the rows still read
    /// as cards on it: grey 5 in light, just off black in dark.
    private static let panelFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.075, green: 0.075, blue: 0.08, alpha: 1)
            : .systemGray5
    })

    private var rows: some View {
        ForEach(updates) { update in
            FlekUpdateRow(
                update: update,
                accent: accent,
                installState: item(for: update)?.installState,
                onOpen: { onOpen(update) },
                onUpdate: { onUpdate(update) },
                onCancel: {
                    if let item = item(for: update) {
                        installQueue.cancel(item)
                    }
                }
            )
            .contextMenu {
                Button {
                    onSkip(update)
                } label: {
                    Label("lc.flek.updates.skip".loc, systemImage: "forward.end")
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }

    private func item(for update: FlekAppUpdates.Update) -> InstallItem? {
        update.app.appInfo.relativeBundlePath.flatMap { installQueue.item(targeting: $0) }
    }

    /// The updates not under way yet, which Update All would start.
    private var waitingCount: Int {
        updates.filter { item(for: $0) == nil }.count
    }
}

private struct FlekUpdateRow: View {
    let update: FlekAppUpdates.Update
    let accent: Color
    var installState: FlekInstallState?
    var onOpen: () -> Void
    var onUpdate: () -> Void
    var onCancel: () -> Void

    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false

    private static let iconSize: CGFloat = 60
    private static let iconCorner: CGFloat = 14

    var body: some View {
        Button(action: onOpen) { rowContent }
            .buttonStyle(FlekUpdateRowPressStyle())
            .overlay(alignment: .trailing) { trailingSlot.padding(.trailing, 14) }
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            // The installed app's own icon, as the home screen shows it, with
            // the progress over it while the update runs, as on its icon there.
            ZStack {
                if let installState {
                    FlekInstallIcon(state: installState, size: Self.iconSize, corner: Self.iconCorner,
                                    image: update.app.appInfo.iconIsDarkIcon(darkModeIcon))
                        .transition(.opacity)
                } else {
                    Image(uiImage: update.app.appInfo.iconIsDarkIcon(darkModeIcon) ?? UIImage())
                        .resizable()
                        .scaledToFill()
                        .frame(width: Self.iconSize, height: Self.iconSize)
                        .clipShape(RoundedRectangle(cornerRadius: Self.iconCorner, style: .continuous))
                        .transition(.opacity)
                }
            }
            .frame(width: Self.iconSize, height: Self.iconSize)
            .animation(.easeInOut(duration: 0.2), value: installState == nil)

            VStack(alignment: .leading, spacing: 4) {
                Text(update.app.appInfo.displayName() ?? update.release.name)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(update.record.version) → \(update.release.version)")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)
            // Room for the button, which is overlaid on top.
            Color.clear.frame(width: FlekWordPill.width, height: 32)
        }
        .padding(.leading, 8).padding(.trailing, 14).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(Color(.secondarySystemGroupedBackground)))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var trailingSlot: some View {
        ZStack {
            if installState != nil {
                // An install can't be stopped halfway, so the queue ignores this
                // once the download is done.
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.7)))
            } else {
                Button(action: onUpdate) {
                    Text("lc.flek.updates.update".loc)
                        .textCase(.uppercase)
                        .font(FlekWordPill.font)
                        .lineLimit(1)
                        .minimumScaleFactor(FlekWordPill.minimumScale)
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, FlekWordPill.padding)
                        .frame(width: FlekWordPill.width, height: FlekWordPill.height)
                        .background(Capsule().fill(accent))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
        }
        .frame(width: FlekWordPill.width, height: 32, alignment: .trailing)
        .animation(.spring(response: 0.34, dampingFraction: 0.72), value: installState == nil)
    }
}

/// The same brief dim-and-settle as a catalog row.
private struct FlekUpdateRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}
