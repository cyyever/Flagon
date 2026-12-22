// Copyright (c) 2026 cyy. All rights reserved.

import Combine
import Foundation
import os.log

public final class Bottle: ObservableObject, Equatable, Hashable, Identifiable, @unchecked Sendable {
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
    private var libraryWatcher: DirectoryEventWatcher?

    @Published public var settings: BottleSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
            if settings.pins != oldValue.pins {
                refreshProgramLibrary()
            }
        }
    }

    @Published public var launchingPrograms: Set<URL> = []
    @Published public var runningPrograms: Set<URL> = []
    @Published public var launchingStatus: String?
    @Published public var launchingProgress: Double = 0

    @Published public private(set) var pinnedPrograms: [PinnedProgram] = []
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
        var seen = Set<String>()
        let pins = settings.pins.filter { pin in
            BottlePaths.isRegularFile(pin.url) && seen.insert(BottlePaths.identity(pin.url)).inserted
        }

        var installed: [InstalledPlatformEntry] = []
        if isAvailable {
            for platform in GamingPlatform.all {
                let candidates = platform.executableCandidates(in: url)
                guard let client = candidates.first(where: BottlePaths.isRegularFile),
                    !candidates.contains(where: { seen.contains(BottlePaths.identity($0)) })
                else { continue }
                seen.insert(BottlePaths.identity(client))
                installed.append(InstalledPlatformEntry(platform: platform, url: client))
            }
        }

        if pinnedPrograms != pins { pinnedPrograms = pins }
        if installedPrograms != installed { installedPrograms = installed }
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
        var programs = installedPrograms.map(\.url)
        programs += GamingPlatform.all.flatMap { $0.executableCandidates(in: url) }
        programs += settings.pins.map(\.url).filter { BottlePaths.contains($0, in: url) }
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
        let target = BottlePaths.identity(executable)
        return settings.pins.first { BottlePaths.identity($0.url) == target }
    }

    @MainActor
    func renamePin(for executable: URL, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = BottlePaths.identity(executable)
        guard !trimmed.isEmpty,
            let index = settings.pins.firstIndex(where: { BottlePaths.identity($0.url) == target })
        else { return }
        settings.pins[index].name = trimmed
    }

    @MainActor
    func unpin(_ executable: URL) {
        let target = BottlePaths.identity(executable)
        settings.pins.removeAll { BottlePaths.identity($0.url) == target }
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
