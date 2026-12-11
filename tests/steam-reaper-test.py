#!/usr/bin/env python3
"""Exercise the real Steam reaper against owned host fixtures, without running Wine."""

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
    with tempfile.TemporaryDirectory(prefix='flagon-steam-reaper-') as temporary:
        work = Path(temporary).resolve()
        app = work / 'Flagon.app'
        probe = app / 'Contents/MacOS/Probe'
        probe.parent.mkdir(parents=True)
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'dev.cyyever.Flagon.ReaperTests',
            'CFBundleExecutable': 'Probe', 'CFBundlePackageType': 'APPL',
        }))
        source = work / 'Probe.swift'
        source.write_text(r'''import Darwin
import Foundation
public final class Bottle: @unchecked Sendable {
    let url: URL
    var visibleProgramURLs: [URL] { [] }
    init(url: URL) { self.url = url }
    @MainActor func updateRunningPrograms(_ running: Set<URL>) {}
}
@main struct Probe {
    static func main() async throws {
        let prefix = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
        let mode = CommandLine.arguments[2]
        let start = ContinuousClock.now
        var outcome = "stopped"
        do {
            if mode == "normal" {
                try await Steam.reapSteamProcesses(in: Bottle(url: prefix))
            } else if mode == "epic-normal" {
                try await Epic.reapEpicProcesses(in: Bottle(url: prefix))
            } else if mode == "epic-idle" {
                await Epic.reapOrphanedHelpersIfIdle(in: prefix, gracePeriod: .zero)
            } else {
                let pid = Int32(CommandLine.arguments[3])!
                guard let target = SteamProcessReaper.target(pid, in: prefix) else {
                    preconditionFailure("Owned helper was not identified")
                }
                if mode == "reused-pid" {
                    let old = WineProcesses.ProcessIdentity(
                        pid: pid, executable: target.identity.executable,
                        startedSeconds: target.identity.startedSeconds - 1,
                        startedMicroseconds: target.identity.startedMicroseconds)
                    try await SteamProcessReaper.stop([.init(identity: old, command: target.command)], in: prefix)
                } else if mode == "changed-command" {
                    let old = SteamProcessReaper.Target(identity: target.identity, command: "old-helper.exe")
                    try await SteamProcessReaper.stop([old], in: prefix)
                } else if mode == "cancel" {
                    let task = Task {
                        withUnsafeCurrentTask { $0?.cancel() }
                        try await SteamProcessReaper.stop([target], in: prefix)
                    }
                    try await task.value
                } else if mode == "expired" {
                    try await SteamProcessReaper.stop([target], in: prefix, deadline: start)
                } else {
                    try await SteamProcessReaper.stop([target], in: prefix,
                        deadline: start.advanced(by: .milliseconds(120)))
                }
            }
        } catch SteamProcessReaper.Failure.timedOut { outcome = "timedOut" }
        catch SteamProcessReaper.Failure.identityChanged { outcome = "identityChanged" }
        catch SteamProcessReaper.Failure.clientRunning { outcome = "clientRunning" }
        catch StorefrontProcessReaper.Failure.timedOut { outcome = "timedOut" }
        catch StorefrontProcessReaper.Failure.identityChanged { outcome = "identityChanged" }
        catch StorefrontProcessReaper.Failure.clientRunning { outcome = "clientRunning" }
        catch is CancellationError { outcome = "cancelled" }
        let duration = start.duration(to: .now).components
        let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        let result: [String: Any] = ["outcome": outcome, "seconds": seconds]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
    }
}
''')
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(probe),
            str(repo / 'Flagon/Core/Extensions/Bundle+Extensions.swift'),
            str(repo / 'Flagon/Core/Wine/WineProcesses.swift'),
            str(repo / 'Flagon/Core/Platforms/StorefrontProcessReaper.swift'),
            str(repo / 'Flagon/Core/Platforms/Steam+LaunchGuard.swift'),
            str(repo / 'Flagon/Core/Platforms/SteamProcessReaper.swift'),
            str(repo / 'Flagon/Core/Platforms/Epic+LaunchGuard.swift'), str(source),
        ], check=True)
        helper_source = work / 'helper.c'
        helper_source.write_text(r'''#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static volatile sig_atomic_t stopped;
static void term(int value) { stopped = 1; }
int main(void) {
    signal(SIGTERM, term);
    puts("ready"); fflush(stdout);
    for (;;) {
        if (stopped) {
            puts("TERM"); fflush(stdout);
            stopped = 0;
            if (strcmp(getenv("FIXTURE_MODE"), "ignore")) {
                usleep(150000);
                return 0;
            }
        }
        usleep(1000);
    }
}
''')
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
        bottle.mkdir()
        sibling.mkdir()
        processes = []

        def start(binary, command, *arguments, prefix=bottle, mode='ignore', shifted=False):
            argv = [command, *arguments] if shifted else [str(binary), command, *arguments]
            process = subprocess.Popen(argv, executable=str(binary), cwd=bottle,
                                       env={**os.environ, 'WINEPREFIX': str(prefix), 'FIXTURE_MODE': mode},
                                       stdout=subprocess.PIPE, text=True)
            processes.append(process)
            assert process.stdout.readline() == 'ready\n'
            return process

        def inspect(mode='normal', process=None):
            argv = [str(probe), str(bottle), mode]
            if process is not None:
                argv.append(str(process.pid))
            return json.loads(subprocess.check_output(argv, text=True, timeout=10))

        try:
            protected = [
                start(wine, r'C:\Games\game.exe'),
                start(wine, r'C:\windows\system32\services.exe'),
                start(server, r'C:\Steam\steamwebhelper.exe'),
                start(wine, r'C:\Games\game.exe', r'C:\Steam\steamwebhelper.exe'),
                start(wine, r'C:\Steam\steamwebhelper.exe', prefix=sibling),
                start(foreign, r'C:\Steam\steamwebhelper.exe'),
            ]
            assert inspect()['outcome'] == 'stopped'
            assert all(p.poll() is None for p in protected)
            print('PASS empty leftovers preserve same-bottle game, services and server', flush=True)
            print('PASS helper names in app arguments, another prefix or a foreign runtime are excluded', flush=True)

            graceful = start(wine, r'C:\Steam\bin\cef\cef.win64\steamwebhelper.exe', mode='exit', shifted=True)
            result = inspect()
            assert result['outcome'] == 'stopped' and 0.1 <= result['seconds'] < 5, result
            assert graceful.wait(timeout=1) == 0 and graceful.stdout.read() == 'TERM\n'
            assert all(p.poll() is None for p in protected)
            print('PASS TERM waits for helper exit and keeps unrelated processes alive', flush=True)

            stubborn = start(wine, r'C:\Steam\steamerrorreporter.exe')
            result = inspect()
            assert result['outcome'] == 'stopped' and 0.9 <= result['seconds'] < 5, result
            assert stubborn.wait(timeout=1) == -9 and stubborn.stdout.read() == 'TERM\n'
            assert all(p.poll() is None for p in protected)
            print('PASS a stubborn confirmed helper receives KILL only after the TERM grace period', flush=True)

            retained = start(wine, r'C:\Steam\steamwebhelper.exe')
            assert inspect('reused-pid', retained)['outcome'] == 'stopped'
            assert inspect('changed-command', retained)['outcome'] == 'identityChanged'
            assert inspect('cancel', retained)['outcome'] == 'cancelled'
            assert inspect('expired', retained)['outcome'] == 'timedOut'
            assert retained.poll() is None
            print('PASS stale PID generation, changed command, cancellation and expired deadline cannot signal a new target', flush=True)

            client = start(wine, r'C:\Steam\Steam.exe')
            assert inspect()['outcome'] == 'clientRunning' and retained.poll() is None
            client.kill()
            client.wait(timeout=2)
            print('PASS a newly running Steam client prevents orphan cleanup', flush=True)

            result = inspect('timeout', retained)
            assert result['outcome'] == 'timedOut' and 0.1 <= result['seconds'] < 2, result
            assert retained.poll() is None and all(p.poll() is None for p in protected)
            retained.kill()
            retained.wait(timeout=2)
            assert retained.stdout.read() == 'TERM\n'
            print('PASS the deadline propagates a timeout without killing beyond its budget', flush=True)

            # Epic orphan helper cleanup and active-game / client-running guards
            epic_sibling = start(wine, r'C:\Program Files (x86)\Epic Games\Epic Online Services\EpicOnlineServicesUserHelper.exe',
                                 prefix=sibling, mode='exit', shifted=True)
            epic_helper = start(wine, r'C:\Program Files (x86)\Epic Games\Epic Online Services\EpicOnlineServicesUserHelper.exe',
                                mode='exit', shifted=True)
            epic_overlay = start(wine, r'C:\Program Files (x86)\Epic Games\EOSOverlayRenderer-Win64-Shipping.exe',
                                 mode='exit', shifted=True)
            epic_web = start(wine, r'C:\Program Files\Epic Games\Launcher\Engine\Binaries\Win64\EpicWebHelper.exe',
                             mode='exit', shifted=True)
            epic_client = start(wine, r'C:\Program Files\Epic Games\Launcher\Portal\Binaries\Win64\EpicGamesLauncher.exe',
                                mode='exit', shifted=True)
            assert inspect('epic-normal')['outcome'] == 'clientRunning'
            assert all(p.poll() is None for p in (epic_helper, epic_overlay, epic_web, epic_sibling))
            epic_client.kill()
            epic_client.wait(timeout=2)
            print('PASS a running EpicGamesLauncher prevents Epic orphan cleanup', flush=True)

            # Idle post-exit cleanup must NOT reap while a non-helper game (protected[0]) is running
            assert inspect('epic-idle')['outcome'] == 'stopped'
            assert all(p.poll() is None for p in (epic_helper, epic_overlay, epic_web, epic_sibling))
            print('PASS Epic idle cleanup leaves helpers alone while a non-helper game is running', flush=True)

            # Pre-launch reap stops only target-bottle Epic helpers while preserving sibling & non-Epic processes
            assert inspect('epic-normal')['outcome'] == 'stopped'
            for p in (epic_helper, epic_overlay, epic_web):
                assert p.wait(timeout=2) == 0 and p.stdout.read() == 'TERM\n'
            assert epic_sibling.poll() is None and all(p.poll() is None for p in protected)
            print('PASS Epic pre-launch reap stops confirmed helpers and preserves sibling bottle and non-Epic processes', flush=True)

            # Idle post-exit cleanup DOES reap when only Epic helpers + Wine system daemons remain
            for p in protected:
                if p.poll() is None:
                    p.kill()
                    p.wait(timeout=2)
            sys_daemon = start(wine, r'C:\windows\system32\winedevice.exe', mode='exit', shifted=True)
            idle_eos = start(wine, r'C:\Program Files (x86)\Epic Games\Epic Online Services\EpicOnlineServicesUserHelper.exe',
                             mode='exit', shifted=True)
            assert inspect('epic-idle')['outcome'] == 'stopped'
            assert idle_eos.wait(timeout=2) == 0 and idle_eos.stdout.read() == 'TERM\n'
            assert sys_daemon.poll() is None and epic_sibling.poll() is None
            print('PASS Epic post-exit idle cleanup reaps orphaned EOS helpers while preserving Wine system daemons', flush=True)
        finally:
            for process in processes:
                if process.poll() is None:
                    process.kill()
            for process in processes:
                process.wait(timeout=5)
                process.stdout.close()


if __name__ == '__main__':
    main()
