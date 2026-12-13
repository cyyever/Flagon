//
//  AppLauncherWrapper.swift
//  Flagon
//
//  This file is part of Flagon.
//
//  Flagon is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Flagon is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Flagon.
//  If not, see https://www.gnu.org/licenses/.
//

import CryptoKit
import Foundation

/// Materializes lightweight per-app `.app` bundles that clone `Game.app/Contents/MacOS/wine`
/// (APFS copy-on-write, zero duplicate runtime storage) and symlink `Frameworks`, `Helpers`,
/// and `Resources` back to the signed `Game.app` runtime.
///
/// Launching the wrapper directly via `Process()` (`posix_spawn`, never LaunchServices `open`)
/// preserves `Flagon.app` as the macOS TCC responsible process so permissions are inherited,
/// while letting macOS display the real application name in the menu bar and App Switcher.
enum AppLauncherWrapper {
    /// Cache root excluded from Spotlight via both `~/Library/Caches` and `.noindex`.
    static let wrappersRoot: URL = FileManager.default.urls(
        for: .cachesDirectory, in: .userDomainMask
    )[0]
        .appending(path: Bundle.flagonBundleIdentifier, directoryHint: .isDirectory)
        .appending(path: "AppLaunchers.noindex", directoryHint: .isDirectory)

    private static let runtimeIDKey = "FlagonRuntimeID"
    private static let runtimeRootKey = "FlagonRuntimeRoot"

    /// Resolve a user-facing menu bar name for `programURL` inside `bottle`.
    static func displayName(for programURL: URL, in bottle: Bottle) -> String {
        let targetID = BottlePaths.identity(programURL)
        if let pinned = bottle.settings.pins.first(where: { $0.url.map(BottlePaths.identity) == targetID }) {
            let trimmed = sanitize(pinned.name)
            if !trimmed.isEmpty { return trimmed }
        }
        let exeName = programURL.lastPathComponent
        if let platform = GamingPlatform.all.first(where: { platform in
            (platform.installedUserLocalExecutablePaths + platform.installedExecutablePaths).contains {
                URL(fileURLWithPath: $0).lastPathComponent.caseInsensitiveCompare(exeName) == .orderedSame
            }
        }) {
            return platform.name
        }
        let fallback = sanitize(programURL.deletingPathExtension().lastPathComponent)
        return fallback.isEmpty ? "Flagon" : fallback
    }

    /// Return the executable URL (`<wrapper>.app/Contents/MacOS/wine`) for `displayName`,
    /// creating or refreshing the wrapper atomically when the runtime changes.
    static func prepare(
        displayName: String,
        runtime: WineRuntime,
        root: URL = wrappersRoot
    ) throws -> URL {
        let cleanName = sanitize(displayName)
        let bundleName = cleanName.isEmpty ? "Flagon" : cleanName
        let gameContents = runtime.wineURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let bundleURL = wrapperBundleURL(for: bundleName, root: root)
        let wineExecutable = bundleURL.appending(path: "Contents/MacOS/wine")

        if isUpToDate(
            bundleURL: bundleURL,
            bundleName: bundleName,
            runtimeID: runtime.manifest.runtimeID,
            runtimeRoot: gameContents.path
        ) {
            return wineExecutable
        }

        try writeWrapperBundle(
            at: bundleURL,
            bundleName: bundleName,
            runtime: runtime,
            gameContents: gameContents
        )
        return wineExecutable
    }

    private static func writeWrapperBundle(
        at bundleURL: URL,
        bundleName: String,
        runtime: WineRuntime,
        gameContents: URL
    ) throws {
        let fileManager = FileManager.default
        let root = bundleURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

        let stageURL = root.appending(
            path: ".stage-\(UUID().uuidString).app", directoryHint: .isDirectory
        )
        defer { try? fileManager.removeItem(at: stageURL) }

        let contentsURL = stageURL.appending(path: "Contents", directoryHint: .isDirectory)
        let macOSURL = contentsURL.appending(path: "MacOS", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        // APFS copy-on-write clone of the signed `wine` Mach-O launcher (0 extra blocks).
        try fileManager.copyItem(at: runtime.wineURL, to: macOSURL.appending(path: "wine"))

        for subdir in ["Frameworks", "Helpers", "Resources"] {
            let link = contentsURL.appending(path: subdir)
            let target = gameContents.appending(path: subdir)
            try fileManager.createSymbolicLink(at: link, withDestinationURL: target)
        }

        let bundleSlug = root.lastPathComponent
        let bundleID = "\(Bundle.flagonBundleIdentifier).wine-game.\(bundleSlug)"
        let plist: [String: Any] = [
            "CFBundleExecutable": "wine",
            "CFBundleIdentifier": bundleID,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": bundleName,
            "CFBundleDisplayName": bundleName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSApplicationCategoryType": "public.app-category.games",
            "LSSupportsGameMode": true,
            "LSUIElement": true,
            "NSPrincipalClass": "WineApplication",
            "NSHighResolutionCapable": true,
            runtimeIDKey: runtime.manifest.runtimeID,
            runtimeRootKey: gameContents.path,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contentsURL.appending(path: "Info.plist"), options: .atomic)

        if fileManager.fileExists(atPath: bundleURL.path) {
            _ = try fileManager.replaceItemAt(bundleURL, withItemAt: stageURL)
        } else {
            try fileManager.moveItem(at: stageURL, to: bundleURL)
        }
    }

    private static func wrapperBundleURL(for displayName: String, root: URL) -> URL {
        let digest = SHA256.hash(data: Data(displayName.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        // The Dock can show the bundle filename even when CFBundleDisplayName is set.
        // Keep the stable hash in the parent and reserve four bytes for ".app".
        var filename = displayName[...]
        while filename.utf8.count > 251 { filename = filename.dropLast() }
        return root.appending(path: hex, directoryHint: .isDirectory)
            .appending(component: "\(filename.isEmpty ? "Flagon" : String(filename)).app", directoryHint: .isDirectory)
    }

    private static func isUpToDate(
        bundleURL: URL, bundleName: String, runtimeID: String, runtimeRoot: String
    ) -> Bool {
        let fileManager = FileManager.default
        let winePath = bundleURL.appending(path: "Contents/MacOS/wine").path
        guard fileManager.isExecutableFile(atPath: winePath) else { return false }
        let plistURL = bundleURL.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
            let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
            let dict = raw as? [String: Any]
        else { return false }
        return (dict["CFBundleName"] as? String) == bundleName
            && (dict[runtimeIDKey] as? String) == runtimeID
            && (dict[runtimeRootKey] as? String) == runtimeRoot
    }

    static func sanitize(_ value: String) -> String {
        let filtered = value.unicodeScalars.filter { scalar in
            scalar != "/" && scalar != ":" && !CharacterSet.controlCharacters.contains(scalar)
        }
        return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
