// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import Foundation
import os.log

public final class Program: ObservableObject, Equatable, Hashable, Identifiable, @unchecked Sendable {
    public let bottle: Bottle
    public let url: URL
    public let settingsURL: URL
    public let peFile: PEFile?

    public var name: String { url.lastPathComponent }
    public var id: URL { url }

    @Published public var settings: ProgramSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
        }
    }

    public var pinned: Bool {
        get {
            let target = BottlePaths.identity(url)
            return bottle.settings.pins.contains { pin in
                pin.url.map { BottlePaths.identity($0) == target } ?? false
            }
        }
        set {
            if newValue {
                pin()
            } else {
                let target = BottlePaths.identity(url)
                bottle.settings.pins.removeAll { pin in
                    pin.url.map { BottlePaths.identity($0) == target } ?? false
                }
            }
        }
    }

    public init(url: URL, bottle: Bottle) {
        self.url = url
        self.bottle = bottle
        self.settingsURL = bottle.url
            .appending(path: "Program Settings")
            .appending(path: url.lastPathComponent)
            .appendingPathExtension("plist")

        do {
            self.settings = try ProgramSettings.decode(from: settingsURL)
        } catch {
            Logger.wineKit.error(
                "Failed to decode program settings at \(self.settingsURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            self.settings = ProgramSettings()
        }
        self.peFile = try? PEFile(url: url)
    }

    public func pin(name: String? = nil) {
        guard !pinned else { return }
        let pinName = name ?? self.name.replacingOccurrences(of: ".exe", with: "")
        bottle.settings.pins.append(PinnedProgram(name: pinName, url: url))
    }

    public func generateEnvironment() -> [String: String] {
        var environment = settings.environment
        if settings.locale != .auto {
            environment["LC_ALL"] = settings.locale.rawValue
        }
        return environment
    }

    private func saveSettings() {
        do {
            try settings.encode(to: settingsURL)
        } catch {
            Logger.wineKit.error(
                "Failed to save program settings at \(self.settingsURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    public static func == (lhs: Program, rhs: Program) -> Bool {
        lhs.url == rhs.url
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
}
