//
//  FlekDevServers.swift
//  LiveContainerSwiftUI
//
//  Addresses of servers that aren't public yet, such as the test server a
//  feature is tried out on before its production one exists. None of them is
//  written in the code: they come from FlekDevServers.plist beside this file,
//  which git ignores and which is copied into the framework where it is
//  there. A build made without it, as CI's are, knows none, and a feature
//  that needs one is off in it.
//
//  The plist is a dictionary of addresses by feature: "versions" is
//  FlekStoreAPI.versionsBase.
//

import Foundation

enum FlekDevServers {
    /// The address kept for `feature`, without a trailing slash: nil where
    /// the file or the entry isn't there.
    static func address(for feature: String) -> String? {
        guard var address = (servers[feature] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        while address.hasSuffix("/") {
            address.removeLast()
        }
        return address.isEmpty ? nil : address
    }

    private static let servers: [String: Any] = {
        guard let url = Bundle(for: BundleToken.self).url(forResource: "FlekDevServers", withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [:] }
        return plist
    }()

    /// Finds the framework's own bundle, which the file is copied into.
    private final class BundleToken {}
}
