//
//  WineRuntime.swift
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

import Foundation

/// The immutable runtime embedded in the running Flagon application.
public struct WineRuntime: Sendable {
    public struct Entrypoints: Decodable, Sendable {
        public let wine: String
        public let wineserver: String
    }

    public struct Manifest: Decodable, Sendable {
        public let schema: Int
        public let wineVersion: SemanticVersion
        public let entrypoints: Entrypoints
        public let components: [String: String]
        public let runtimeID: String
        public let buildType: String
    }

    public let manifest: Manifest
    public let wineURL: URL
    public let wineserverURL: URL

    /// Preserve the user's download cache separately from the read-only app bundle.
    public static let cacheFolder = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    )[0].appending(path: Bundle.flagonBundleIdentifier).appending(path: "Libraries/Cache")

    public static var isAvailable: Bool { (try? bundled()) != nil }

    public static func bundled() throws -> Self {
        try Self(contentsURL: Bundle.main.bundleURL.appending(path: "Contents/Helpers/Game.app/Contents"))
    }

    /// Resolve only the schema's supported entrypoints and essential payload, including symlink targets.
    public init(contentsURL: URL) throws {
        let root = contentsURL.resolvingSymlinksInPath().standardizedFileURL
        let manifestURL = try Self.payload("Resources/RuntimeManifest.plist", within: root)
        guard let data = try? Data(contentsOf: manifestURL),
            let manifest = try? PropertyListDecoder().decode(Manifest.self, from: data),
            manifest.schema == 1, !manifest.runtimeID.isEmpty,
            manifest.entrypoints.wine == "MacOS/wine",
            manifest.entrypoints.wineserver == "Helpers/wineserver"
        else { throw RuntimeError.incompleteInstallation }

        self.manifest = manifest
        wineURL = try Self.payload(manifest.entrypoints.wine, within: root, executable: true)
        wineserverURL = try Self.payload(manifest.entrypoints.wineserver, within: root, executable: true)
        try Self.validateModules(in: root)
    }

    private static func payload(_ path: String, within root: URL, executable: Bool = false) throws -> URL {
        let url = root.appending(path: path).resolvingSymlinksInPath().standardizedFileURL
        let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard url.path.hasPrefix(root.path + "/"), attributes?.isRegularFile == true,
            (attributes?.fileSize ?? 0) > 0, FileManager.default.isReadableFile(atPath: url.path),
            !executable || FileManager.default.isExecutableFile(atPath: url.path)
        else { throw RuntimeError.incompleteInstallation }
        return url
    }

    private static func validateModules(in root: URL) throws {
        for path in [
            "Frameworks/ntdll.so", "Frameworks/win32u.so",
            "Resources/Wine/i386-windows/ntdll.dll", "Resources/Wine/x86_64-windows/ntdll.dll",
        ] {
            _ = try payload(path, within: root)
        }
        let driver = try payload("Frameworks/libvulkan_kosmickrisp.dylib", within: root)
        let icd = try payload("Resources/vulkan/icd.d/kosmickrisp.json", within: root)
        guard let data = try? Data(contentsOf: icd),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let info = json["ICD"] as? [String: Any], let path = info["library_path"] as? String,
            !path.hasPrefix("/"),
            icd.deletingLastPathComponent().appending(path: path).resolvingSymlinksInPath().standardizedFileURL
                == driver
        else { throw RuntimeError.incompleteInstallation }
    }

    private enum RuntimeError: LocalizedError {
        case incompleteInstallation

        var errorDescription: String? { String(localized: "setup.wineMissing.detail") }
    }
}
