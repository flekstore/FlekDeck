//
//  FlekLanguageWelcomeView.swift
//  LiveContainerSwiftUI
//
//  The first thing a new FlekDeck shows: which language it is to be in, the
//  device's own already picked. Its own words switch to each language as it
//  is tapped, so they can be read in it, and the one picked shows at once:
//  FlekDeck's home screen is only drawn after it (LCTabView).
//
//  The choice is the one FlekDeck's Settings → Language makes
//  (FlekLanguageView.swift), so it shows there and under FlekDeck in the
//  Settings app too. The device's language is kept as no choice at all, so
//  that FlekDeck goes on following the device.
//

import SwiftUI

enum FlekLanguageWelcome {
    private static let pendingKey = "FlekLanguageWelcomePending"
    private static let doneKey = "FlekLanguageWelcomeDone"

    /// Whether the welcome screen is to show: on FlekDeck's first start, and
    /// on every start after it until a language has been picked there. A
    /// FlekDeck used before there was one never shows it.
    static func isDue() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: doneKey) {
            return false
        }
        // Set on the first start by every version (LCTabView), straight
        // after this is asked.
        if !defaults.bool(forKey: LCTabView.didSetupRepositoriesKey) {
            defaults.set(true, forKey: pendingKey)
        }
        return defaults.bool(forKey: pendingKey)
    }

    static func markDone() {
        UserDefaults.standard.set(true, forKey: doneKey)
        UserDefaults.standard.removeObject(forKey: pendingKey)
    }

    /// For Developer Mode: shows the welcome screen again on the next start.
    static func showAgain() {
        UserDefaults.standard.removeObject(forKey: doneKey)
        UserDefaults.standard.set(true, forKey: pendingKey)
    }
}

struct FlekLanguageWelcomeView: View {
    /// Called once a language is picked, with FlekDeck already showing it.
    let onDone: () -> Void

    /// The device's language, unless one was picked for FlekDeck under it in
    /// the Settings app before it was first opened.
    @State private var selected = FlekAppLanguage.chosen ?? FlekAppLanguage.deviceLanguage

    private let suggested: [String]
    /// The rest, in the order of their own names, which don't change as
    /// languages are tapped.
    private let others: [String]

    init(onDone: @escaping () -> Void) {
        self.onDone = onDone
        var suggested = FlekAppLanguage.suggested
        if let chosen = FlekAppLanguage.chosen, !suggested.contains(chosen) {
            suggested.insert(chosen, at: 0)
        }
        self.suggested = suggested
        others = FlekAppLanguage.available
            .filter { !suggested.contains($0) }
            .sorted {
                FlekAppLanguage.ownName($0).localizedStandardCompare(FlekAppLanguage.ownName($1)) == .orderedAscending
            }
    }

    var body: some View {
        List {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            Section {
                ForEach(suggested, id: \.self, content: row)
            } header: {
                Text(words("lc.flek.welcome.language.suggested"))
            }
            if !others.isEmpty {
                Section {
                    ForEach(others, id: \.self, content: row)
                } header: {
                    Text(words("lc.flek.welcome.language.other"))
                }
            }
        }
        .listStyle(.insetGrouped)
        // As wide as a sheet on an iPad, not the whole screen.
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            continueBar
        }
        .animation(.easeInOut(duration: 0.2), value: selected)
    }

    private var header: some View {
        VStack(spacing: 14) {
            globeTile
                .padding(.bottom, 6)
            Text(words("lc.flek.welcome.language.title"))
                .font(.largeTitle.bold())
                .id("title-\(selected)")
                .transition(.opacity)
            Text(words("lc.flek.welcome.language.subtitle"))
                .font(.body)
                .foregroundColor(.secondary)
                .id("subtitle-\(selected)")
                .transition(.opacity)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
        .padding(.bottom, 12)
        .padding(.horizontal, 12)
    }

    /// The globe on a tile like those of FlekDeck's Settings, larger.
    private var globeTile: some View {
        let tile = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return Image(systemName: "globe")
            .font(.system(size: 50, weight: .regular))
            .foregroundStyle(.white)
            .frame(width: 92, height: 92)
            .background(
                tile.fill(LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 1.0), .indigo],
                                         startPoint: .top, endPoint: .bottom))
                    .overlay(
                        tile.fill(LinearGradient(colors: [Color.white.opacity(0.35), Color.white.opacity(0)],
                                                 startPoint: .top, endPoint: .center))
                    )
            )
            .shadow(color: Color.indigo.opacity(0.3), radius: 12, y: 6)
            .accessibilityHidden(true)
    }

    private func row(_ language: String) -> some View {
        let ownName = FlekAppLanguage.ownName(language)
        // The language's name in the one picked, as the rest of the screen.
        let pickedName = FlekAppLanguage.name(of: language, in: selected)
        let isSelected = language == selected
        return Button {
            selected = language
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ownName)
                        .foregroundColor(.primary)
                    if pickedName != ownName {
                        Text(pickedName)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .transition(.opacity)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var continueBar: some View {
        Button(action: finish) {
            Text(words("lc.common.continue"))
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .id("continue-\(selected)")
                .transition(.opacity)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .frame(maxWidth: 480)
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    /// The screen's own words, in the language picked so far.
    private func words(_ key: String) -> String {
        FlekAppLanguage.string(key, in: selected)
    }

    private func finish() {
        // The device's language is left as no choice, so FlekDeck goes on
        // following the device should its language change.
        FlekAppLanguage.choose(selected == FlekAppLanguage.deviceLanguage ? nil : selected)
        FlekAppLanguage.showNow(selected)
        FlekLanguageWelcome.markDone()
        onDone()
    }
}
