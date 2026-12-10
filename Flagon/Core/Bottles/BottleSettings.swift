//
//  BottleSettings.swift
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

public struct PinnedProgram: Codable, Hashable, Equatable {
    public var name: String
    public var url: URL?

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }

}

public struct BottleInfo: Codable, Equatable {
    var name: String = "Bottle"
    var pins: [PinnedProgram] = []

    public init() {}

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
        self.fileVersion = try container.decode(SemanticVersion.self, forKey: .fileVersion)
        guard fileVersion == Self.defaultFileVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .fileVersion, in: container, debugDescription: "Unsupported bottle settings version")
        }
        self.info = try container.decode(BottleInfo.self, forKey: .info)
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
        return try decoder.decode(Self.self, from: data)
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
