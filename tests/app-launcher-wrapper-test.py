#!/usr/bin/env python3
"""Exercise AppLauncherWrapper bundle creation, cache hits, runtime refresh, and display names."""

import argparse
from pathlib import Path
import plistlib
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--swiftc', required=True)
    parser.add_argument('--sdk', required=True)
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix='flagon-wrapper-test-') as temporary:
        work = Path(temporary).resolve()
        probe = work / 'Probe'
        source = work / 'Probe.swift'
        source.write_text(r'''import Foundation

@main struct Probe {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let gameContents = root.appending(path: "Game.app/Contents", directoryHint: .isDirectory)
        let wrappers = root.appending(path: "AppLaunchers.noindex", directoryHint: .isDirectory)

        let runtime1 = try WineRuntime(contentsURL: gameContents)
        let epicExe = try AppLauncherWrapper.prepare(displayName: "Epic Games", runtime: runtime1, root: wrappers)
        let bundleURL = epicExe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plistURL = bundleURL.appending(path: "Contents/Info.plist")
        precondition(bundleURL.lastPathComponent == "Epic Games.app", "Dock uses the bundle filename")
        let steam = try AppLauncherWrapper.prepare(displayName: "Steam", runtime: runtime1, root: wrappers)
        let steamBundle = steam.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        precondition(steamBundle.lastPathComponent == "Steam.app")
        let steamInfo = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: steamBundle.appending(path: "Contents/Info.plist")), format: nil
        ) as! [String: Any]
        precondition((steamInfo["CFBundleIdentifier"] as? String) ==
            Bundle.flagonBundleIdentifier + ".wine-game.f71a850301976cee")
        print("PASS Dock uses readable bundle filenames and the Steam identifier stays stable")

        let fm = FileManager.default
        precondition(fm.isExecutableFile(atPath: epicExe.path))
        let attrs = try fm.attributesOfItem(atPath: epicExe.path)
        precondition((attrs[.type] as? FileAttributeType) == .typeRegular, "wine must be a regular cloned file, not symlink")
        for sub in ["Frameworks", "Helpers", "Resources"] {
            let link = bundleURL.appending(path: "Contents").appending(path: sub)
            let dest = try fm.destinationOfSymbolicLink(atPath: link.path)
            let resolvedDest = URL(fileURLWithPath: dest).resolvingSymlinksInPath().standardizedFileURL.path
            let expectedDest = gameContents.appending(path: sub).resolvingSymlinksInPath().standardizedFileURL.path
            precondition(resolvedDest == expectedDest, "Unexpected symlink target for \(sub): \(dest)")
        }

        let plist1 = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: plistURL), format: nil
        ) as! [String: Any]
        precondition((plist1["CFBundleName"] as? String) == "Epic Games")
        precondition((plist1["CFBundleDisplayName"] as? String) == "Epic Games")
        precondition((plist1["LSSupportsGameMode"] as? Bool) == true)
        precondition((plist1["FlagonRuntimeID"] as? String) == "rev-1")
        let mtime1 = try fm.attributesOfItem(atPath: plistURL.path)[.modificationDate] as! Date
        print("PASS wrapper creates cloned executable, runtime symlinks, and Info.plist with CFBundleName")

        // Second prepare must be a cache hit without rewriting Info.plist.
        let epicExe2 = try AppLauncherWrapper.prepare(displayName: "Epic Games", runtime: runtime1, root: wrappers)
        precondition(epicExe2 == epicExe)
        let mtime2 = try fm.attributesOfItem(atPath: plistURL.path)[.modificationDate] as! Date
        precondition(mtime1 == mtime2, "Cache hit rewrote Info.plist")
        print("PASS identical prepare reuses cached wrapper without disk writes")

        // Updating RuntimeManifest.plist runtimeID must atomically refresh the wrapper.
        let manifestURL = gameContents.appending(path: "Resources/RuntimeManifest.plist")
        let oldManifest = try String(contentsOf: manifestURL, encoding: .utf8)
        try oldManifest.replacingOccurrences(of: "rev-1", with: "rev-2").write(
            to: manifestURL, atomically: true, encoding: .utf8
        )
        let runtime2 = try WineRuntime(contentsURL: gameContents)
        _ = try AppLauncherWrapper.prepare(displayName: "Epic Games", runtime: runtime2, root: wrappers)
        let plist2 = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: plistURL), format: nil
        ) as! [String: Any]
        precondition((plist2["FlagonRuntimeID"] as? String) == "rev-2")
        print("PASS runtimeID update refreshes wrapper atomically")

        // Display name resolution and sanitization.
        let bottleURL = root.appending(path: "Bottle", directoryHint: .isDirectory)
        try fm.createDirectory(at: bottleURL, withIntermediateDirectories: true)
        let epicProgram = bottleURL.appending(path: "drive_c/Program Files/Epic Games/EpicGamesLauncher.exe")
        let customGame = bottleURL.appending(path: "drive_c/Games/re2.exe")
        let bottle = Bottle(bottleUrl: bottleURL)
        bottle.settings.pins = [PinnedProgram(name: "Resident Evil 2", url: customGame)]
        precondition(AppLauncherWrapper.displayName(for: customGame, in: bottle) == "Resident Evil 2")
        precondition(AppLauncherWrapper.displayName(for: epicProgram, in: bottle) == "Epic Games")
        let epic = GamingPlatform.all.first { $0.id == "epic" }!
        let original = epic.executableCandidates(in: bottleURL)[0]
        let current = bottleURL.appending(path: "drive_c/users/user/AppData/Local/Epic Games/Launcher/EpicGamesLauncher.exe")
        try fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: current)
        bottle.settings.pins.append(PinnedProgram(name: "My Epic", url: original))
        bottle.refreshProgramLibrary()
        precondition(AppLauncherWrapper.displayName(for: current, in: bottle) == "My Epic")
        precondition(AppLauncherWrapper.sanitize("  Foo/Bar:Baz\n ") == "FooBarBaz")
        let emptyExe = try AppLauncherWrapper.prepare(displayName: "///", runtime: runtime2, root: wrappers)
        let emptyPlist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: emptyExe.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Info.plist")),
            format: nil
        ) as! [String: Any]
        precondition((emptyPlist["CFBundleName"] as? String) == "Flagon")
        print("PASS display name resolution prioritizes pins, platforms, and sanitizes invalid names")
    }
}
''')
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(probe),
            str(repo / 'Flagon/Core/SemanticVersion.swift'),
            str(repo / 'Flagon/Core/System/FlagonIdentity.swift'),
            str(repo / 'Flagon/Core/Bottles/BottlePaths.swift'),
            str(repo / 'Flagon/Core/Bottles/BottleStore.swift'),
            str(repo / 'Flagon/Core/Bottles/ProgramLocale.swift'),
            str(repo / 'Flagon/Core/Bottles/BottleModel.swift'),
            str(repo / 'Flagon/Core/Bottles/DirectoryEventWatcher.swift'),
            str(repo / 'Flagon/Core/Platforms/GamingPlatform.swift'),
            str(repo / 'Flagon/Core/Wine/WineRuntime.swift'),
            str(repo / 'Flagon/Core/Wine/AppLauncherWrapper.swift'),
            str(source),
        ], check=True)

        # Build a minimal valid Game.app runtime fixture.
        contents = work / 'Game.app/Contents'
        for rel in (
            'MacOS/wine', 'Helpers/wineserver',
            'Frameworks/ntdll.so', 'Frameworks/win32u.so',
            'Frameworks/libvulkan_kosmickrisp.dylib',
            'Resources/Wine/i386-windows/ntdll.dll',
            'Resources/Wine/x86_64-windows/ntdll.dll',
        ):
            target = contents / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(b'stub')
            if rel.startswith(('MacOS/', 'Helpers/')):
                target.chmod(0o755)
        icd = contents / 'Resources/vulkan/icd.d/kosmickrisp.json'
        icd.parent.mkdir(parents=True, exist_ok=True)
        icd.write_text('{"ICD":{"library_path":"../../../Frameworks/libvulkan_kosmickrisp.dylib"}}\n')
        manifest = contents / 'Resources/RuntimeManifest.plist'
        manifest.write_bytes(plistlib.dumps({
            'schema': 1,
            'wineVersion': {'major': 11, 'minor': 0, 'patch': 0, 'preRelease': '', 'build': ''},
            'entrypoints': {'wine': 'MacOS/wine', 'wineserver': 'Helpers/wineserver'},
            'components': {},
            'runtimeID': 'rev-1',
            'buildType': 'Release',
        }))

        subprocess.run([str(probe), str(work)], check=True, timeout=15)


if __name__ == '__main__':
    main()
