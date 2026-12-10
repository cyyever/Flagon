//
//  WineMonoInstaller.swift
//  Flagon
//
//  This file is part of Flagon (derived from Whisky).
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
import OSLog

/// On-demand Wine Mono (`.NET`) runtime installer matching the version expected by
/// `vendor/proton-wine/dlls/appwiz.cpl/addons.c`. Downloaded once from WineHQ,
/// SHA-256 verified, cached under `Libraries/Cache/`, and silently installed into
/// bottles that need `.NET` (such as GOG Galaxy).
public enum WineMonoInstaller {
    private static let version = "10.4.1"
    private static let sha256Hex = "071f4b2887e1c97a11d791ff3d65be9429eed6dec4c2708888bfd546ba358e23"
    private static let filename = "wine-mono-\(version)-x86.msi"
    private static let downloadURL = URL(
        string: "https://dl.winehq.org/wine/wine-mono/\(version)/\(filename)"
    )

    public static func isInstalled(in bottle: Bottle) -> Bool {
        let monoDir = bottle.url
            .appending(path: "drive_c")
            .appending(path: "windows")
            .appending(path: "mono")
            .appending(path: "mono-2.0")
        return FileManager.default.fileExists(atPath: monoDir.path(percentEncoded: false))
    }

    public static func ensureInstalled(
        in bottle: Bottle,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws {
        if isInstalled(in: bottle) {
            Logger.wineKit.info("Wine Mono already installed in bottle \(bottle.settings.name)")
            return
        }
        let msiURL = try await cachedMSI(onStatus: onStatus)
        onStatus?("Installing Wine Mono \(version)…", nil)
        let winPath = "Z:" + msiURL.path(percentEncoded: false).replacingOccurrences(of: "/", with: "\\")
        Logger.wineKit.info("Installing Wine Mono \(version) silently into \(bottle.settings.name)")
        _ = try await Wine.runWine(["msiexec", "/i", winPath, "/qn"], bottle: bottle)
    }

    private static func cachedMSI(
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws -> URL {
        let cacheDir = WineRuntime.cacheFolder
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let dest = cacheDir.appending(path: filename)

        let cached =
            FileManager.default.fileExists(atPath: dest.path(percentEncoded: false))
            && matchesSHA256(dest, expectedHex: sha256Hex)
        if cached {
            Logger.wineKit.info("Reusing cached Wine Mono MSI at \(dest.path)")
            return dest
        }
        try? FileManager.default.removeItem(at: dest)

        guard let downloadURL else { throw URLError(.badURL) }
        Logger.wineKit.info("Downloading Wine Mono \(version) from \(downloadURL)")
        try await NativeHttpBridge.download(
            from: downloadURL, to: dest, displayName: "Wine Mono \(version)", onStatus: onStatus
        )
        guard matchesSHA256(dest, expectedHex: sha256Hex) else {
            try? FileManager.default.removeItem(at: dest)
            throw GamingPlatformError.corruptDownload(platform: "Wine Mono \(version)")
        }
        return dest
    }

    private static func matchesSHA256(_ url: URL, expectedHex: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest.caseInsensitiveCompare(expectedHex) == .orderedSame
    }
}
