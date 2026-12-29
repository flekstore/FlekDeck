//
//  FlekLanguageView.swift
//  LiveContainerSwiftUI
//
//  The language FlekDeck shows itself in, picked in its own settings.
//
//  iOS keeps the language picked for one app under that app in the Settings
//  app, as AppleLanguages in the app's own preferences. This page writes the
//  same value, so the two places always agree. iOS reads it as FlekDeck
//  starts, so a new language shows once FlekDeck has been opened again.
//
//  The widget and LiveProcess, which runs the apps opened in windows, have
//  preferences of their own and never see FlekDeck's, so the language is
//  handed to them as well: to the widget in its app list, to LiveProcess in
//  the app group (Localization.m reads it there).
//

import SwiftUI
import UIKit

enum FlekAppLanguage {
    /// Where the app group carries the language picked for FlekDeck, for
    /// LiveProcess. Nothing there while FlekDeck follows the device.
    static let sharedKey = "FlekAppLanguage"

    /// The languages FlekDeck has its strings in, as language folder names.
    /// The folders that only hold permission texts (pt_PT, zh_CN and the
    /// like) are left out.
    static let available: [String] = {
        let bundle = Bundle.main
        return bundle.localizations.filter { language in
            language != "Base" &&
                bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil,
                            forLocalization: language) != nil
        }
    }()

    /// The language picked for FlekDeck, here or under FlekDeck in the
    /// Settings app, as one of `available`; nil while it follows the device.
    static var chosen: String? {
        // FlekDeck's own preferences alone: UserDefaults would fall through to
        // the device's languages when FlekDeck has none of its own.
        guard let picked = (CFPreferencesCopyValue("AppleLanguages" as CFString,
                                                   kCFPreferencesCurrentApplication,
                                                   kCFPreferencesCurrentUser,
                                                   kCFPreferencesAnyHost) as? [String])?.first else {
            return nil
        }
        return Bundle.preferredLocalizations(from: available, forPreferences: [picked]).first
    }

    /// The language FlekDeck shows now: the one iOS settled on as it started,
    /// or the one picked on the welcome screen since.
    static var shown: String {
        FlekSwitchedLanguageBundle.language ?? Bundle.main.preferredLocalizations.first ?? "en"
    }

    /// The device's languages that FlekDeck has, in the device's order,
    /// starting with the one FlekDeck follows: what the welcome screen suggests.
    static var suggested: [String] {
        let device = CFPreferencesCopyValue("AppleLanguages" as CFString,
                                            kCFPreferencesAnyApplication,
                                            kCFPreferencesCurrentUser,
                                            kCFPreferencesAnyHost) as? [String] ?? Locale.preferredLanguages
        var languages = [deviceLanguage]
        for preference in device {
            // Only a match on the language itself: iOS falls back to English
            // for a language FlekDeck doesn't have, which isn't a suggestion.
            guard let match = Bundle.preferredLocalizations(from: available, forPreferences: [preference]).first,
                  baseLanguage(match) == baseLanguage(preference),
                  !languages.contains(match) else {
                continue
            }
            languages.append(match)
        }
        return languages
    }

    private static func baseLanguage(_ identifier: String) -> Substring {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? Substring(identifier)
    }

    /// Shows `language` from now on, without waiting for FlekDeck to start
    /// again: for the welcome screen, before the rest of FlekDeck is drawn.
    /// Strings already read stay as they are.
    static func showNow(_ language: String) {
        guard language != shown,
              let folder = Bundle.main.path(forResource: language, ofType: "lproj"),
              let strings = Bundle(path: folder) else {
            return
        }
        FlekSwitchedLanguageBundle.language = language
        FlekSwitchedLanguageBundle.strings = strings
        object_setClass(Bundle.main, FlekSwitchedLanguageBundle.self)
    }

    /// One string as `language` has it, whatever FlekDeck shows: the welcome
    /// screen's own words follow the language being picked.
    static func string(_ key: String, in language: String) -> String {
        let strings: Bundle?
        if let cached = previewBundles[language] {
            strings = cached
        } else {
            strings = Bundle.main.path(forResource: language, ofType: "lproj").flatMap { Bundle(path: $0) }
            previewBundles[language] = strings
        }
        guard let value = strings?.localizedString(forKey: key, value: nil, table: nil), value != key else {
            return key.loc
        }
        return value
    }

    private static var previewBundles: [String: Bundle?] = [:]

    /// The language FlekDeck shows when it follows the device.
    static var deviceLanguage: String {
        let device = CFPreferencesCopyValue("AppleLanguages" as CFString,
                                            kCFPreferencesAnyApplication,
                                            kCFPreferencesCurrentUser,
                                            kCFPreferencesAnyHost) as? [String]
        return Bundle.preferredLocalizations(from: available, forPreferences: device ?? Locale.preferredLanguages).first ?? "en"
    }

    /// Picks the language FlekDeck starts in from now on; nil to follow the
    /// device again.
    static func choose(_ language: String?) {
        if let language {
            UserDefaults.standard.set([language], forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
        // Written out now: FlekDeck may be closed straight after.
        UserDefaults.standard.synchronize()
        shareChoice()
    }

    /// Hands the language picked for FlekDeck to LiveProcess. Also run as
    /// FlekDeck starts, for one picked in the Settings app since, which iOS
    /// applies by closing FlekDeck.
    static func shareChoice() {
        let shared = LCUtils.appGroupUserDefault
        let language = chosen
        guard shared.string(forKey: sharedKey) != language else { return }
        if let language {
            shared.set(language, forKey: sharedKey)
        } else {
            shared.removeObject(forKey: sharedKey)
        }
        shared.synchronize()
    }

    /// The language's name for itself: Deutsch, 日本語.
    static func ownName(_ language: String) -> String {
        name(of: language, in: language)
    }

    /// The language's name in the language FlekDeck shows now.
    static func shownName(_ language: String) -> String {
        name(of: language, in: shown)
    }

    /// The language's name in `nameLanguage`.
    static func name(of language: String, in nameLanguage: String) -> String {
        let locale = Locale(identifier: nameLanguage)
        guard let name = locale.localizedString(forIdentifier: language), let first = name.first else {
            return language
        }
        // Only the first letter, as iOS writes them: "Norsk bokmål".
        return String(first).uppercased(with: locale) + name.dropFirst()
    }
}

struct FlekLanguageView: View {
    @State private var chosen = FlekAppLanguage.chosen
    /// The language FlekDeck will start in, once it differs from the one shown.
    @State private var pendingLanguage: String?

    /// In the order of their names in the language FlekDeck shows.
    private let languages = FlekAppLanguage.available.sorted {
        FlekAppLanguage.shownName($0).localizedStandardCompare(FlekAppLanguage.shownName($1)) == .orderedAscending
    }

    var body: some View {
        Form {
            Section {
                row(nil,
                    title: String(format: "lc.flek.language.device %@".loc, UIDevice.current.model),
                    subtitle: FlekAppLanguage.shownName(FlekAppLanguage.deviceLanguage))
            }
            Section {
                ForEach(languages, id: \.self) { language in
                    let ownName = FlekAppLanguage.ownName(language)
                    let shownName = FlekAppLanguage.shownName(language)
                    row(language, title: ownName, subtitle: shownName == ownName ? nil : shownName)
                }
            } footer: {
                Text("lc.flek.language.footer".loc)
            }
        }
        .navigationTitle("lc.common.language".loc)
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "lc.flek.language.restartTitle".loc,
            isPresented: Binding(get: { pendingLanguage != nil }, set: { if !$0 { pendingLanguage = nil } }),
            presenting: pendingLanguage
        ) { _ in
            Button("lc.flek.selfUpdate.later".loc, role: .cancel) {}
            Button("lc.flek.language.close".loc) {
                Self.closeFlekDeck()
            }
        } message: { language in
            Text(String(format: "lc.flek.language.restartMessage %@".loc, FlekAppLanguage.ownName(language)))
        }
    }

    private func row(_ language: String?, title: String, subtitle: String?) -> some View {
        Button {
            guard language != chosen else { return }
            FlekAppLanguage.choose(language)
            chosen = language
            // Asked only where FlekDeck would then start in another language
            // than the one it shows: back to the device's English from English,
            // say, needs nothing.
            let next = language ?? FlekAppLanguage.deviceLanguage
            pendingLanguage = next == FlekAppLanguage.shown ? nil : next
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundColor(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                if language == chosen {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
    }

    /// Sends FlekDeck to the Home Screen and closes it, so that it opens in
    /// the new language when next tapped. iOS has no way for an app to start
    /// itself again.
    private static func closeFlekDeck() {
        let suspend = #selector(NSXPCConnection.suspend)
        if UIApplication.shared.responds(to: suspend) {
            _ = UIApplication.shared.perform(suspend)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            exit(0)
        }
    }
}

/// The class FlekDeck's main bundle takes once a language is picked on the
/// welcome screen, so that it shows at once rather than after a restart. Every
/// string FlekDeck reads goes through the main bundle, Objective-C ones too
/// (lcMainBundle is the same object), so they all come from the picked
/// language's folder for the rest of the run. Next time, iOS starts FlekDeck in
/// that language by itself.
final class FlekSwitchedLanguageBundle: Bundle, @unchecked Sendable {
    static var language: String?
    static var strings: Bundle?

    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        guard let strings = Self.strings else {
            return super.localizedString(forKey: key, value: value, table: tableName)
        }
        return strings.localizedString(forKey: key, value: value, table: tableName)
    }
}
