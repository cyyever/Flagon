// Copyright (c) 2026 cyy. All rights reserved.

import Foundation
import os.log

public final class Bottle: ObservableObject, Equatable, Hashable, Identifiable, @unchecked Sendable {
    public struct PinnedProgramEntry: Identifiable, Equatable, Sendable {
        public let pin: PinnedProgram
        public let url: URL
        public let id: String
    }

    public struct InstalledPlatformEntry: Identifiable, Equatable, Sendable {
        public let platform: GamingPlatform
        public let url: URL
        public var id: String { "\(platform.id)//\(url)" }
    }

    public let url: URL
    public var id: URL { url }

    private let metadataURL: URL
    private var detectedPlatforms: [(platform: GamingPlatform, url: URL)] = []
    private var candidateIdentitiesByPlatform: [String: Set<String>] = [:]
    private var libraryWatcher: DirectoryEventWatcher?

    @Published public var settings: BottleSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
            if settings.pins != oldValue.pins {
                updateProgramLibrary()
            }
        }
    }

    @Published public var launchingPrograms: Set<URL> = []
    @Published public var runningPrograms: Set<URL> = []
    @Published public var launchingStatus: String?
    @Published public var launchingProgress: Double = 0

    @Published public private(set) var pinnedPrograms: [PinnedProgramEntry] = []
    @Published public private(set) var installedPrograms: [InstalledPlatformEntry] = []

    public var isAvailable: Bool {
        var isDirectory: ObjCBool = false
        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        return FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    public var visibleProgramURLs: [URL] {
        pinnedPrograms.map(\.url) + installedPrograms.map(\.url)
    }

    public init(bottleUrl: URL) {
        self.url = bottleUrl
        self.metadataURL = bottleUrl.appending(path: "Metadata").appendingPathExtension("plist")
        do {
            self.settings = try BottleSettings.decode(from: metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to decode bottle settings at \(self.metadataURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            self.settings = BottleSettings()
        }
        refreshProgramLibrary()
    }

    // MARK: - Launch & Running State

    @MainActor
    public func isLaunching(_ programURL: URL) -> Bool {
        let target = programURL.standardizedFileURL.path
        return launchingPrograms.contains { $0.standardizedFileURL.path == target }
    }

    @MainActor
    public func isRunning(_ programURL: URL) -> Bool {
        let target = programURL.standardizedFileURL.path
        return runningPrograms.contains { $0.standardizedFileURL.path == target }
    }

    @MainActor
    public func updateRunningPrograms(_ running: Set<URL>) {
        guard runningPrograms != running else { return }
        runningPrograms = running
    }

    @MainActor
    public func beginLaunching(_ programURL: URL, status: String, progress: Double = 0.12) {
        launchingPrograms.insert(programURL.standardizedFileURL)
        launchingStatus = status
        launchingProgress = min(max(progress, 0), 1)
    }

    @MainActor
    public func updateLaunchingStatus(_ status: String, progress: Double? = nil) {
        guard !launchingPrograms.isEmpty else { return }
        launchingStatus = status
        if let progress {
            launchingProgress = min(max(progress, launchingProgress), 1)
        }
    }

    @MainActor
    public func updateLaunchingProgress(_ progress: Double) {
        guard !launchingPrograms.isEmpty else { return }
        launchingProgress = min(max(progress, launchingProgress), 1)
    }

    @MainActor
    public func endLaunching(_ programURL: URL) {
        let target = programURL.standardizedFileURL.path
        launchingPrograms = launchingPrograms.filter { $0.standardizedFileURL.path != target }
        if launchingPrograms.isEmpty {
            launchingStatus = nil
            launchingProgress = 0
        }
    }

    // MARK: - Program Library

    public func refreshProgramLibrary() {
        guard isAvailable else {
            detectedPlatforms = []
            candidateIdentitiesByPlatform = [:]
            updateProgramLibrary()
            return
        }

        var detected: [(platform: GamingPlatform, url: URL)] = []
        var candidates: [String: Set<String>] = [:]
        for platform in GamingPlatform.all {
            candidates[platform.id] = Set(platform.executableCandidates(in: url).map(BottlePaths.identity))
            if let installed = platform.installedExecutable(in: url) {
                detected.append((platform: platform, url: installed))
            }
        }
        detectedPlatforms = detected
        candidateIdentitiesByPlatform = candidates
        updateProgramLibrary()
    }

    public func resolvedProgramURL(for requestedURL: URL) -> URL {
        let requestedIdentity = BottlePaths.identity(requestedURL)
        for platform in GamingPlatform.all {
            let candidates = platform.executableCandidates(in: url)
            if candidates.contains(where: { BottlePaths.identity($0) == requestedIdentity }) {
                return platform.installedExecutable(in: url) ?? requestedURL
            }
        }
        return requestedURL
    }

    public func startWatchingProgramLibrary() {
        guard libraryWatcher == nil else { return }
        let handler: @MainActor (DirectoryEventWatcher.Batch) -> Void = { [weak self] batch in
            guard let self else { return }
            if batch.requiresRescan || self.programLibraryAffected(by: batch.directories) {
                self.refreshProgramLibrary()
            }
        }
        libraryWatcher = DirectoryEventWatcher(root: url, handler: handler)
            ?? DirectoryEventWatcher(rescanningEvery: .seconds(5), handler: handler)
    }

    func programLibraryAffected(by changedDirectories: [String]) -> Bool {
        guard !changedDirectories.isEmpty else { return false }

        var watchedDirectories: [[String]] = []
        for platform in GamingPlatform.all {
            for candidate in platform.executableCandidates(in: url) {
                watchedDirectories.append(
                    BottlePaths.components(candidate.deletingLastPathComponent()).map { $0.lowercased() }
                )
            }
        }
        for pin in settings.pins {
            guard let pinURL = pin.url, BottlePaths.contains(pinURL, in: url) else { continue }
            watchedDirectories.append(
                BottlePaths.components(pinURL.deletingLastPathComponent()).map { $0.lowercased() }
            )
        }

        for changedDirectory in changedDirectories {
            let changedComponents = BottlePaths.components(URL(fileURLWithPath: changedDirectory))
                .map { $0.lowercased() }
            guard !changedComponents.isEmpty else { continue }
            if watchedDirectories.contains(where: { $0.starts(with: changedComponents) }) {
                return true
            }
        }
        return false
    }

    private func updateProgramLibrary() {
        let detectedByPlatformID = Dictionary(
            uniqueKeysWithValues: detectedPlatforms.map { ($0.platform.id, $0) }
        )

        var seenIdentities: Set<String> = []
        var pinnedPlatformIDs: Set<String> = []
        var nextPinned: [PinnedProgramEntry] = []

        for pin in settings.pins {
            guard let rawURL = pin.url else { continue }
            let rawIdentity = BottlePaths.identity(rawURL)

            var resolvedURL = rawURL
            for (platformID, candidateIdentities) in candidateIdentitiesByPlatform
                where candidateIdentities.contains(rawIdentity)
            {
                pinnedPlatformIDs.insert(platformID)
                if let detected = detectedByPlatformID[platformID],
                   detected.platform.isUserLocalExecutable(detected.url, in: url)
                {
                    resolvedURL = detected.url
                }
            }

            guard BottlePaths.isRegularFile(resolvedURL) else { continue }
            let resolvedIdentity = BottlePaths.identity(resolvedURL)
            guard seenIdentities.insert(resolvedIdentity).inserted else { continue }

            for (platformID, candidateIdentities) in candidateIdentitiesByPlatform
                where candidateIdentities.contains(resolvedIdentity)
            {
                pinnedPlatformIDs.insert(platformID)
            }

            nextPinned.append(PinnedProgramEntry(pin: pin, url: resolvedURL, id: resolvedIdentity))
        }

        var nextInstalled: [InstalledPlatformEntry] = []
        for entry in detectedPlatforms {
            guard !pinnedPlatformIDs.contains(entry.platform.id) else { continue }
            guard BottlePaths.isRegularFile(entry.url) else { continue }
            let identity = BottlePaths.identity(entry.url)
            guard seenIdentities.insert(identity).inserted else { continue }
            nextInstalled.append(InstalledPlatformEntry(platform: entry.platform, url: entry.url))
        }

        if pinnedPrograms != nextPinned {
            pinnedPrograms = nextPinned
        }
        if installedPrograms != nextInstalled {
            installedPrograms = nextInstalled
        }
    }

    private func saveSettings() {
        do {
            try settings.encode(to: metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to save bottle settings at \(self.metadataURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - Equatable & Hashable

    public static func == (lhs: Bottle, rhs: Bottle) -> Bool {
        lhs.url == rhs.url
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
}
