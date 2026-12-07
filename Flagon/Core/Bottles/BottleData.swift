//
//  BottleData.swift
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

public struct BottleData {
    public static let containerDir = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library")
        .appending(path: "Containers")
        .appending(path: Bundle.flagonBundleIdentifier)

    public static let bottleEntriesDir =
        containerDir
        .appending(path: "BottleVM")
        .appendingPathExtension("plist")

    public static let defaultBottleDir =
        containerDir
        .appending(path: "Bottles")

    private struct LegacyIndex: Decodable {
        let paths: [URL]
    }

    let directory: URL
    private let legacyIndex: URL

    public init(directory: URL = Self.defaultBottleDir, legacyIndex: URL = Self.bottleEntriesDir) {
        self.directory = directory
        self.legacyIndex = legacyIndex
    }

    /// Discover managed directories and retain old external bookmarks without
    /// rewriting the legacy index. Refreshing discovery preserves live models
    /// and their in-memory preferences and launch state.
    public func loadBottles(reusing existing: [Bottle] = []) -> [Bottle] {
        let managed = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ))?.filter {
            (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        } ?? []
        let legacy = (try? Data(contentsOf: legacyIndex)).flatMap {
            try? PropertyListDecoder().decode(LegacyIndex.self, from: $0)
        }?.paths ?? []
        let managedComponents = directory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let external = legacy.filter {
            !$0.standardizedFileURL.resolvingSymlinksInPath().pathComponents.starts(with: managedComponents)
        }
        let known = Dictionary(
            existing.map { ($0.url.standardizedFileURL.resolvingSymlinksInPath().path, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var seen: Set<String> = []
        return (managed.sorted { $0.path < $1.path } + external).compactMap { path in
            guard path.isFileURL else { return nil }
            let identity = path.standardizedFileURL.resolvingSymlinksInPath().path
            guard seen.insert(identity).inserted else { return nil }
            return known[identity] ?? Bottle(bottleUrl: path.standardizedFileURL)
        }
    }
}
