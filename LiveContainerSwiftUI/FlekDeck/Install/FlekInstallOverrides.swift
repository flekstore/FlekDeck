//
//  FlekInstallOverrides.swift
//  LiveContainerSwiftUI
//
//  Changes the user asks for on an app's page before installing it — a custom
//  icon, a different springboard name, a different bundle ID. They are carried
//  on the queued install and applied to the extracted bundle on its way in,
//  because none of them can be applied earlier: the IPA's own Info.plist only
//  exists once the download has been unpacked.
//

import UIKit

struct FlekInstallOverrides: Equatable {
    /// Springboard label. Nil leaves the app's own name alone.
    var displayName: String?
    /// Nil keeps the IPA's bundle ID.
    var bundleID: String?
    /// A copy owned by us — the file the picker hands over is security-scoped
    /// and may be gone by the time the install actually runs.
    var iconFileURL: URL?
    /// The listing's name, which the app page starts the name field with.
    var listingName: String?

    var isEmpty: Bool {
        displayName == nil && bundleID == nil && iconFileURL == nil
    }

    /// The name typed on the app's page. One still equal to the listing's was
    /// left as the page filled it in, so it is no choice of the user's.
    var chosenName: String? {
        guard let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty,
              name != listingName?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return name
    }

    /// Icon written next to the bundle's generated caches.
    ///
    /// Deliberately *not* `LCAppIconLight.png`: that is the generated cache, and
    /// Settings › Data Management › Clear Icon Cache deletes it. A custom icon
    /// has to outlive that, so it gets its own name and `LCAppInfo` prefers it.
    static let customIconFileName = "LCCustomIcon.png"

    /// Largest edge the stored icon is scaled to. Icons are drawn at 74pt at
    /// most, so anything beyond this is wasted space in the bundle.
    private static let iconMaxDimension: CGFloat = 256

    /// Folder holding picked icons until their install runs.
    static var stagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("FlekInstallIcons", isDirectory: true)
    }

    /// Copies a picked image somewhere we control, and returns that copy.
    static func stageIcon(from pickedURL: URL) -> URL? {
        let fm = FileManager.default
        let needsScope = !fm.isReadableFile(atPath: pickedURL.path)
        if needsScope, !pickedURL.startAccessingSecurityScopedResource() { return nil }
        defer { if needsScope { pickedURL.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: pickedURL),
              let image = UIImage(data: data),
              let png = scaled(image).pngData() else { return nil }

        do {
            try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            let destination = stagingDirectory.appendingPathComponent("\(UUID().uuidString).png")
            try png.write(to: destination)
            return destination
        } catch {
            return nil
        }
    }

    private static func scaled(_ image: UIImage) -> UIImage {
        let longestEdge = max(image.size.width, image.size.height)
        guard longestEdge > iconMaxDimension, longestEdge > 0 else { return image }
        let ratio = iconMaxDimension / longestEdge
        let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        return UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// Applies the name and icon to a freshly extracted bundle.
    ///
    /// Must run *before* `LCAppInfo` is created for the bundle: it reads
    /// Info.plist once at init, so a later edit would not be seen. The bundle ID
    /// is the exception — it goes through `overrideBundleIdentifier`, which also
    /// records the original for LiveContainer.
    func applyNameAndIcon(toBundleAt bundleURL: URL) {
        if let displayName, !displayName.isEmpty {
            Self.writeDisplayName(displayName, toBundleAt: bundleURL)
        }

        if let iconFileURL, let data = try? Data(contentsOf: iconFileURL) {
            let destination = bundleURL.appendingPathComponent(Self.customIconFileName)
            try? data.write(to: destination)
        }
    }

    private static func writeDisplayName(_ name: String, toBundleAt bundleURL: URL) {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let plist = NSMutableDictionary(contentsOf: plistURL) else { return }
        plist["CFBundleDisplayName"] = name
        plist["CFBundleName"] = name
        // Written binary, matching how LiveContainer rewrites this file
        // elsewhere.
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: plist, format: .binary, options: 0) {
            try? data.write(to: plistURL)
        }
    }

    /// The original bundle ID of a copy that was given another one at install,
    /// nil for a copy that kept its own.
    static func originalBundleId(of app: LCAppInfo) -> String? {
        guard let original = app.info()?["LCPreCustomBundleId"] as? String, !original.isEmpty,
              original != app.bundleIdentifier() else { return nil }
        return original
    }

    /// An update over a copy that was given another bundle ID keeps that ID,
    /// where the new bundle comes with the copy's original one. Otherwise the
    /// update would take the app back to the original ID, under which it is a
    /// different app to its keychain and its app groups. For an install that
    /// chose no bundle ID of its own; applied before the bundle moves into place.
    static func keepCustomBundleId(of oldApp: LCAppInfo, in newApp: LCAppInfo) {
        guard let original = originalBundleId(of: oldApp), let custom = oldApp.bundleIdentifier(),
              newApp.bundleIdentifier() == original else { return }
        newApp.overrideBundleIdentifier(custom)
    }

    /// An update over an older copy of an app keeps the icon and name chosen
    /// for that copy, unless this install chose its own, and records the name
    /// for the update after it. Copies installed before names were recorded
    /// keep only their icon.
    ///
    /// Runs on the new bundle before it moves into place, while the old one is
    /// still parked at `oldBundleURL`: the `LCAppInfo` made for the installed
    /// bundle reads Info.plist once, so the name has to be there by then.
    static func keepCustomisation(_ overrides: FlekInstallOverrides?,
                                  of oldApp: LCAppInfo?, oldBundleAt oldBundleURL: URL?,
                                  in newApp: LCAppInfo) {
        guard let bundlePath = newApp.bundlePath() else { return }
        let bundleURL = URL(fileURLWithPath: bundlePath)

        // A chosen name is already in Info.plist (applyNameAndIcon).
        if let chosen = overrides?.chosenName {
            newApp.customDisplayName = chosen
        } else if let kept = oldApp?.customDisplayName, !kept.isEmpty {
            writeDisplayName(kept, toBundleAt: bundleURL)
            newApp.customDisplayName = kept
        }

        let iconURL = bundleURL.appendingPathComponent(customIconFileName)
        if let oldBundleURL, !FileManager.default.fileExists(atPath: iconURL.path),
           let data = try? Data(contentsOf: oldBundleURL.appendingPathComponent(customIconFileName)) {
            try? data.write(to: iconURL)
        }
    }

    /// Drops the staged icon once its install is done with it.
    func cleanUpStagedIcon() {
        guard let iconFileURL else { return }
        try? FileManager.default.removeItem(at: iconFileURL)
    }
}
