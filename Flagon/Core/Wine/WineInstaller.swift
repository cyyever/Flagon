//
//  WhiskyWineInstaller.swift
//  WhiskyKit
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import Foundation

public class WineInstaller {
    /// The Flagon application folder
    public static let applicationFolder = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    )[0].appending(path: Bundle.flagonBundleIdentifier)

    /// The folder of all the library files
    public static let libraryFolder = applicationFolder.appending(path: "Libraries")

    /// URL to the installed `wine` `bin` directory
    public static let binFolder: URL = libraryFolder.appending(path: "Wine").appending(path: "bin")

    public static func isWineInstalled() -> Bool {
        migrateLegacyLibrariesIfNeeded()
        return wineVersion() != nil
    }

    public static func migrateLegacyLibrariesIfNeeded() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: libraryFolder.path) else { return }
        let legacyLibraries = fm.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
            .appending(path: Bundle.legacyWhiskyBundleIdentifier)
            .appending(path: "Libraries")
        guard fm.fileExists(atPath: legacyLibraries.path) else { return }
        try? fm.createDirectory(at: applicationFolder, withIntermediateDirectories: true)
        try? fm.moveItem(at: legacyLibraries, to: libraryFolder)
    }

    public static func wineVersion() -> SemanticVersion? {
        return installedInfo()?.version
    }

    /// Commit digest of `vendor/proton-wine`, stamped into the Wine install by
    /// `StageProton.cmake` and into the app by `install-app`.
    public static func patchSeriesMismatch() -> PatchSeriesSkew? {
        let expected = Bundle.main.object(forInfoDictionaryKey: "FlagonWinePatchDigest") as? String
        guard let expected, !expected.isEmpty else { return nil }
        let installed = installedInfo()?.patchSeriesDigest ?? ""
        return installed == expected ? nil : PatchSeriesSkew(installed: installed, expected: expected)
    }

    /// The skew worth showing in the UI. A missing Wine install is the setup
    /// flow's job, so it is not reported here: otherwise every pre-install
    /// launch would raise a warning about a Wine that was never built.
    public static func installedPatchSeriesSkew() -> PatchSeriesSkew? {
        guard isWineInstalled() else { return nil }
        return patchSeriesMismatch()
    }

    private static func installedInfo() -> WineVersion? {
        do {
            let primary = libraryFolder.appending(path: "FlagonWineVersion.plist")
            let legacy = libraryFolder.appending(path: "WhiskyWineVersion.plist")
            let versionPlist = FileManager.default.fileExists(atPath: primary.path) ? primary : legacy

            let decoder = PropertyListDecoder()
            let data = try Data(contentsOf: versionPlist)
            return try decoder.decode(WineVersion.self, from: data)
        } catch {
            print(error)
            return nil
        }
    }
}

public struct WineVersion: Codable {
    public var version = SemanticVersion(1, 0, 0)
    /// "" for a Wine installed before the stamp existed — itself a mismatch.
    public var patchSeriesDigest: String = ""
}

/// An installed Wine whose patch series differs from the one the app was built
/// against. Equatable so SwiftUI can hold it in state without redrawing loops.
public struct PatchSeriesSkew: Equatable, Sendable {
    public let installed: String
    public let expected: String

    public init(installed: String, expected: String) {
        self.installed = installed
        self.expected = expected
    }

    /// A Wine predating the stamp reports "", which would otherwise render as
    /// an empty gap in both the log header and the UI.
    public var installedDescription: String {
        installed.isEmpty ? "unstamped" : installed
    }
}
