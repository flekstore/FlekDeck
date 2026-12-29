//
//  FlekCatalogRecord.swift
//  LiveContainerSwiftUI
//
//  Where an installed app came from in FlekSt0re's catalog, kept with the app
//  in its LCAppInfo.plist beside its other settings. Nothing else on the
//  device ties an installed bundle to its catalog entry: the catalog gives no
//  bundle IDs, and an app's name is no key.
//
//  Written by the catalog install that brought the app, and by nothing else.
//  A new bundle's LCAppInfo.plist starts empty and a replacement copies only
//  the settings it lists, so a copy installed over it from a file, a link or
//  another source drops the record: it may no longer be the catalog's build.
//

import Foundation

/// What a catalog install carries through the install queue, to be kept as
/// the app's record once the install has succeeded.
struct FlekCatalogRef: Equatable {
    let appID: Int
    let version: String
    /// The catalog's "Updated" date for that version, as the catalog wrote it.
    let date: String?
    let name: String
    let icon: String
    /// An older version chosen on the app's page (FlekAppVersions), whose
    /// link is that version's own: recorded as it is, never moved on to the
    /// newest version the catalog has (`FlekAppUpdates.freshest`).
    let isExactVersion: Bool
    /// The catalog's own link for the app, where the download's is an older
    /// version's: kept as the record's link instead, as updates are found
    /// beside it and the app's page is opened with it, and the older file
    /// has the newest one's name.
    let catalogLink: String?
    /// The catalog's latest as an older version was chosen in its place, which
    /// is the copy's update from the start (`FlekAppUpdates.noteInstalled`).
    let latest: String?

    init(appID: Int, version: String, date: String?, name: String, icon: String,
         isExactVersion: Bool = false, catalogLink: String? = nil, latest: String? = nil) {
        self.appID = appID
        self.version = version
        self.date = date
        self.name = name
        self.icon = icon
        self.isExactVersion = isExactVersion
        self.catalogLink = catalogLink
        self.latest = latest
    }

    /// From one of FlekSt0re's rows. A custom source's `app_id` is only the
    /// app's place in that source's catalog, which says nothing a day later.
    init(flekstoreRow app: FSAppModel) {
        self.init(appID: app.app_id, version: app.app_version, date: nil,
                  name: app.app_name, icon: app.app_icon)
    }
}

struct FlekCatalogRecord: Equatable {
    static let infoKey = "FlekCatalog"
    /// The only source kept for now. A custom source would be told apart by its
    /// address, and its apps by bundle ID.
    static let flekstore = "flekstore"

    let source: String
    let appID: Int
    let version: String
    let date: String?
    /// The link the app was downloaded from, or the catalog's own for an
    /// older version (`FlekCatalogRef.catalogLink`).
    let installURL: String
    let name: String
    let icon: String
    let installedAt: Date

    init(ref: FlekCatalogRef, installURL: String, installedAt: Date = Date()) {
        source = Self.flekstore
        appID = ref.appID
        version = ref.version
        date = ref.date
        self.installURL = installURL
        name = ref.name
        icon = ref.icon
        self.installedAt = installedAt
    }

    init?(plist: Any?) {
        guard let dictionary = plist as? [String: Any],
              let source = dictionary["source"] as? String,
              let appID = (dictionary["appID"] as? NSNumber)?.intValue,
              let version = dictionary["version"] as? String else { return nil }
        self.source = source
        self.appID = appID
        self.version = version
        date = dictionary["date"] as? String
        installURL = dictionary["installURL"] as? String ?? ""
        name = dictionary["name"] as? String ?? ""
        icon = dictionary["icon"] as? String ?? ""
        installedAt = dictionary["installedAt"] as? Date ?? .distantPast
    }

