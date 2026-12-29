//
//  FlekVersionHistoryView.swift
//  LiveContainerSwiftUI
//
//  Version History: what was new in the FlekDeck installed and in each version
//  before it, a card for each. Opened at the bottom of Settings, right above
//  the version it goes up to, in every copy of FlekDeck.
//
//  The words are those of the releases on GitHub (FlekReleases). A version
//  newer than the one installed isn't here: see FlekSelfUpdateView.
//

import SwiftUI

struct FlekVersionHistoryPage: View {
    @ObservedObject private var releases = FlekReleases.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                ForEach(releases.upToInstalled) { release in
                    FlekVersionCard(release: release, isAnswered: !releases.all.isEmpty)
                }
                if releases.all.isEmpty {
                    status
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: releases.all)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: FlekReadableColumn.width)
            .frame(maxWidth: .infinity)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { Text("lc.flek.versionHistory".loc).font(.headline) } }
        .task {
            await releases.load()
        }
    }

    /// Under the installed version's name, while that is all there is.
    @ViewBuilder
    private var status: some View {
        if releases.isLoading {
            ProgressView()
                .padding(.top, 16)
        } else if releases.hasFailed {
            VStack(spacing: 12) {
                Text("lc.flek.versionHistory.loadFailed".loc)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await releases.load() }
                } label: {
                    Text("lc.flek.retry".loc)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 20)
                        .frame(height: 38)
                        .background(Capsule().fill(Color(UIColor.secondarySystemGroupedBackground)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 8)
        }
    }
}

/// One version: folded, it names the first few changes; a tap unfolds the rest.
private struct FlekVersionCard: View {
    /// How many changes it names while folded.
    private static let highlightCount = 3
    /// Notes of no more lines than this are shown whole: folded, they would be
    /// no shorter.
    private static let briefCount = 4
    private static let margin: CGFloat = 18
    /// What goes is out of the way before what takes its place comes: they
    /// are lines of text in the same spot.
    private static let exchange = AnyTransition.asymmetric(
        insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.1)),
        removal: .opacity.animation(.easeOut(duration: 0.1)))

    let release: FlekRelease
    /// Whether the releases are known, and so whether one without notes has
    /// none.
    let isAnswered: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isUnfolded = false

    var body: some View {
        let notes = FlekReleaseNote.notes(from: release.notes)
        let folds = notes.count > Self.briefCount
        VStack(alignment: .leading, spacing: 0) {
            if folds {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                        isUnfolded.toggle()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        header(folds: true)
                        if !isUnfolded {
                            highlights(of: notes)
                                .transition(Self.exchange)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(FlekCardPressStyle())
            } else {
                header(folds: false)
            }

            if notes.isEmpty, isAnswered {
                Text("lc.flek.versionHistory.noNotes".loc)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            } else if isUnfolded || !folds {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(notes) { note in
                        FlekReleaseNoteRow(note: note)
                    }
                }
                .transition(Self.exchange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Self.margin)
        .background(FlekSetupCardBackground())
        // What is still longer than the card on its way open or closed.
        .clipShape(RoundedRectangle(cornerRadius: FlekSetupCardBackground.cornerRadius, style: .continuous))
    }

    private func header(folds: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: release.version)
                .font(.system(size: 20, weight: .bold))
            if release.version == FlekSelfUpdate.installedVersion {
                Text("lc.flek.installed".loc)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color(UIColor.tertiarySystemFill)))
            }
            Spacer(minLength: 12)
            if let date = FSCatalogFormat.date(release.date) {
                Text(date)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            if folds {
                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(UIColor.tertiaryLabel))
                    .rotationEffect(.degrees(isUnfolded ? -180 : 0))
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(.isHeader)
    }

    /// The first few changes by name, and how many more there are. Notes with
    /// nothing named begin as they are.
    private func highlights(of notes: [FlekReleaseNote]) -> some View {
        let names = FlekReleaseNote.changeNames(in: notes)
        // The line that says there is one more could as well be that one.
        let shown = names.count > Self.highlightCount + 1 ? Self.highlightCount : names.count
        return VStack(alignment: .leading, spacing: 4) {
            if names.isEmpty {
                Text(emphasizing: notes.first { $0.kind == .text }?.text ?? "")
                    .lineLimit(3)
            }
            ForEach(Array(names.prefix(shown).enumerated()), id: \.offset) { _, name in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "•")
                        .accessibilityHidden(true)
                    Text(emphasizing: name)
                        .lineLimit(1)
                }
            }
            if names.count > shown {
                Text(String(format: "lc.flek.versionHistory.more %lld".loc, names.count - shown))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .font(.system(size: 15))
        .foregroundStyle(.secondary)
        .padding(.top, 8)
    }
}

/// A line of a release's notes, here and on the page of an update.
struct FlekReleaseNoteRow: View {
    let note: FlekReleaseNote

    var body: some View {
        switch note.kind {
        case .heading:
            Text(emphasizing: note.text)
                .font(.system(size: 17, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, note.id == 0 ? 14 : 22)
                .accessibilityAddTraits(.isHeader)
        case .change:
            Text(emphasizing: note.text)
                .font(.system(size: 15, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
        case .bullet:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "•")
                    .accessibilityHidden(true)
                Text(emphasizing: note.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 15))
            .foregroundStyle(.secondary)
            .padding(.top, 4)
        case .text:
            Text(emphasizing: note.text)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, note.id == 0 ? 10 : 3)
        }
    }
}
