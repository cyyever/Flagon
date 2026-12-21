// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

public struct PinnedProgram: Codable, Hashable, Equatable, Sendable {
    public var name: String
    public var url: URL?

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

    @discardableResult
    public static func decode(from metadataURL: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: metadataURL.path(percentEncoded: false)) else {
            return Self()
        }
        let data = try Data(contentsOf: metadataURL)
        return try PropertyListDecoder().decode(Self.self, from: data)
    }

    func encode(to metadataURL: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        try writeSettingsPropertyList(data, to: metadataURL, as: Self.self)
    }
}

public enum Locales: String, Codable, CaseIterable, Sendable {
    case auto = ""
    case german = "de_DE.UTF-8"
    case english = "en_US"
    case spanish = "es_ES.UTF-8"
    case french = "fr_FR.UTF-8"
    case italian = "it_IT.UTF-8"
    case japanese = "ja_JP.UTF-8"
    case korean = "ko_KR.UTF-8"
    case russian = "ru_RU.UTF-8"
    case ukranian = "uk_UA.UTF-8"
    case thai = "th_TH.UTF-8"
    case chineseSimplified = "zh_CN.UTF-8"
    case chineseTraditional = "zh_TW.UTF-8"

    public func pretty() -> String {
        switch self {
        case .auto: String(localized: "locale.auto")
        case .german: "Deutsch"
        case .english: "English"
        case .spanish: "Español"
        case .french: "Français"
        case .italian: "Italiano"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .russian: "Русский"
        case .ukranian: "Українська"
        case .thai: "ไทย"
        case .chineseSimplified: "简体中文"
        case .chineseTraditional: "繁體中文"
        }
    }
}

public struct ProgramSettings: Codable, Equatable, Sendable {
    public var locale: Locales = .auto
    public var environment: [String: String] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.locale = (try? container.decodeIfPresent(Locales.self, forKey: .locale)) ?? .auto
        self.environment = (try? container.decodeIfPresent([String: String].self, forKey: .environment)) ?? [:]
    }

    static func decode(from settingsURL: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: settingsURL.path(percentEncoded: false)) else {
            return Self()
        }
        let data = try Data(contentsOf: settingsURL)
        return try PropertyListDecoder().decode(Self.self, from: data)
    }

    func encode(to settingsURL: URL) throws {
        try FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        try writeSettingsPropertyList(data, to: settingsURL, as: Self.self)
    }
}

func writeSettingsPropertyList<Settings: Decodable>(
    _ data: Data,
    to url: URL,
    as type: Settings.Type
) throws {
    let fileManager = FileManager.default
    if fileManager.fileExists(atPath: url.path(percentEncoded: false)) {
        let existingValid: Bool
        if let existingData = try? Data(contentsOf: url),
           (try? PropertyListDecoder().decode(type, from: existingData)) != nil
        {
            existingValid = true
        } else {
            existingValid = false
        }
        if !existingValid {
            let backupURL = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
            try fileManager.copyItem(at: url, to: backupURL)
        }
    }
    try data.write(to: url, options: .atomic)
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
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let subdirectories = entries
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
