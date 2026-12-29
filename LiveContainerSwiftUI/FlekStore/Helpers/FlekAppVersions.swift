//
//  FlekAppVersions.swift
//  LiveContainerSwiftUI
//
//  Older versions of FlekSt0re's apps, a Premium feature: the list an app's
//  page offers in its version menu, the download link of the one chosen, and
//  its install.
//
//  Premium is checked on both ends. The app page asks FlekDeck's own answer
//  first (FlekPremium.confirm), so a device without Premium is told so before
//  anything is fetched, and the server gives a version's link only for a
//  device number that has it, answering 403 otherwise.
//
//  An older version is installed as a catalog install recorded as that very
//  version (FlekCatalogRef.isExactVersion), so the app's record says what is
//  on the device. The latest is its update from the start, as for any other
//  copy that is behind (FlekAppUpdates.noteInstalled).
//

import Foundation

enum FlekAppVersions {
    /// What asking for a version's download link gave.
    enum LinkAnswer: Equatable {
        case link(String)
        /// The server says this device has no Premium.
        case notPremium
        /// No answer, or none that holds a link.
        case failed
    }

    /// A short wait, and nothing kept by the URL cache: a list kept would miss
    /// a version added since, and a link is this device's alone.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// Whether this build knows the server that keeps older versions: the
    /// version menu, and Premium's word for it, are only where it does.
    static var isAvailable: Bool { FlekStoreAPI.versionsBase != nil }

    /// The older versions of an app, newest first: empty where the server
    /// keeps none, nil where it gave no list.
    static func versions(appID: Int) async -> [FSAppVersion]? {
        guard let base = FlekStoreAPI.versionsBase,
              let url = URL(string: "\(base)/app-versions/\(appID)") else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            guard let status = (response as? HTTPURLResponse)?.statusCode, (200 ..< 300).contains(status) else {
                return nil
            }
            return newestFirst(try JSONDecoder().decode(FSAppVersion.List.self, from: data).versions)
        } catch {
            return nil
        }
    }

    /// Newest first where every version reads as numbers, as most do; else in
    /// the server's order, which lists the newest first as well.
    static func newestFirst(_ versions: [FSAppVersion]) -> [FSAppVersion] {
        guard versions.allSatisfy({ FlekCatalogVersion.parts(of: $0.version) != nil }) else { return versions }
        return versions.sorted { FlekCatalogVersion.isNewer($0.version, than: $1.version) }
    }

    /// The download link of one version, asked for by this device's number.
    static func downloadLink(versionID: String, deviceNumber: Int) async -> LinkAnswer {
        guard let base = FlekStoreAPI.versionsBase,
              let id = versionID.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              var components = URLComponents(string: "\(base)/app-versions/\(id)/get-ipa-url") else {
            return .failed
        }
        components.queryItems = [URLQueryItem(name: "device_id", value: String(deviceNumber))]
        guard let url = components.url else { return .failed }
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 {
                return .notPremium
            }
            guard (200 ..< 300).contains(status), let link = link(in: data) else { return .failed }
            return .link(link)
        } catch {
            return .failed
        }
    }

    /// The link in the server's answer: the bare link, as it sends it now. A
    /// JSON string, or an object naming the link, is read as well.
    static func link(in data: Data) -> String? {
        var text = String(decoding: data, as: UTF8.self)
        if let string = try? JSONDecoder().decode(String.self, from: data) {
            text = string
        } else if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            text = ["url", "ipa_url", "ipaUrl", "link", "install_url"].lazy
                .compactMap { object[$0] as? String }
                .first ?? ""
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false else { return nil }
        return text
    }

    /// Queues the install of an older version from its link, counted as a
    /// FlekSt0re download. Over the installed app in `folder`, where one is
    /// named, as an update goes: no question asked, and the app keeps its
    /// data, settings, name, icon and bundle ID. `latest` is the catalog's
    /// version as it was chosen, which the copy is offered next.
    @MainActor @discardableResult
    static func install(_ version: FSAppVersion, of app: FSAppModel, from link: String, name: String,
                        overrides: FlekInstallOverrides?, replacing folder: String?, asCopy: Bool,
                        latest: String) -> InstallItem {
        // Kept for the app instead of the older version's link: see
        // FlekCatalogRef.catalogLink.
        let catalogLink = app.install_url.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = LCInstallQueue.shared.enqueue(
            url: link,
            name: name,
            iconURL: app.app_icon,
            overrides: overrides,
            catalog: FlekCatalogRef(appID: app.app_id, version: version.version, date: version.createdAt,
                                    name: app.app_name, icon: app.app_icon, isExactVersion: true,
                                    catalogLink: catalogLink.isEmpty ? nil : catalogLink,
                                    latest: latest.trimmingCharacters(in: .whitespacesAndNewlines)),
            replacing: folder,
            isCopy: asCopy,
            bundleID: app.app_bundle_id
        )
        FlekstoreAppsListViewModel.recordDownload(appId: app.app_id)
        return item
    }
}
