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
        storedBottle.beginLaunching(exe, status: "Starting", progress: 0.3)
        vm.loadBottles()
        check(vm.bottles.contains(where: { $0 === storedBottle }) && storedBottle.isLaunching(exe), "refresh reuses live bottle and launch state")
        let newBottle = try await vm.createIsolatedBottle(named: "New user name")
        check(newBottle.url.deletingLastPathComponent().path == managed.path && newBottle.isAvailable, "explicit creation stays in injected managed directory")
        check(newBottle.settings.name == "New user name", "creation saves user name")
        check(try Data(contentsOf: index) == untouchedIndex && fm.fileExists(atPath: external.path),
              "creation leaves unrelated index and external directories untouched")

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
