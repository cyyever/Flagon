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

/// Decode legacy fields independently, so one malformed value does not discard
/// unrelated names or pins. Loading never persists the substituted defaults.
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

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = container.decodeResilient(String.self, forKey: .name, default: "")
        self.url = container.decodeResilient(URL.self, forKey: .url)
    }
}

public struct BottleInfo: Codable, Equatable {
    var name: String = "Bottle"
    var pins: [PinnedProgram] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = container.decodeResilient(String.self, forKey: .name, default: "Bottle")
        self.pins = container.decodeResilient([PinnedProgram].self, forKey: .pins, default: [])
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

    @discardableResult
    public static func decode(from metadataURL: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: metadataURL.path(percentEncoded: false)) else {
            return Self()
        }

        let decoder = PropertyListDecoder()
        let data = try Data(contentsOf: metadataURL)
        let settings = try decoder.decode(Self.self, from: data)
        if settings.fileVersion != Self.defaultFileVersion {
            Logger.wineKit.warning("Reading settings with unsupported file version `\(settings.fileVersion)`")
        }

        return settings
    }

    func encode(to metadataUrl: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        try writeSettingsPropertyList(data, to: metadataUrl, as: Self.self)
    }
}

/// Back up an unreadable plist only when the user explicitly changes settings.
/// Loading a model never creates, repairs, or overwrites preference files.
func writeSettingsPropertyList<Settings: Decodable>(
    _ data: Data, to url: URL, as type: Settings.Type
) throws {
    if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
        let original = try Data(contentsOf: url)
        if (try? PropertyListDecoder().decode(type, from: original)) == nil {
            let backup = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: url, to: backup)
        }
    }
    try data.write(to: url, options: .atomic)
}
