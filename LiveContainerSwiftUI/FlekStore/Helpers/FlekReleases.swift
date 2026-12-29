//
//  FlekReleases.swift
//  LiveContainerSwiftUI
//
//  The versions of FlekDeck there have been, and what was new in each, from
//  the notes of its releases on GitHub. For the version history in Settings,
//  and for the notice of an update (FlekSelfUpdate).
//
//  Asked for only as they are shown. The answer is kept, so that the history
//  is there at once the next time, and with no network.
//

import Foundation

struct FlekRelease: Codable, Equatable, Identifiable {
    /// "0.4.0", however it was tagged.
    var version: String
    /// What is new in it, in GitHub's Markdown.
    var notes: String?
    /// When the notes came out, as GitHub wrote it.
    var date: String?

    var id: String { version }

    /// A release's tag as its version: "v.0.3.0", as they are tagged, is "0.3.0".
    static func version(fromTag tag: String) -> String {
        String(tag.trimmingCharacters(in: .whitespacesAndNewlines).drop { !$0.isNumber })
    }

    /// Whether `version` is newer than `other`. Only where both read as
    /// numbers: anything else would be newer for not being spelled the same.
    static func isNewer(_ version: String, than other: String) -> Bool {
        guard FlekCatalogVersion.parts(of: version) != nil,
              FlekCatalogVersion.parts(of: other) != nil else { return false }
        return FlekCatalogVersion.isNewer(version, than: other)
    }
}

final class FlekReleases: ObservableObject {
    static let shared = FlekReleases()

    private static let repository = "flekstore/FlekDeck"

    /// Every release there is, the newest first, as GitHub last said.
    @Published private(set) var all: [FlekRelease]
    @Published private(set) var isLoading = false
    /// Whether the last try got no answer.
    @Published private(set) var hasFailed = false

    /// The request under way, for whoever asks meanwhile to wait on too.
    private var request: Task<Void, Never>?

    private init() {
        all = Self.file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([FlekRelease].self, from: $0) } ?? []
    }

    /// The version installed and those before it, the newest first. The one
    /// installed is there even where GitHub has nothing on it yet. A newer one
    /// is not: telling of it is for FlekSelfUpdate, in the copies that are to
    /// know.
    var upToInstalled: [FlekRelease] {
        let installed = FlekSelfUpdate.installedVersion
        let past = all.filter { !FlekRelease.isNewer($0.version, than: installed) }
        if let newest = past.first, !FlekRelease.isNewer(installed, than: newest.version) { return past }
        return [FlekRelease(version: installed)] + past
    }

    /// Asks GitHub. Where it gives no answer, what is known stays.
    @MainActor
    func load() async {
        if request == nil {
            isLoading = true
            request = Task { @MainActor [self] in
                let answer = await Self.ask()
                if let answer { keep(answer) }
                hasFailed = answer == nil
                isLoading = false
                request = nil
            }
        }
        await request?.value
    }

    // MARK: Asking

    private struct Answer: Decodable {
        let tag_name: String
        let published_at: String?
        let body: String?

        var release: FlekRelease {
            let notes = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return FlekRelease(version: FlekRelease.version(fromTag: tag_name),
                               notes: notes.isEmpty ? nil : notes, date: published_at)
        }
    }

    /// As many as GitHub gives at once, which is years of them. Only those
    /// tagged with a version.
    private static func ask() async -> [FlekRelease]? {
        let answer = await FlekSelfUpdate.answer(
            [Answer].self, from: "https://api.github.com/repos/\(repository)/releases?per_page=100")
        return answer?.map(\.release)
            .filter { FlekCatalogVersion.parts(of: $0.version) != nil }
            .sorted { FlekRelease.isNewer($0.version, than: $1.version) }
    }

    // MARK: Keeping

    private static let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("FlekReleases.json")

    private func keep(_ releases: [FlekRelease]) {
        guard releases != all else { return }
        all = releases
        guard let file = Self.file, let data = try? JSONEncoder().encode(releases) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

// MARK: - Release notes

/// A line of a release's notes, as GitHub has them. Only what the notes are
/// written with is told apart: headings, a change's name in bold on a line of
/// its own, bullets and paragraphs.
struct FlekReleaseNote: Identifiable, Equatable {
    enum Kind { case heading, change, bullet, text }

    let id: Int
    let kind: Kind
    /// What is left to read once the marks are off, inline Markdown included.
    let text: String

    static func notes(from markdown: String?) -> [FlekReleaseNote] {
        guard let markdown else { return [] }
        var notes: [FlekReleaseNote] = []
        for line in markdown.components(separatedBy: .newlines) {
            guard let (kind, text) = read(line) else { continue }
            // Notes that begin with "What's New" are shown under a title that
            // says so already.
            if notes.isEmpty, kind == .heading,
               text.range(of: #"^what\W?s new\W*$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                continue
            }
            notes.append(FlekReleaseNote(id: notes.count, kind: kind, text: text))
        }
        return notes
    }

    /// The changes by name, for where there is no room for all of it: those in
    /// bold, or else the bullets.
    static func changeNames(in notes: [FlekReleaseNote]) -> [String] {
        let changes = notes.filter { $0.kind == .change }
        return (changes.isEmpty ? notes.filter { $0.kind == .bullet } : changes).map(\.text)
    }

    private static func read(_ line: String) -> (Kind, String)? {
        // Pictures and HTML have no place here, and a quote reads as its text.
        var text = line
        for mark in [#"!\[[^\]]*\]\([^)]*\)"#, #"<[^>]+>"#, #"^\s*(>\s*)+"#] {
            text = text.replacingOccurrences(of: mark, with: "", options: .regularExpression)
        }
        text = text.trimmingCharacters(in: .whitespaces)
        // A rule, a callout's label, or what GitHub adds to notes it wrote.
        guard text.contains(where: { $0.isLetter || $0.isNumber }),
              text.range(of: #"^\[![A-Z]+\]$"#, options: .regularExpression) == nil,
              !text.hasPrefix("**Full Changelog**") else { return nil }

        if let heading = text.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
            return (.heading, plain(String(text[heading.upperBound...])))
        }
        if let bullet = text.range(of: #"^[•*+-]\s+"#, options: .regularExpression) {
            return (.bullet, String(text[bullet.upperBound...]))
        }
        if text.range(of: #"^\*\*[^*]+\*\*:?$"#, options: .regularExpression) != nil {
            return (.change, plain(text))
        }
        return (.text, text)
    }

    /// Without the bold marks, for what is drawn bold anyway.
    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "")
    }
}
