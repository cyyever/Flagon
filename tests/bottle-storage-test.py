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
public struct PEFile { public init(url: URL) throws {} }
struct GamingPlatform: Sendable { let name: String; let installedExecutablePaths: [String] }
struct LegacyIndex: Encodable { let fileVersion = SemanticVersion(9, 0, 0); let paths: [URL] }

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
        let data = BottleData(directory: managed, legacyIndex: index)
        check(data.loadBottles().isEmpty, "empty discovery")
        check(!fm.fileExists(atPath: managed.path) && !fm.fileExists(atPath: index.path), "discovery creates no storage")
        let prefix = managed.appending(path: "managed")
        let external = root.appending(path: "external")
        let unavailable = root.appending(path: "unmounted")
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try Data().write(to: managed.appending(path: "not-a-prefix"))
        let exe = prefix.appending(path: "Launch.exe")
        try Data().write(to: exe)
        let alias = managed.appending(path: "alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: prefix)
        let encoder = PropertyListEncoder()
        try encoder.encode(LegacyIndex(paths: [prefix, external, unavailable])).write(to: index)
        let before = try snapshot(root)
        let bottles = data.loadBottles()
        check(bottles.count == 3, "managed discovery and external bookmarks deduplicate aliases")
        check(bottles.filter(\.isAvailable).count == 2, "availability follows directories, without metadata")
        check(try snapshot(root) == before, "discovery and missing settings are read-only")

        let discoveryRoot = root.appending(path: "discovery-regression")
        let managedRoot = discoveryRoot.appending(path: "Bottles")
        let deletedPrefix = managedRoot.appending(path: "deleted")
        let livePrefix = managedRoot.appending(path: "live")
        let neighboringPrefix = discoveryRoot.appending(path: "Bottles-old/unmounted")
        let discoveryIndex = discoveryRoot.appending(path: "BottleVM.plist")
        try fm.createDirectory(at: deletedPrefix, withIntermediateDirectories: true)
        try fm.createDirectory(at: livePrefix, withIntermediateDirectories: true)
        let legacyDeleted = managedRoot.appending(path: "../Bottles/deleted")
        try encoder.encode(LegacyIndex(paths: [legacyDeleted, neighboringPrefix])).write(to: discoveryIndex)
        let discovery = BottleData(directory: managedRoot, legacyIndex: discoveryIndex)
        let previouslyDiscovered = discovery.loadBottles()
        try fm.removeItem(at: deletedPrefix)
        let beforeRediscovery = try snapshot(discoveryRoot)
        let rediscovered = discovery.loadBottles(reusing: previouslyDiscovered)
        check(rediscovered.count == 2 && !rediscovered.contains { $0.url.standardizedFileURL.path == deletedPrefix.path },
              "deleted managed directories are not revived by the legacy index")
        check(rediscovered.contains { $0.url.path == neighboringPrefix.path && !$0.isAvailable },
              "neighboring directory names remain external bookmarks for remount")
        check(try snapshot(discoveryRoot) == beforeRediscovery, "rediscovery does not rewrite legacy bookmarks")

        guard let bottle = bottles.first(where: { $0.url.resolvingSymlinksInPath().path == prefix.path }) else { fatalError() }
        let beforeProgram = try snapshot(root)
        let program = Program(url: exe, bottle: bottle)
        check(try snapshot(root) == beforeProgram, "opening Program creates no settings directory")
        program.settings.locale = .japanese
        program.settings.environment = ["CUSTOM": "kept"]
        let restored = Program(url: exe, bottle: bottle)
        check(restored.settings.locale == .japanese && restored.settings.environment == ["CUSTOM": "kept"], "explicit program edits persist locale and env")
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
        var plist = try PropertyListSerialization.propertyList(from: encoder.encode(settings), format: nil) as! [String: Any]
        plist["fileVersion"] = ["major": 99, "minor": 0, "patch": 0, "preRelease": "", "build": ""]
        plist["futureSetting"] = "preserve on read"
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: metadata)
        let saved = try snapshot(root)
        let future = Bottle(bottleUrl: prefix)
        check(future.settings.name == "User name" && future.settings.pins.count == 3, "future schema preserves names and missing or duplicate pins")
        check(future.pinnedPrograms.count == 1, "display hides missing pins and duplicates without deleting preferences")
        check(try snapshot(root) == saved, "future schema viewing does not rewrite files")

        let vm = BottleVM()
        vm.bottlesList = data
        vm.bottles = [future]
        future.beginLaunching(exe, status: "Starting", progress: 0.3)
        vm.loadBottles()
        check(vm.bottles.contains(where: { $0 === future }) && future.isLaunching(exe), "refresh reuses live bottle and launch state")
        let newBottle = try await vm.createIsolatedBottle(named: "New user name")
        check(newBottle.url.deletingLastPathComponent().path == managed.path && newBottle.isAvailable, "explicit creation stays in injected managed directory")
        check(newBottle.settings.name == "New user name", "creation saves user name")
        check(try Data(contentsOf: index) == encoder.encode(LegacyIndex(paths: [prefix, external, unavailable])), "creation leaves legacy index untouched")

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
        try Data("bad program plist".utf8).write(to: restored.settingsURL)
        let damagedProgram = try snapshot(root)
        _ = Program(url: exe, bottle: corrupt)
        check(try snapshot(root) == damagedProgram, "viewing corrupt program preferences is read-only")
        print("PASS all bottle storage cases")
    }
}
''')
        binary = work / 'probe'
        files = [
            'Core/SemanticVersion.swift', 'Core/Extensions/Bundle+Extensions.swift',
            'Core/Extensions/Logger+Extensions.swift', 'Core/Bottles/BottleData.swift',
            'Core/Bottles/BottleSettings.swift', 'Core/Bottles/ProgramSettings.swift',
            'Core/Bottles/Bottle.swift', 'Core/Bottles/Program.swift', 'Models/BottleVM.swift',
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
