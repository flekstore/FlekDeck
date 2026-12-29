//
//  FSAppVersion.swift
//  LiveContainerSwiftUI
//
//  One of the older versions FlekSt0re keeps of an app, from
//  `GET <FlekStoreAPI.versionsBase>/app-versions/{app_id}`: what the app
//  page's version menu offers besides the catalog's own, the latest. An app
//  with none gives an empty list.
//
//  Installing one is a Premium feature. Its download link is asked for by the
//  version's ID and the device's number, and the server answers 403 without
//  Premium: see FlekAppVersions.
//

import Foundation

struct FSAppVersion: Decodable, Identifiable, Equatable {
    /// The server's ID for this version, which its link is asked for by. Sent
    /// as text ("8"); a number is read as well.
    let id: String
    let appID: Int?
    let version: String
    /// Bytes. Sent as text; a number is read as well.
    let size: Int64?
    /// When the server got this version: ISO-8601 with fractional seconds.
    let createdAt: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case appID = "app_id"
        case version
        case size
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try? container.decode(String.self, forKey: .id) {
            id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            id = String(try container.decode(Int.self, forKey: .id))
        }
        appID = (try? container.decode(Int.self, forKey: .appID))
            ?? (try? container.decode(String.self, forKey: .appID)).flatMap { Int($0) }
        version = try container.decode(String.self, forKey: .version)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        size = (try? container.decode(Int64.self, forKey: .size))
            ?? (try? container.decode(String.self, forKey: .size)).flatMap {
                Int64($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        createdAt = try? container.decode(String.self, forKey: .createdAt)
    }

    var formattedSize: String? { FSCatalogFormat.size(bytes: size) }
}

extension FSAppVersion {
    /// The list as the server sent it, with any entry that can't be read left
    /// out rather than losing the rest with it.
    struct List: Decodable {
        let versions: [FSAppVersion]

        init(from decoder: Decoder) throws {
            versions = try [Entry](from: decoder)
                .compactMap(\.version)
                .filter { !$0.id.isEmpty && !$0.version.isEmpty }
        }

        private struct Entry: Decodable {
            let version: FSAppVersion?

            init(from decoder: Decoder) throws {
                version = try? FSAppVersion(from: decoder)
            }
        }
    }
}
