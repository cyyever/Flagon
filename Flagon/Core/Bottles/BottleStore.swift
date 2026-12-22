// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

public struct PinnedProgram: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public let url: URL
    public var id: URL { url }

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }
}

public struct BottleInfo: Codable, Equatable, Sendable {
    var name: String = "Bottle"
    var pins: [PinnedProgram] = []

    public init() {}
}

public struct BottleSettings: Codable, Equatable, Sendable {
    static let defaultFileVersion = SemanticVersion(1, 0, 0)

    var fileVersion: SemanticVersion = Self.defaultFileVersion
    private var info: BottleInfo

    public init() {
        self.info = BottleInfo()
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decode(SemanticVersion.self, forKey: .fileVersion)
        guard decodedVersion == Self.defaultFileVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .fileVersion,
                in: container,
                debugDescription: "Unsupported BottleSettings version: \(decodedVersion)"
            )
        }
        self.fileVersion = decodedVersion
        self.info = try container.decode(BottleInfo.self, forKey: .info)
    }

    public var name: String {
        get { info.name }
        set { info.name = newValue }
    }

    public var pins: [PinnedProgram] {
        get { info.pins }
        set { info.pins = newValue }
    }

    public static func decode(from metadataURL: URL) throws -> Self {
        try SettingsFile<Self>(url: metadataURL).read() ?? Self()
    }

    func encode(to metadataURL: URL) throws {
        try SettingsFile<Self>(url: metadataURL).save(self)
    }
}

/// A missing file is a first launch. Leave unreadable data in place until
/// the user explicitly saves a replacement, then preserve the original.
struct SettingsFile<Value: Codable> {
    let url: URL

    func read() throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        return try PropertyListDecoder().decode(Value.self, from: Data(contentsOf: url))
    }

    func save(_ value: Value) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let contents = try encoder.encode(value)
        do {
            _ = try read()
        } catch {
            let backup = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: url, to: backup)
        }
        try contents.write(to: url, options: .atomic)
    }
}

public struct BottleData: Sendable {
    public static let containerDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library")
        .appending(path: "Containers")
        .appending(path: Bundle.flagonBundleIdentifier)

    public static let defaultBottleDir: URL = containerDir.appending(path: "Bottles")

    let directory: URL

    public init(directory: URL = Self.defaultBottleDir) {
        self.directory = directory
    }

    public func loadBottles(reusing existing: [Bottle] = []) -> [Bottle] {
        var existingByIdentity: [String: Bottle] = [:]
        for bottle in existing {
            let identity = BottlePaths.identity(bottle.url)
            if existingByIdentity[identity] == nil {
                existingByIdentity[identity] = bottle
            }
        }

        let fileManager = FileManager.default
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }

        let subdirectories =
            entries
            .filter { entry in
                var isDirectory: ObjCBool = false
                let resolvedPath = entry.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
                return fileManager.fileExists(atPath: resolvedPath, isDirectory: &isDirectory) && isDirectory.boolValue
            }
            .sorted { $0.path < $1.path }

        var seenIdentities: Set<String> = []
        var loaded: [Bottle] = []
        for entry in subdirectories {
            let identity = BottlePaths.identity(entry)
            guard seenIdentities.insert(identity).inserted else { continue }
            if let reused = existingByIdentity[identity] {
                loaded.append(reused)
            } else {
                loaded.append(Bottle(bottleUrl: entry.standardizedFileURL))
            }
        }
        return loaded
    }
}
