//
//  FlekStoreAPI.swift
//  LiveContainerSwiftUI
//
//  Where FlekDeck reaches FlekSt0re's API: the catalog and its app pages,
//  the device's status and record, the UDID profile, the pairing files.
//
//  The production server. A test one reads the same database and gets what is
//  new on the server first; its address stays out of the code (FlekDevServers).
//  The UDID lookup, findDeviceByFp, is on flekstore.com itself and reads that
//  same database.
//

enum FlekStoreAPI {
    static let base = "https://nestapi.flekstore.com"

    /// Older versions of FlekSt0re's apps, a Premium feature: an app's list
    /// (/app-versions/{app_id}) and each version's download link
    /// (/app-versions/{version_id}/get-ipa-url). Only a server that isn't
    /// public yet has them, so the address isn't in the code
    /// (FlekDevServers): a build without one has no version menu.
    static let versionsBase = FlekDevServers.address(for: "versions")
}
