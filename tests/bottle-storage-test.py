#!/usr/bin/env python3
"""Exercise actual Swift bottle models in temporary storage, without touching user data."""

import argparse
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--swiftc', required=True)
    parser.add_argument('--sdk', required=True)
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix='flagon-bottle-storage-') as temporary:
        work = Path(temporary)
        source = work / 'Probe.swift'
        source.write_text(r'''@_exported import Combine
import Foundation

// Non-storage dependencies; the persisted models below are production sources.

@MainActor enum InstallerCalls {
    static var downloads = 0
    static var mono = 0
    static var installers = 0
    static var launched: [URL] = []
    static var clientToInstall: URL?
    static var failAfterInstall = false
}
enum InstallerProbeError: Error { case failed }
enum NativeHttpBridge {
    @MainActor static func download(from: URL, to: URL, displayName: String,
                                   onStatus: (@Sendable (String, Double?) -> Void)?) async throws {
        InstallerCalls.downloads += 1
        try Data([0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]).write(to: to)
    }
}
enum WineMonoInstaller {
    @MainActor static func ensureInstalled(in bottle: Bottle,
                                          onStatus: (@Sendable (String, Double?) -> Void)?) async throws {
        InstallerCalls.mono += 1
    }
}
enum Wine {
    @MainActor static func runProgram(at: URL, args: [String], bottle: Bottle, waitForExit: Bool) async throws {
        precondition(waitForExit)
        InstallerCalls.installers += 1
        if let client = InstallerCalls.clientToInstall {
            try FileManager.default.createDirectory(at: client.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("installed client".utf8).write(to: client)
        }
        if InstallerCalls.failAfterInstall { throw InstallerProbeError.failed }
    }
}
enum GogGalaxy {
    static func isGalaxyClient(_ url: URL) -> Bool { false }
    static func clearStaleLocks(in bottle: Bottle) {}
}
extension Program {
    func launch() async { await MainActor.run { InstallerCalls.launched.append(url) } }
}

@main @MainActor struct Probe {
    static let fm = FileManager.default
    static func snapshot(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        if let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in entries {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
                if values.isSymbolicLink == true {
                    result[url.path] = "link:\(try fm.destinationOfSymbolicLink(atPath: url.path))"
                } else {
                    result[url.path] = values.isDirectory == true ? "directory" :
                        "\(try Data(contentsOf: url).base64EncodedString())@\(String(describing: values.contentModificationDate))"
                }
            }
        }
        return result
    }
    static func check(_ condition: @autoclosure () throws -> Bool, _ name: String) {
        precondition(try! condition(), name)
        FileHandle.standardOutput.write(Data("PASS \(name)\n".utf8))
    }
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let managed = root.appending(path: "Bottles")
        let index = root.appending(path: "BottleVM.plist")
        let data = BottleData(directory: managed)
        check(data.loadBottles().isEmpty, "empty discovery")
        check(!fm.fileExists(atPath: managed.path) && !fm.fileExists(atPath: index.path), "discovery creates no storage")
        let prefix = managed.appending(path: "managed")
        let external = root.appending(path: "Bottles-old")
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try Data().write(to: managed.appending(path: "not-a-prefix"))
        let exe = prefix.appending(path: "Launch.exe")
        try Data().write(to: exe)
        // Use a separate bottle for file-open probes to leave discovery fixtures alone.
        let openBottle = Bottle(bottleUrl: external)
        let game = external.appending(path: "Game.EXE")
        let msi = external.appending(path: "Game.mSi")
        let bat = external.appending(path: "Run.bat")
        let setup = external.appending(path: "GameSETUP.exe")
        let text = external.appending(path: "Game.txt")
        let folder = external.appending(path: "Folder.exe")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for url in [game, msi, bat, setup, text] { try Data().write(to: url) }
        check(ProgramFile(text) == nil && ProgramFile(folder) == nil &&
              ProgramFile(external.appending(path: "Missing.exe")) == nil &&
              ProgramFile(URL(string: "https://example.invalid/Game.exe")!) == nil,
              "only supported regular files can enter the launch queue")
        let files = [game, msi, bat, setup].compactMap(ProgramFile.init)
        check(files.map(\.url) == [game, msi, bat, setup], "exe, msi and bat ignore extension case")
        var requests = ProgramOpenQueue()
        for file in files { requests.enqueue(file) }
        requests.enqueue(files[0])
        check(requests.next(whenReady: false) == nil, "setup and pending installers delay file opens")
        for file in files {
            check(requests.next(whenReady: true) == file, "files open in the order received")
            requests.enqueue(file)
            _ = file.prepare(in: openBottle)
            requests.finish(file)
        }
        check(requests.next(whenReady: true) == nil, "repeat events during preparation do not duplicate launches")
        requests.enqueue(files[0])
        check(requests.next(whenReady: true) == files[0], "completed files can be opened again")
        check(openBottle.settings.pins == [PinnedProgram(name: "Game", url: game)],
              "only normal executables are pinned automatically")

        let alias = managed.appending(path: "alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: prefix)
        let encoder = PropertyListEncoder()
        let untouchedIndex = Data("Old index is not used by current discovery".utf8)
        try untouchedIndex.write(to: index)
        let before = try snapshot(root)
        let bottles = data.loadBottles()
        check(bottles.count == 1, "only managed directories are discovered and aliases deduplicated")
        check(bottles.filter(\.isAvailable).count == 1, "availability follows directories, without metadata")
        check(try snapshot(root) == before, "discovery and missing settings are read-only")

        let deletedPrefix = managed.appending(path: "deleted")
        try fm.createDirectory(at: deletedPrefix, withIntermediateDirectories: true)
        let previouslyDiscovered = data.loadBottles(reusing: bottles)
        try fm.removeItem(at: deletedPrefix)
        let rediscovered = data.loadBottles(reusing: previouslyDiscovered)
        check(rediscovered.count == 1 && rediscovered[0] === bottles[0],
              "deleted directories disappear while surviving live objects remain")

        guard let bottle = bottles.first(where: { $0.url.resolvingSymlinksInPath().path == prefix.path }) else { fatalError() }
        let beforeProgram = try snapshot(root)
        let program = Program(url: exe, bottle: bottle)
        check(program.id != Program(url: exe, bottle: openBottle).id, "program identity includes the bottle")
        check(try snapshot(root) == beforeProgram, "opening Program creates no settings directory")
        let labels = ["Deutsch", "English", "Español", "Français", "Italiano", "日本語",
                      "한국어", "Русский", "Українська", "ไทย", "简体中文", "繁體中文"]
        check(ProgramLocale.allCases.dropFirst().map(\.displayName) == labels, "native language picker labels")
        check(ProgramLocale.auto.launchEnvironment.isEmpty, "automatic language adds no overrides")
        for locale in ProgramLocale.allCases.dropFirst() {
            let code = locale == .chineseSimplified ? "zh_CN" : locale == .chineseTraditional ? "zh_TW" : locale.rawValue
            check(locale.launchEnvironment == ["LC_ALL": code + ".UTF-8"], "explicit language sets only LC_ALL")
        }
        let obsolete = prefix.appending(path: "Program Settings/Launch.exe.plist")
        try fm.createDirectory(at: obsolete.deletingLastPathComponent(), withIntermediateDirectories: true)
        let ignored = try encoder.encode(["locale": "ja_JP.UTF-8", "environment": "unused"])
        try ignored.write(to: obsolete)
        let languageFile = prefix.appending(path: "Languages.plist")
        let initial = Bottle(bottleUrl: prefix)
        check(initial[localeFor: exe] == .auto, "per-executable settings no longer affect launch")
        initial[localeFor: exe] = .auto
        check(!fm.fileExists(atPath: languageFile.path), "automatic selection creates no file")
        let otherExe = prefix.appending(path: "games/Launch.exe")
        try fm.createDirectory(at: otherExe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: otherExe)
        initial[localeFor: exe] = .japanese
        initial[localeFor: otherExe] = .english
        let restored = Bottle(bottleUrl: prefix)
        check(restored[localeFor: exe] == .japanese && restored[localeFor: otherExe] == .english,
              "programs with the same filename keep independent languages")
        check(restored[localeFor: alias.appending(path: "Launch.exe")] == .japanese,
              "aliases resolve to the same executable language")
        restored[localeFor: exe] = .auto
        let savedLanguages = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: languageFile))
        check(savedLanguages == [BottlePaths.identity(otherExe): "en_US"], "only explicit language identifiers are stored")
        check(try Data(contentsOf: obsolete) == ignored, "old preferences are left untouched")
        program.pinned = true
        program.pinned = true
        check(bottle.settings.pins.count == 1, "pinning twice adds only one pin")
        bottle.settings.pins = []
        check(!program.pinned, "pin state derives from bottle preferences")

        let metadata = prefix.appending(path: "Metadata.plist")
        var settings = BottleSettings()
        settings.name = "User name"
        settings.pins = [PinnedProgram(name: "Custom app name", url: exe),
                         PinnedProgram(name: "Duplicate", url: exe),
                         PinnedProgram(name: "Temporarily missing", url: prefix.appending(path: "Gone.exe"))]
        let currentData = try encoder.encode(settings)
        try currentData.write(to: metadata)
        let saved = try snapshot(root)
        let storedBottle = Bottle(bottleUrl: prefix)
        check(storedBottle.settings.name == "User name" && storedBottle.settings.pins.count == 3, "current schema retains names and missing or duplicate pins")
        check(storedBottle.pinnedPrograms.count == 1, "display hides missing pins and duplicates without deleting preferences")
        check(try snapshot(root) == saved, "viewing current settings does not rewrite files")

        var plist = try PropertyListSerialization.propertyList(from: currentData, format: nil) as! [String: Any]
        plist["fileVersion"] = ["major": 99, "minor": 0, "patch": 0, "preRelease": "", "build": ""]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: metadata)
        let unsupported = try snapshot(root)
        check((try? BottleSettings.decode(from: metadata)) == nil, "unsupported schema is rejected")
        _ = Bottle(bottleUrl: prefix)
        check(try snapshot(root) == unsupported, "viewing unsupported settings does not overwrite data")
        var missingField = try PropertyListSerialization.propertyList(from: currentData, format: nil) as! [String: Any]
        missingField.removeValue(forKey: "info")
        let incomplete = try PropertyListSerialization.data(fromPropertyList: missingField, format: .xml, options: 0)
        check((try? PropertyListDecoder().decode(BottleSettings.self, from: incomplete)) == nil,
              "missing required current-schema fields are rejected")
        try currentData.write(to: metadata)

        let vm = BottleVM()
        vm.bottlesList = data
        vm.bottles = [storedBottle]
        check(vm.bottleContaining(fileURL: exe) === storedBottle,
              "external launch reuses its existing bottle")
        let trailingBottle = Bottle(bottleUrl: URL(fileURLWithPath: prefix.path + "/", isDirectory: true))
        vm.bottles = [trailingBottle]
        check(vm.bottleContaining(fileURL: exe) === trailingBottle,
              "directory URL trailing slash does not create a new bottle")
        let routedBottle = try await vm.bottleForExternalFile(exe)
        check(routedBottle === trailingBottle,
              "external-file routing retains the trailing-slash bottle object")
        let aliasBottle = Bottle(bottleUrl: alias)
        vm.bottles = [aliasBottle]
        check(vm.bottleContaining(fileURL: exe) === aliasBottle,
              "real executable matches a symlinked bottle directory")
        vm.bottles = [storedBottle]
        check(vm.bottleContaining(fileURL: alias.appending(path: "Launch.exe")) === storedBottle,
              "symlinked executable path matches the real bottle directory")
        let unusual = prefix.appending(path: "With spaces # 百分号%", directoryHint: .isDirectory)
        try fm.createDirectory(at: unusual, withIntermediateDirectories: true)
        let unusualExe = unusual.appending(path: "Launcher.exe")
        try Data().write(to: unusualExe)
        check(vm.bottleContaining(fileURL: URL(string: unusualExe.absoluteString)!) === storedBottle,
              "percent-encoded and Unicode file URLs retain their bottle")
        let sibling = managed.appending(path: "managed-other", directoryHint: .isDirectory)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        let siblingExe = sibling.appending(path: "Launch.exe")
        try Data().write(to: siblingExe)
        check(vm.bottleContaining(fileURL: siblingExe) == nil,
              "similar directory name does not match a bottle prefix")
        let outsideExe = external.appending(path: "Outside.exe")
        try Data().write(to: outsideExe)
        let outsideLink = prefix.appending(path: "outside", directoryHint: .isDirectory)
        try fm.createSymbolicLink(at: outsideLink, withDestinationURL: external)
        check(vm.bottleContaining(fileURL: outsideLink.appending(path: "Outside.exe")) == nil,
              "symlink escaping the bottle does not claim an external executable")
        let gone = managed.appending(path: "gone", directoryHint: .isDirectory)
        try fm.createDirectory(at: gone, withIntermediateDirectories: true)
        let missingBottle = Bottle(bottleUrl: gone)
        try fm.removeItem(at: gone)
        vm.bottles = [missingBottle, storedBottle]
        check(vm.bottleContaining(fileURL: gone.appending(path: "Launch.exe")) == nil,
              "a deleted bottle cannot receive an external launch")
        check(vm.bottleContaining(fileURL: URL(string: "https://example.invalid/Launch.exe")!) == nil,
              "non-file URLs cannot match a bottle")
        vm.bottles = [storedBottle]

        // External installation is discovered from Wine files, without rewriting preferences.
        let platformBottle = Bottle(bottleUrl: prefix)
        platformBottle.settings.pins = []
        let epic = GamingPlatform.all.first { $0.id == "epic" }!
        let epic64 = epic.executableCandidates(in: prefix)[0]
        let epic32 = epic.executableCandidates(in: prefix)[1]
        for client in [epic64, epic32] {
            try fm.createDirectory(at: client.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("client fixture".utf8).write(to: client)
        }
        let beforeDiscovery = try snapshot(root)
        platformBottle.refreshProgramLibrary()
        check(platformBottle.installedPrograms.map(\.url) == [epic64],
              "externally installed launcher is visible without a pin; first candidate wins")
        check(platformBottle.visibleProgramURLs == [epic64] && platformBottle.settings.pins.isEmpty,
              "process polling includes the unpinned visible launcher")
        check(try snapshot(root) == beforeDiscovery, "platform discovery persists no installation state")
        let epicProgram = Program(url: epic32, bottle: platformBottle)
        epicProgram.pin(name: "My Epic")
        check(platformBottle.pinnedPrograms.first?.pin.name == "My Epic" && platformBottle.installedPrograms.isEmpty,
              "a pin for any platform variant suppresses the discovered duplicate and keeps its name")
        try await GamingPlatformInstaller.install(epic, in: platformBottle)
        check(InstallerCalls.launched == [epic32] && platformBottle.settings.pins.count == 1
              && platformBottle.settings.pins.first?.name == "My Epic",
              "add-platform preserves the explicitly pinned variant and custom name")
        epicProgram.pinned = false
        platformBottle.refreshProgramLibrary()
        check(platformBottle.settings.pins.isEmpty && platformBottle.installedPrograms.count == 1,
              "unpin survives refresh while the installed launcher remains discoverable")
        try fm.removeItem(at: epic64)
        check(platformBottle.visibleProgramURLs == [epic64], "rendering and process polling use a cached snapshot")
        platformBottle.refreshProgramLibrary()
        check(platformBottle.installedPrograms.map(\.url) == [epic32], "refresh observes a removed preferred variant")
        epicProgram.pin(name: "Retain preference")
        try fm.removeItem(at: epic32)
        platformBottle.refreshProgramLibrary()
        check(platformBottle.visibleProgramURLs.isEmpty && platformBottle.settings.pins.count == 1,
              "uninstalled clients disappear without deleting user preferences")
        try fm.createDirectory(at: epic64, withIntermediateDirectories: true)
        check(epic.installedExecutable(in: prefix) == nil, "directory named exe is not an installed launcher")
        try fm.removeItem(at: epic64)
        try Data("client fixture".utf8).write(to: epic64)
        let emptyNamed = try await vm.createIsolatedBottle(named: epic.name)
        vm.bottles = [emptyNamed, platformBottle]
        let selected = try await vm.bottleForPlatform(epic)
        check(selected === platformBottle, "real installed client wins over an earlier same-name empty bottle")
        try fm.removeItem(at: epic64)

        // Epic Games Launcher v2 (per-user AppData/Local) supersedes legacy Program Files v1 pins.
        let epicV2 = prefix.appending(path: "drive_c/users/steamuser/AppData/Local/Epic Games/Launcher/EpicGamesLauncher.exe")
        try fm.createDirectory(at: epic64.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("v1 client".utf8).write(to: epic64)
        try fm.createDirectory(at: epicV2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("v2 client".utf8).write(to: epicV2)
        platformBottle.settings.pins = []
        Program(url: epic64, bottle: platformBottle).pin(name: "Epic Games")
        platformBottle.refreshProgramLibrary()
        check(epic.installedExecutable(in: prefix) == epicV2,
              "per-user Epic Games Launcher v2 takes priority over legacy Program Files v1")
        check(platformBottle.pinnedPrograms.map(\.url) == [epicV2] && platformBottle.installedPrograms.isEmpty,
              "legacy v1 Epic pin resolves directly to installed EGLv2 without duplicating the card")
        try fm.removeItem(at: epic64)
        platformBottle.refreshProgramLibrary()
        check(platformBottle.pinnedPrograms.map(\.url) == [epicV2],
              "legacy v1 Epic pin continues resolving to EGLv2 after v1 is uninstalled")
        check(platformBottle.resolvedProgramURL(for: epic64) == epicV2,
              "launch-time resolution redirects a stale legacy Epic URL to EGLv2")
        let upgraded = Program(url: epicV2, bottle: platformBottle)
        check(upgraded.pinned, "upgraded client recognizes its legacy pin")
        upgraded.renamePin(to: "  \n ")
        check(platformBottle.settings.pins.first?.name == "Epic Games", "blank pin names are ignored")
        upgraded.renamePin(to: "  Upgraded Epic  ")
        check(platformBottle.settings.pins.first == PinnedProgram(name: "Upgraded Epic", url: epic64),
              "rename keeps the original client path and trims whitespace")
        let priorLaunched = InstallerCalls.launched
        InstallerCalls.launched = []
        try await GamingPlatformInstaller.install(epic, in: platformBottle)
        check(InstallerCalls.launched == [epicV2],
              "add-platform launches upgraded EGLv2 instead of legacy pinned v1")
        InstallerCalls.launched = priorLaunched
        check(platformBottle.settings.pins.count == 1, "launching a replacement never duplicates the original pin")
        platformBottle.settings.pins.append(PinnedProgram(name: "Old duplicate", url: epicV2))
        check(platformBottle.pinnedPrograms.count == 1, "an older duplicate shares the upgraded card")
        upgraded.pinned = false
        check(platformBottle.settings.pins.isEmpty && !upgraded.pinned, "unpinning removes the original and its hidden duplicate")
        try fm.removeItem(at: prefix.appending(path: "drive_c/users/steamuser"))
        check(platformBottle.programLibraryAffected(by: [prefix.appending(path: "drive_c/users").path]),
              "removing the last Wine user affects its previously detected client")
        platformBottle.refreshProgramLibrary()
        check(platformBottle.visibleProgramURLs.isEmpty, "refresh drops the last removed user's client")
        platformBottle.settings.pins = []

        let gog = GamingPlatform.all.first { $0.id == "gog" }!
        let gogClient = gog.executableCandidates(in: prefix)[0]
        try fm.createDirectory(at: gogClient.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing GOG".utf8).write(to: gogClient)
        Program(url: gogClient, bottle: platformBottle).pin(name: "My GOG")
        try await GamingPlatformInstaller.install(gog, in: platformBottle)
        check(InstallerCalls.downloads == 0 && InstallerCalls.mono == 0 && InstallerCalls.installers == 0,
              "already installed client bypasses download, Mono and installer execution")
        check(InstallerCalls.launched == [epic32, gogClient]
              && platformBottle.pinnedPrograms.contains { $0.pin.name == "My GOG" && $0.url == gogClient },
              "existing client launches in the original bottle without overwriting its pin name")
        let fresh = try await vm.createIsolatedBottle(named: "Fresh platform")
        let steamClient = GamingPlatform.steam.executableCandidates(in: fresh.url)[0]
        InstallerCalls.clientToInstall = steamClient
        try await GamingPlatformInstaller.install(.steam, in: fresh)
        check(InstallerCalls.downloads == 1 && InstallerCalls.installers == 1
              && InstallerCalls.launched.last == steamClient && fresh.pinnedPrograms.map(\.url) == [steamClient],
              "successful new installation discovers, pins and launches the installed client")
        try await GamingPlatformInstaller.install(.steam, in: fresh)
        check(InstallerCalls.downloads == 1 && InstallerCalls.installers == 1 && fresh.settings.pins.count == 1,
              "subsequent add-platform action reuses the installed client without duplicate pins")
        let failed = try await vm.createIsolatedBottle(named: "Incomplete installer")
        let partialClient = epic.executableCandidates(in: failed.url)[0]
        InstallerCalls.clientToInstall = partialClient
        InstallerCalls.failAfterInstall = true
        var installerFailed = false
        do {
            try await GamingPlatformInstaller.install(epic, in: failed)
        } catch InstallerProbeError.failed {
            installerFailed = true
        }
        check(installerFailed && failed.visibleProgramURLs == [partialClient] && failed.settings.pins.isEmpty,
              "installer failure still refreshes installed files without pinning or hiding the error")
        check(InstallerCalls.launched.last == steamClient, "failed installer does not launch a partial client")
        InstallerCalls.failAfterInstall = false
        vm.bottles = [storedBottle]
        storedBottle.beginLaunching(exe, status: "Starting", progress: 0.3)
        vm.loadBottles()
        check(vm.bottles.contains(where: { $0 === storedBottle }) && storedBottle.isLaunching(exe), "refresh reuses live bottle and launch state")
        let newBottle = try await vm.createIsolatedBottle(named: "New user name")
        check(newBottle.url.deletingLastPathComponent().path == managed.path && newBottle.isAvailable, "explicit creation stays in injected managed directory")
        check(newBottle.settings.name == "New user name", "creation saves user name")
        check(try Data(contentsOf: index) == untouchedIndex && fm.fileExists(atPath: external.path),
              "creation leaves unrelated index and external directories untouched")

        // Keep cards live without an explicit refresh, including on hosts without FSEvents.
        let watchedRoot = newBottle.url.resolvingSymlinksInPath()
        try fm.createDirectory(at: newBottle.url.appending(path: "drive_c/users/steamuser"), withIntermediateDirectories: true)
        let liveV1 = newBottle.url.appending(path: "drive_c/Program Files (x86)/Epic Games/Launcher/Portal/Binaries/Win64/EpicGamesLauncher.exe")
        let liveV2 = newBottle.url.appending(path: "drive_c/users/steamuser/AppData/Local/Epic Games/Launcher/EpicGamesLauncher.exe")
        let affected = { (path: String) in newBottle.programLibraryAffected(by: [watchedRoot.appending(path: path).path]) }
        check(affected("drive_c/Program Files (x86)/Epic Games/Launcher/Portal/Binaries/Win64")
              && affected("drive_c/users/steamuser/AppData/Local/Epic Games/Launcher"),
              "changes in a storefront candidate directory are relevant")
        check(affected("drive_c") && affected("drive_c/program files (x86)/epic games"),
              "ancestor and case-insensitive candidate changes are relevant")
        check(!affected("drive_c/Program Files/Some Game/Data")
              && !affected("drive_c/users/steamuser/AppData/Local/EpicGamesLauncher/Saved/Logs")
              && !newBottle.programLibraryAffected(by: [root.appending(path: "elsewhere").path]),
              "unrelated game, log and out-of-bottle writes are ignored")
        func eventually(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<150 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
            return condition()
        }
        let installedIDs = { newBottle.installedPrograms.map { BottlePaths.identity($0.url) } }
        try fm.createDirectory(at: liveV1.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("v1 client".utf8).write(to: liveV1)
        let surfaced = try await eventually { installedIDs() == [BottlePaths.identity(liveV1)] }
        check(surfaced, "watcher surfaces a newly installed storefront client")
        try fm.createDirectory(at: liveV2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("v2 client".utf8).write(to: liveV2)
        try fm.removeItem(at: liveV1.deletingLastPathComponent())
        let followed = try await eventually { installedIDs() == [BottlePaths.identity(liveV2)] }
        check(followed, "watcher follows a storefront self-update to its new executable")
        try fm.removeItem(at: liveV2)
        let dropped = try await eventually { installedIDs().isEmpty }
        check(dropped, "watcher drops an uninstalled client card")

        // Exercise the fallback even on hosts where the default watcher uses FSEvents.
        var rescans = 0
        var fallback: DirectoryEventWatcher? = DirectoryEventWatcher(rescanningEvery: .milliseconds(50)) { batch in
            check(batch.requiresRescan && batch.directories.isEmpty, "fallback requests a rescan")
            rescans += 1
        }
        let released = { [weak fallback] in fallback == nil }
        let repeated = try await eventually { rescans >= 2 }
        check(repeated, "fallback continues monitoring after the first refresh")
        fallback = nil
        let stoppedAt = rescans
        try await Task.sleep(for: .milliseconds(200))
        check(released() && rescans == stoppedAt, "releasing the watcher stops fallback refreshes")

        let refreshes = Task { @MainActor in
            for _ in 0..<96 {
                vm.loadBottles()
                await Task.yield()
            }
        }
        let concurrentlyCreated = try await withThrowingTaskGroup(of: Bottle.self) { group in
            for index in 0..<32 {
                group.addTask { try await vm.createIsolatedBottle(named: "Concurrent \(index)") }
            }
            var result: [Bottle] = []
            for try await bottle in group { result.append(bottle) }
            return result
        }
        await refreshes.value
        check(concurrentlyCreated.allSatisfy { created in vm.bottles.contains { $0 === created } },
              "creation and activation refresh share the same live objects")
        for created in concurrentlyCreated {
            created.settings.pins = [PinnedProgram(name: "Created app", url: exe)]
            created.beginLaunching(exe, status: "Starting")
        }
        check(concurrentlyCreated.allSatisfy { created in
            vm.bottles.contains { $0 === created && $0.settings.pins.count == 1 && $0.isLaunching(exe) }
        }, "created-object pins and launch state remain visible after refresh")

        try Data("broken plist".utf8).write(to: metadata)
        let damaged = try snapshot(root)
        let corrupt = Bottle(bottleUrl: prefix)
        check(try snapshot(root) == damaged, "viewing corrupt settings makes no backup or reset")
        corrupt.settings.name = "Explicit replacement"
        let backups = try fm.contentsOfDirectory(at: prefix, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("Metadata.plist.corrupt-") }
        check(try backups.count == 1 && Data(contentsOf: backups[0]) == Data("broken plist".utf8), "explicit save backs up unreadable original")
        check(try BottleSettings.decode(from: metadata).name == "Explicit replacement", "explicit save replaces corrupt settings atomically")
        try Data("bad language plist".utf8).write(to: languageFile)
        let damagedProgram = try snapshot(root)
        let repaired = Bottle(bottleUrl: prefix)
        check(try snapshot(root) == damagedProgram, "viewing corrupt language settings is read-only")
        repaired[localeFor: exe] = .english
        let programBackups = try fm.contentsOfDirectory(at: prefix, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Languages.plist.corrupt-") }
        check(try programBackups.count == 1 && Data(contentsOf: programBackups[0]) == Data("bad language plist".utf8),
              "saving program languages backs up unreadable data")
        check(Bottle(bottleUrl: prefix)[localeFor: exe] == .english, "repaired language settings persist")
        print("PASS all bottle storage cases")
    }
}
''')
        binary = work / 'probe'
        files = [
            'Core/SemanticVersion.swift', 'Core/System/FlagonIdentity.swift',
            'Core/Bottles/BottleStore.swift', 'Core/Bottles/ProgramLocale.swift',
            'Core/Bottles/BottleModel.swift', 'Core/Bottles/DirectoryEventWatcher.swift',
            'Core/Bottles/ProgramFile.swift', 'Core/Bottles/ProgramModel.swift', 'Models/BottleManager.swift',
            'Core/Bottles/BottlePaths.swift', 'Core/Platforms/GamingPlatform.swift',
            'Core/Platforms/GamingPlatformInstaller.swift',
        ]
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(binary),
            *[str(repo / 'Flagon' / name) for name in files], str(source),
        ], check=True)
        fixtures = work / 'fixtures'
        fixtures.mkdir()
        subprocess.run([str(binary), str(fixtures)], check=True)


if __name__ == '__main__':
    main()
