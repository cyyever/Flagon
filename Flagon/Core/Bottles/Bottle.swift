//
//  Bottle.swift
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
import os.log

// swiftlint:disable:next todo
// TODO: Should not be unchecked!
public final class Bottle: ObservableObject, Equatable, Hashable, Identifiable, @unchecked Sendable {
    public let url: URL
    private let metadataURL: URL
    @Published public var settings: BottleSettings {
        didSet {
            if settings != oldValue { saveSettings() }
            if settings.pins != oldValue.pins { updateProgramLibrary() }
        }
    }
    public var isAvailable: Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
    @Published public var launchingPrograms: Set<URL> = []
    @Published public var runningPrograms: Set<URL> = []
    @Published public var launchingStatus: String?
    @Published public var launchingProgress: Double = 0

    @MainActor public func isLaunching(_ programURL: URL) -> Bool {
        let target = programURL.standardizedFileURL.path(percentEncoded: false)
        return launchingPrograms.contains {
            $0.standardizedFileURL.path(percentEncoded: false) == target
        }
    }

    @MainActor public func isRunning(_ programURL: URL) -> Bool {
        let target = programURL.standardizedFileURL.path(percentEncoded: false)
        return runningPrograms.contains {
            $0.standardizedFileURL.path(percentEncoded: false) == target
        }
    }

    @MainActor public func updateRunningPrograms(_ running: Set<URL>) {
        if runningPrograms != running {
            runningPrograms = running
        }
    }

    @MainActor public func beginLaunching(
        _ programURL: URL, status: String, progress: Double = 0.12
    ) {
        launchingPrograms.insert(programURL.standardizedFileURL)
        launchingStatus = status
        launchingProgress = min(max(progress, 0), 1)
    }

    @MainActor public func updateLaunchingStatus(_ status: String, progress: Double? = nil) {
        if !launchingPrograms.isEmpty {
            launchingStatus = status
            if let progress {
                launchingProgress = min(max(progress, launchingProgress), 1)
            }
        }
    }

    @MainActor public func updateLaunchingProgress(_ progress: Double) {
        if !launchingPrograms.isEmpty {
            launchingProgress = min(max(progress, launchingProgress), 1)
        }
    }

    @MainActor public func endLaunching(_ programURL: URL) {
        let target = programURL.standardizedFileURL.path(percentEncoded: false)
        launchingPrograms = launchingPrograms.filter {
            $0.standardizedFileURL.path(percentEncoded: false) != target
        }
        if launchingPrograms.isEmpty {
            launchingStatus = nil
            launchingProgress = 0
        }
    }

    public struct PinnedProgramEntry: Identifiable, Equatable {
        public let pin: PinnedProgram
        public let url: URL
        public let id: String
    }

    public struct InstalledPlatformEntry: Identifiable, Equatable {
        public let platform: GamingPlatform
        public let url: URL
        public var id: String { "\(platform.id)//\(url)" }
    }

    @Published public private(set) var pinnedPrograms: [PinnedProgramEntry] = []
    @Published public private(set) var installedPrograms: [InstalledPlatformEntry] = []
    private var detectedPlatforms: [(entry: InstalledPlatformEntry, candidates: Set<String>)] = []

    /// In-memory display snapshot shared with process polling; never probes disk.
    public var visibleProgramURLs: [URL] {
        pinnedPrograms.map(\.url) + installedPrograms.map(\.url)
    }

    /// Refresh on activation/load or installer completion, not while rendering
    /// cards or polling processes. Installation facts are never persisted here.
    public func refreshProgramLibrary() {
        detectedPlatforms =
            isAvailable
            ? GamingPlatform.all.compactMap { platform in
                guard let client = platform.installedExecutable(in: url) else { return nil }
                let candidates = Set(platform.executableCandidates(in: url).map(BottlePaths.identity))
                return (InstalledPlatformEntry(platform: platform, url: client), candidates)
            } : []
        updateProgramLibrary()
    }

    private func updateProgramLibrary() {
        var seen: Set<String> = []
        let pins = settings.pins.compactMap { pin -> PinnedProgramEntry? in
            guard let pinnedURL = pin.url else { return nil }
            let pinnedID = BottlePaths.identity(pinnedURL)
            // When a storefront self-upgrades into a newer per-user install (e.g. Epic v1 ->
            // EGLv2 under AppData/Local), resolve legacy pins straight to the upgraded client.
            let upgradedURL = detectedPlatforms.first { detected in
                detected.candidates.contains(pinnedID)
                    && detected.entry.platform.isUserLocalExecutable(detected.entry.url, in: url)
            }?.entry.url
            let resolvedURL = upgradedURL ?? pinnedURL
            guard BottlePaths.isRegularFile(resolvedURL),
                seen.insert(BottlePaths.identity(resolvedURL)).inserted
            else { return nil }
            return PinnedProgramEntry(pin: pin, url: resolvedURL, id: "\(pin.name)//\(resolvedURL)")
        }
        let installed = detectedPlatforms.compactMap { detected -> InstalledPlatformEntry? in
            guard seen.isDisjoint(with: detected.candidates),
                seen.insert(BottlePaths.identity(detected.entry.url)).inserted
            else { return nil }
            return detected.entry
        }
        if pinnedPrograms != pins { pinnedPrograms = pins }
        if installedPrograms != installed { installedPrograms = installed }
    }

    public init(bottleUrl: URL) {
        let metadataURL = bottleUrl.appending(path: "Metadata").appendingPathExtension("plist")
        self.url = bottleUrl
        self.metadataURL = metadataURL

        do {
            self.settings = try BottleSettings.decode(from: metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to load settings for bottle `\(metadataURL.path(percentEncoded: false))`: \(error)"
            )
            self.settings = BottleSettings()
        }
        refreshProgramLibrary()
    }

    /// Encode and save the bottle settings
    private func saveSettings() {
        do {
            try settings.encode(to: self.metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to encode settings for bottle `\(self.metadataURL.path(percentEncoded: false))`: \(error)"
            )
        }
    }

    // MARK: - Equatable

    public static func == (lhs: Bottle, rhs: Bottle) -> Bool {
        return lhs.url == rhs.url
    }

    // MARK: - Hashable

    public func hash(into hasher: inout Hasher) {
        return hasher.combine(url)
    }

    // MARK: - Identifiable

    public var id: URL {
        self.url
    }
}
