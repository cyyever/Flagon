// Copyright (c) 2026 cyy. All rights reserved.

import Combine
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
    private let languageFile: SettingsFile<[String: ProgramLocale]>
    @Published private var languages: [String: ProgramLocale] = [:]
    private var detectedPlatforms: [(platform: GamingPlatform, url: URL)] = []
    private var candidateIdentitiesByPlatform: [String: Set<String>] = [:]
    // Index both the saved and current executable. A client update can
    // collapse several historical pins into one visible card.
    private var pinIndicesByProgram: [String: [Int]] = [:]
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
        self.metadataURL = bottleUrl.appending(path: "Metadata.plist")
        self.languageFile = SettingsFile(url: bottleUrl.appending(path: "Languages.plist"))
        do {
            self.settings = try BottleSettings.decode(from: metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to decode bottle settings at \(self.metadataURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            self.settings = BottleSettings()
        }
        do {
            languages = try languageFile.read() ?? [:]
        } catch {
            Logger.wineKit.error("Could not load program languages: \(error)")
        }
        refreshProgramLibrary()
    }

    @MainActor
    subscript(localeFor executable: URL) -> ProgramLocale {
        get { languages[BottlePaths.identity(executable)] ?? .auto }
        set {
            let path = BottlePaths.identity(executable)
            guard newValue != (languages[path] ?? .auto) else { return }
            var updated = languages
            updated[path] = newValue == .auto ? nil : newValue
            do {
                try languageFile.save(updated)
                languages = updated
            } catch {
                Logger.wineKit.error("Could not save program language: \(error)")
            }
        }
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
        libraryWatcher =
            DirectoryEventWatcher(root: url, handler: handler)
            ?? DirectoryEventWatcher(rescanningEvery: .seconds(5), handler: handler)
    }

    func programLibraryAffected(by changedDirectories: [String]) -> Bool {
        guard !changedDirectories.isEmpty else { return false }

        // A per-user client drops out of executableCandidates as soon as
        // its user directory is removed. Keep the last discovery in scope.
        var programs = detectedPlatforms.map(\.url)
        programs += GamingPlatform.all.flatMap { $0.executableCandidates(in: url) }
        programs += settings.pins.compactMap(\.url).filter { BottlePaths.contains($0, in: url) }
        let watchedDirectories = programs.map { program in
            BottlePaths.components(program.deletingLastPathComponent()).map { $0.lowercased() }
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

    @MainActor
    func pin(for executable: URL) -> PinnedProgram? {
        guard let index = pinIndicesByProgram[BottlePaths.identity(executable)]?.first else { return nil }
        return settings.pins[index]
    }

    @MainActor
    func renamePin(for executable: URL, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = pinIndicesByProgram[BottlePaths.identity(executable)]?.first else { return }
        settings.pins[index].name = trimmed
    }

    @MainActor
    func unpin(_ executable: URL) {
        guard let indices = pinIndicesByProgram[BottlePaths.identity(executable)] else { return }
        var remaining = settings.pins
        for index in indices.reversed() { remaining.remove(at: index) }
        settings.pins = remaining
    }

    private func updateProgramLibrary() {
        let detectedByPlatformID = Dictionary(
            uniqueKeysWithValues: detectedPlatforms.map { ($0.platform.id, $0) }
        )

        var seenIdentities: Set<String> = []
        var pinnedPlatformIDs: Set<String> = []
        var nextPinned: [PinnedProgramEntry] = []

        var indices: [String: [Int]] = [:]
        for (index, pin) in settings.pins.enumerated() {
            guard let rawURL = pin.url else { continue }
            let rawIdentity = BottlePaths.identity(rawURL)
            indices[rawIdentity, default: []].append(index)

            var resolvedURL = rawURL
            for (platformID, candidateIdentities) in candidateIdentitiesByPlatform
            where candidateIdentities.contains(rawIdentity) {
                pinnedPlatformIDs.insert(platformID)
                if let detected = detectedByPlatformID[platformID],
                    detected.platform.isUserLocalExecutable(detected.url, in: url)
                {
                    resolvedURL = detected.url
                }
            }

            guard BottlePaths.isRegularFile(resolvedURL) else { continue }
            let resolvedIdentity = BottlePaths.identity(resolvedURL)
            if resolvedIdentity != rawIdentity { indices[resolvedIdentity, default: []].append(index) }
            guard seenIdentities.insert(resolvedIdentity).inserted else { continue }

            for (platformID, candidateIdentities) in candidateIdentitiesByPlatform
            where candidateIdentities.contains(resolvedIdentity) {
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

        pinIndicesByProgram = indices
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