    /// Plist types only, as LCAppInfo.plist is written as a binary plist.
    var plist: [String: Any] {
        var dictionary: [String: Any] = [
            "source": source,
            "appID": appID,
            "version": version,
            "installURL": installURL,
            "name": name,
            "icon": icon,
            "installedAt": installedAt,
        ]
        if let date {
            dictionary["date"] = date
        }
        return dictionary
    }

    var isFlekstore: Bool { source == Self.flekstore }
}

extension LCAppInfo {
    /// Where FlekSt0re's catalog has this app, if it was installed from there.
    var flekCatalogRecord: FlekCatalogRecord? {
        FlekCatalogRecord(plist: info()?[FlekCatalogRecord.infoKey])
    }

    /// Sets the record, or drops it for nil. Kept by the next save.
    func setFlekCatalogRecord(_ record: FlekCatalogRecord?) {
        info()?[FlekCatalogRecord.infoKey] = record?.plist
    }

    private static let flekUpdateBadgeKey = "FlekUpdateBadge"

    /// Whether this app's own icon has a badge while an update of it is
    /// waiting, as chosen in its settings. Off unless chosen: the Installer's
    /// count covers every app.
    var flekUpdateBadge: Bool {
        get { (info()?[Self.flekUpdateBadgeKey] as? NSNumber)?.boolValue ?? false }
        set {
            if newValue {
                info()?[Self.flekUpdateBadgeKey] = true
            } else {
                info()?.removeObject(forKey: Self.flekUpdateBadgeKey)
            }
            save()
        }
    }
}

/// How catalog versions compare. Most are dotted numbers ("26.46.72"). A
/// modified app's carry the tweak's version in brackets after the app's
/// ("457.0 (7.2)"), and a tweak update may change the part in brackets alone.
enum FlekCatalogVersion {
    /// Whether `latest` is a newer release than `installed`. One that reads as
    /// lower is a rollback, and is not offered. One that can't be read as
    /// numbers counts as newer as soon as it differs.
    static func isNewer(_ latest: String, than installed: String) -> Bool {
        let new = latest.trimmingCharacters(in: .whitespacesAndNewlines)
        let old = installed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty, new.caseInsensitiveCompare(old) != .orderedSame else { return false }
        guard let newParts = parts(of: new), let oldParts = parts(of: old) else { return true }
        return compare(newParts, oldParts) == .orderedDescending
    }

    /// "457.0 (7.2)" as [[457, 0], [7, 2]], "1.24.0" as [[1, 24, 0]]; nil for
    /// any other shape.
    static func parts(of version: String) -> [[Int]]? {
        let range = NSRange(version.startIndex..., in: version)
        guard let match = pattern.firstMatch(in: version, range: range) else { return nil }
        var groups: [[Int]] = []
        for index in 1 ..< match.numberOfRanges {
            guard let groupRange = Range(match.range(at: index), in: version) else { continue }
            let numbers = version[groupRange].split(separator: ".").map { Int($0) }
            // A number too long for an Int is no version anyone compares.
            guard numbers.allSatisfy({ $0 != nil }) else { return nil }
            groups.append(numbers.compactMap { $0 })
        }
        return groups
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"^[vV]?(\d+(?:\.\d+)*)(?:\s*\(\s*[vV]?(\d+(?:\.\d+)*)\s*\))?$"#)

    /// Group by group, then number by number; a missing number counts as 0, so
    /// "1.2" and "1.2.0" are the same release.
    private static func compare(_ lhs: [[Int]], _ rhs: [[Int]]) -> ComparisonResult {
        for group in 0 ..< max(lhs.count, rhs.count) {
            let left = group < lhs.count ? lhs[group] : []
            let right = group < rhs.count ? rhs[group] : []
            for position in 0 ..< max(left.count, right.count) {
                let a = position < left.count ? left[position] : 0
                let b = position < right.count ? right[position] : 0
                if a != b {
                    return a < b ? .orderedAscending : .orderedDescending
                }
            }
        }
        return .orderedSame
    }
}
