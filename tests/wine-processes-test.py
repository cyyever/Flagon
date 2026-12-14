#!/usr/bin/env python3
"""Check real process identity and bottle boundaries without terminating user processes."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--swiftc', required=True)
    parser.add_argument('--sdk', required=True)
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix='flagon-process-test-') as temporary:
        work = Path(temporary).resolve()
        app = work / 'Flagon.app'
        probe = app / 'Contents/MacOS/Probe'
        probe.parent.mkdir(parents=True)
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'dev.cyyever.Flagon.ProcessTests',
            'CFBundleExecutable': 'Probe', 'CFBundlePackageType': 'APPL',
        }))
        source = work / 'Probe.swift'
        source.write_text('''import Foundation
struct Pin { let url: URL? }
struct Settings { var pins: [Pin] }
final class Bottle {
    let url: URL
    var settings: Settings
    var runningPrograms: Set<URL> = []
    var installedURLs: [URL] = []
    var visibleProgramURLs: [URL] { settings.pins.compactMap(\.url) + installedURLs }
    init(url: URL, settings: Settings) { self.url = url; self.settings = settings }
    @MainActor func updateRunningPrograms(_ running: Set<URL>) { runningPrograms = running }
}
@main struct Probe {
    @MainActor static func main() async throws {
        let bottles = CommandLine.arguments.dropFirst().map {
            Bottle(url: URL(fileURLWithPath: $0), settings: Settings(pins: [
                Pin(url: URL(fileURLWithPath: $0).appending(path: "Steam.exe"))
            ]))
        }
        for bottle in bottles {
            bottle.installedURLs = [bottle.url.appending(path: "EpicGamesLauncher.exe")]
        }
        let requests = WineProcesses.programSnapshots(for: bottles)
        // Changing the models after capture must not change a background query.
        for bottle in bottles { bottle.settings.pins = []; bottle.installedURLs = [] }
        let pinned = await Task.detached { WineProcesses.runningProgramURLs(for: requests) }.value
        let changed = WineProcesses.runningProgramURLs(for: WineProcesses.programSnapshots(for: bottles))
        for (bottle, request) in zip(bottles, requests) {
            bottle.settings.pins = request.programURLs.filter { $0.lastPathComponent == "Steam.exe" }.map { Pin(url: $0) }
            bottle.installedURLs = request.programURLs.filter { $0.lastPathComponent == "EpicGamesLauncher.exe" }
        }
        await WineProcesses.refreshRunningPrograms(in: bottles)
        let result: [String: Any] = [
            "all": WineProcesses.all(),
            "directories": WineProcesses.all().map { [String($0), WineProcesses.workingDirectory($0) ?? "unavailable"] },
            "matching": WineProcesses.matching(patterns: ["Steam.exe"]),
            "scopedMatching": bottles.map { WineProcesses.matching(patterns: ["Steam.exe"], in: $0) },
            "prefixPids": bottles.map { Array(WineProcesses.pids(inPrefix: $0.url)).sorted() },
            "prefixArgvs": bottles.map { WineProcesses.argvs(inPrefix: $0.url).sorted() },
            "belongsChecks": bottles.map { bottle in
                WineProcesses.all().filter { WineProcesses.belongsToBottle($0, inPrefix: bottle.url) }.sorted()
            },
            "cwd": bottles.map { WineProcesses.withWorkingDirectory(under: $0.url.path) },
            "servers": bottles.map { WineProcesses.wineservers(forPrefix: $0.url.path) },
            "pinned": bottles.map { !(pinned[$0.url] ?? []).isEmpty },
            "changedPinned": bottles.map { !(changed[$0.url] ?? []).isEmpty },
            "publishedPinned": bottles.map { !$0.runningPrograms.isEmpty },
            "unpinnedRunning": bottles.map { $0.runningPrograms.contains($0.url.appending(path: "EpicGamesLauncher.exe")) },
            "pinCounts": bottles.map { $0.settings.pins.count },
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
    }
}
''')
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(probe),
            str(repo / 'Flagon/Core/Extensions/Bundle+Extensions.swift'),
            str(repo / 'Flagon/Core/Wine/WineProcesses.swift'), str(source),
        ], check=True)
        helper_source = work / 'helper.c'
        helper_source.write_text('#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n')
        helper = work / 'helper'
        subprocess.run(['/usr/bin/clang', '-isysroot', args.sdk, str(helper_source), '-o', str(helper)], check=True)
        runtime = app / 'Contents/Helpers/Game.app/Contents'
        wine, server = runtime / 'MacOS/wine', runtime / 'Helpers/wineserver'
        foreign = work / 'Other.app/Contents/MacOS/wine'
        for binary in (wine, server, foreign):
            binary.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(helper, binary)
        bottle = work / 'Bottle With Space'
        sibling = work / 'Bottle With Space 2'
        for directory in (bottle, sibling):
            directory.mkdir()
        processes = []

        def start(binary, cwd, prefix, *arguments):
            process = subprocess.Popen([str(binary), *arguments], cwd=cwd,
                                       env={**os.environ, 'WINEPREFIX': str(prefix)})
            processes.append(process)
            return process.pid

        def inspect():
            return json.loads(subprocess.check_output([str(probe), str(bottle), str(sibling)], text=True))

        try:
            native_pid = start(helper, bottle, bottle, 'Steam.exe')
            foreign_pid = start(foreign, bottle, bottle, 'Steam.exe')
            wine_pid = start(wine, work, sibling, 'Steam.exe')
            server_pid = start(server, work, sibling)
            result = inspect()
            assert native_pid not in result['all'] and foreign_pid not in result['all'], result
            assert wine_pid in result['all'] and server_pid in result['all'], result
            assert result['cwd'] == [[], []], result
            assert result['servers'] == [[], [server_pid]], result
            assert result['pinned'] == [False, True], result
            assert result['changedPinned'] == [False, False], result
            assert result['publishedPinned'] == result['pinned'], result
            assert result['matching'] == [wine_pid], result
            assert result['scopedMatching'] == [[], []], result
            assert result['prefixPids'] == [[], sorted([wine_pid, server_pid])], result
            assert result['belongsChecks'] == result['prefixPids'], result
            assert any('steam.exe' in argv for argv in result['prefixArgvs'][1]), result
            assert result['prefixArgvs'][0] == [], result
            print('PASS native process and foreign Wine excluded despite matching cwd, argv and WINEPREFIX')
            print('PASS WINEPREFIX matches the whole value, including spaces and sibling suffixes')
            print('PASS background queries use immutable pin snapshots; refresh publishes current results')

            local_pid = start(wine, bottle, bottle, 'Steam.exe')
            local_server = start(server, work, bottle)
            result = inspect()
            assert result['cwd'] == [[local_pid], []], result
            assert result['servers'] == [[local_server], [server_pid]], result
            assert result['pinned'] == [True, True], result
            assert result['changedPinned'] == [False, False], result
            assert result['publishedPinned'] == result['pinned'], result
            assert result['scopedMatching'] == [[local_pid], []], result
            print('PASS managed Wine remains visible through cwd and exact environment membership')

            start(wine, work, bottle, 'EpicGamesLauncher.exe')
            result = inspect()
            assert result['unpinnedRunning'] == [True, False] and result['pinCounts'] == [1, 1], result
            print('PASS discovered unpinned launcher participates in running-state polling')
        finally:
            for process in processes:
                process.terminate()
            for process in processes:
                process.wait(timeout=10)


if __name__ == '__main__':
    main()
