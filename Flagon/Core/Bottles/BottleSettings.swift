//
//  BottleSettings.swift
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
import OSLog

/// Decode-time resilience for the bottle-settings structs below.
///
/// Every settings field has a sensible default, and the loader is meant to fall
/// back to it when a value can't be read. But `decodeIfPresent` only
/// tolerates an *absent* key: a key that is *present but malformed* — a stale
/// on-disk format, a removed enum case, a truncated write, a hand-edit — makes
/// it throw. One field throwing fails the entire `init(from:)`, and the bottle
/// loader reacts by resetting the WHOLE bottle to defaults and persisting that,
/// silently wiping unrelated fields (name, pins, proxy). These helpers keep the
/// blast radius to the single bad field: it falls back to its default while
/// every other field decodes normally.
private extension KeyedDecodingContainer {
    /// The value for `key`, or `defaultValue` if the key is absent OR its stored
    /// value is malformed/unrecognized. Never throws for a field-level problem.
    func decodeResilient<T: Decodable>(_ type: T.Type, forKey key: Key, default defaultValue: T) -> T {
        (try? decode(type, forKey: key)) ?? defaultValue
    }

    /// Optional value for `key`: `nil` when the key is absent or its value is malformed.
    func decodeResilient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decode(type, forKey: key)
    }
}

public struct PinnedProgram: Codable, Hashable, Equatable {
    public var name: String
    public var url: URL?
    public var removable: Bool

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
        do {
            let volume = try url.resourceValues(forKeys: [.volumeURLKey]).volume
            self.removable = try !(volume?.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal ?? false)
        } catch {
            self.removable = false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = container.decodeResilient(String.self, forKey: .name, default: "")
        self.url = container.decodeResilient(URL.self, forKey: .url)
        self.removable = container.decodeResilient(Bool.self, forKey: .removable, default: false)
    }
}

public struct BottleInfo: Codable, Equatable {
    var name: String = "Bottle"
    var pins: [PinnedProgram] = []
    var blocklist: [URL] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = container.decodeResilient(String.self, forKey: .name, default: "Bottle")
        self.pins = container.decodeResilient([PinnedProgram].self, forKey: .pins, default: [])
        self.blocklist = container.decodeResilient([URL].self, forKey: .blocklist, default: [])
    }
}

public struct BottleSettings: Codable, Equatable {
    static let defaultFileVersion = SemanticVersion(1, 0, 0)

    var fileVersion: SemanticVersion = Self.defaultFileVersion
    private var info: BottleInfo

    public init() {
        self.info = BottleInfo()
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fileVersion = container.decodeResilient(
            SemanticVersion.self, forKey: .fileVersion, default: Self.defaultFileVersion)
        self.info = container.decodeResilient(BottleInfo.self, forKey: .info, default: BottleInfo())
    }

    /// The name of this bottle
    public var name: String {
        get { return info.name }
        set { info.name = newValue }
    }

    /// The pinned programs on this bottle
    public var pins: [PinnedProgram] {
        get { return info.pins }
        set { info.pins = newValue }
    }

    /// The blocked applications on this bottle
    public var blocklist: [URL] {
        get { return info.blocklist }
        set { info.blocklist = newValue }
    }

    @discardableResult
    public static func decode(from metadataURL: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: metadataURL.path(percentEncoded: false)) else {
            let settings = Self()
            try settings.encode(to: metadataURL)
            return settings
        }

        let decoder = PropertyListDecoder()
        let data = try Data(contentsOf: metadataURL)
        var settings = try decoder.decode(Self.self, from: data)

        guard settings.fileVersion == Self.defaultFileVersion else {
            Logger.wineKit.warning("Invalid file version `\(settings.fileVersion)`")
            settings = Self()
            try settings.encode(to: metadataURL)
            return settings
        }

        return settings
    }

    func encode(to metadataUrl: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        try data.write(to: metadataUrl)
    }
}
