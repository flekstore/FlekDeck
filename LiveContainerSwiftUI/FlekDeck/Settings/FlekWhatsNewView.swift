//
//  FlekWhatsNewView.swift
//  LiveContainerSwiftUI
//
//  What is new in the FlekDeck just installed: the page the home screen puts
//  up once after an update (FlekWhatsNew, FlekSelfUpdateAnnouncement), and
//  Developer Mode's way to see it.
//

import SwiftUI

/// Everything that is new in this version, over the button that goes on to
/// FlekDeck.
struct FlekWhatsNewPage: View {
    let release: FlekRelease

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                FlekSelfUpdateIcon(size: 84)
                Text("lc.flek.selfUpdate.whatsNew".loc)
                    .font(.system(size: 26, weight: .bold))
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: "FlekDeck \(release.version)")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                notes
                    .padding(.top, 24)
            }
            .padding(.horizontal, 16)
            .padding(.top, 36)
            .padding(.bottom, 24)
            .frame(maxWidth: FlekReadableColumn.width)
            .frame(maxWidth: .infinity)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(FlekReleaseNote.notes(from: release.notes)) { note in
                FlekReleaseNoteRow(note: note)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        // Less above: the first line brings space of its own.
        .padding(.top, 6)
        .padding(.bottom, 18)
        .background(FlekSetupCardBackground())
    }

    /// The button, always at hand. The notes fade out beneath.
    private var footer: some View {
        Button {
            dismiss()
        } label: {
            Text("lc.common.continue".loc)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(Capsule().fill(Color.accentColor))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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

// MARK: - Developer Mode

/// Puts What's New up as after an update, the next time the home screen is
/// in front: with this version's notes, or the latest release's where this
/// one has none yet.
struct FlekWhatsNewPreviewButton: View {
    @ObservedObject private var whatsNew = FlekWhatsNew.shared

    var body: some View {
        Button {
            whatsNew.preview()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("Preview What’s New")
                Text(whatsNew.isPreviewRequested ? "Go to the Home Screen to see it" : "Shows it as after an update")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }
}
