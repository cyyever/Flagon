#!/usr/bin/env python3
"""Exercise the real quit coordinator and bounded server controls without Wine."""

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
    with tempfile.TemporaryDirectory(prefix='flagon-termination-test-') as temporary:
        work = Path(temporary)
        server = work / 'server-control'
        server.write_text('''#!/bin/sh
set -eu
IFS= read -r mode < "$WINEPREFIX/mode"
printf '%s\\n' "$1" >> "$WINEPREFIX/events"
case "$mode:$1" in
  no-server:-k) exit 1 ;;
  fail-kill:-k|fail-wait:-w) exit 7 ;;
  delay:-w) /bin/sleep 0.12 ;;
  hang:-w|cancel:-w)
    printf '%s\\n' "$$" > "$WINEPREFIX/pid"
    trap '' TERM
    exec /bin/sleep 30 ;;
esac
''')
        server.chmod(0o755)
        # Compile the exact Foundation-only coordinator from AppDelegate. This
        # keeps a host behavior test independent of SwiftUI module compilation.
        delegate = (repo / 'Flagon/App/FlagonAppDelegate.swift').read_text()
        marker = '@MainActor\nfinal class AppTerminationRequest'
        assert delegate.count(marker) == 1
        coordinator = work / 'AppTerminationRequest.swift'
        coordinator.write_text('import Foundation\n' + marker + delegate.split(marker)[1])
        probe = work / 'Probe.swift'
        probe.write_text(r'''import Darwin
import Foundation

enum ExpectedFailure: Error { case expected }
actor Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if !opened { await withCheckedContinuation { continuation = $0 } }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

@main struct Probe {
    @MainActor static func main() async throws {
        let coordinator = AppTerminationRequest()
        var starts = 0, replies = 0, lastSucceeded = false
        let reply: @MainActor (Result<Void, Error>) -> Void = { result in
            replies += 1
            if case .success = result { lastSucceeded = true } else { lastSucceeded = false }
        }
        let disabled = coordinator.request(stopEnabled: false, stop: { starts += 1 }, reply: reply)
        precondition(!disabled && starts == 0 && replies == 0)
        print("PASS disabled preference quits immediately without stopping apps")

        let gate = Gate()
        precondition(coordinator.request(stopEnabled: true, stop: {
            starts += 1
            await gate.wait()
        }, reply: reply))
        while starts == 0 { await Task.yield() }
        precondition(replies == 0)
        precondition(coordinator.request(stopEnabled: false, stop: { starts += 100 }, reply: reply))
        await gate.open()
        while replies == 0 { await Task.yield() }
        precondition(starts == 1 && replies == 1 && lastSucceeded)
        print("PASS terminateLater waits and duplicate quit requests share one cleanup/reply")

        precondition(coordinator.request(stopEnabled: true, stop: { throw ExpectedFailure.expected }, reply: reply))
        while replies < 2 { await Task.yield() }
        precondition(!lastSucceeded)
        precondition(coordinator.request(stopEnabled: true, stop: {}, reply: reply))
        while replies < 3 { await Task.yield() }
        precondition(lastSucceeded)
        print("PASS stop failure replies failure and a subsequent quit can retry")

        let clientStart = ContinuousClock.now
        let clients = try await WineServerStop.waitForClients(deadline: clientStart.advanced(by: .seconds(2))) {
            clientStart.duration(to: .now) < .milliseconds(100) ? [Int32(42)] : []
        }
        precondition(clients.isEmpty && clientStart.duration(to: .now) >= .milliseconds(100))
        let remainingStart = ContinuousClock.now
        let remaining = try await WineServerStop.waitForClients(
            deadline: remainingStart.advanced(by: .milliseconds(100)), remaining: { [Int32(42)] })
        precondition(remaining == [42] && remainingStart.duration(to: .now) < .seconds(1))
        print("PASS client exit confirmation waits for late exits and shares the bounded deadline")

        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let executable = root.appending(path: "server-control")
        func prefix(_ mode: String) throws -> URL {
            let url = root.appending(path: "prefix-" + mode, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try (mode + "\n").write(to: url.appending(path: "mode"), atomically: true, encoding: .utf8)
            return url
        }
        func events(_ url: URL) throws -> [String] {
            try String(contentsOf: url.appending(path: "events"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }
        let delayed = try prefix("delay")
        let started = ContinuousClock.now
        try await WineServerStop.stop(prefix: delayed, executable: executable,
                                      deadline: started.advanced(by: .seconds(2)))
        let delayedEvents = try events(delayed)
        precondition(delayedEvents == ["-k", "-w"])
        precondition(started.duration(to: .now) >= .milliseconds(100))
        let absent = try prefix("no-server")
        try await WineServerStop.stop(prefix: absent, executable: executable,
                                      deadline: .now.advanced(by: .seconds(2)))
        let absentEvents = try events(absent)
        precondition(absentEvents == ["-k", "-w"])
        print("PASS exact-prefix controls run -k then await -w, including an already stopped server")

        for mode in ["fail-kill", "fail-wait"] {
            let url = try prefix(mode)
            do {
                try await WineServerStop.stop(prefix: url, executable: executable,
                                              deadline: .now.advanced(by: .seconds(2)))
                preconditionFailure("Control failure was ignored")
            } catch WineServerStop.Failure.command(_, let status) { precondition(status == 7) }
            let expected = mode == "fail-kill" ? ["-k"] : ["-k", "-w"]
            let actualEvents = try events(url)
            precondition(actualEvents == expected)
        }
        print("PASS control errors are propagated without reporting successful shutdown")

        func assertControlGone(_ url: URL) async throws {
            let raw = try String(contentsOf: url.appending(path: "pid"), encoding: .utf8)
            let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines))!
            for _ in 0..<100 {
                if kill(pid, 0) != 0 && errno == ESRCH { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            preconditionFailure("Owned control process survived cleanup")
        }
        let hanging = try prefix("hang")
        let timeoutStart = ContinuousClock.now
        do {
            try await WineServerStop.stop(prefix: hanging, executable: executable,
                                          deadline: timeoutStart.advanced(by: .milliseconds(150)))
            preconditionFailure("Timeout was ignored")
        } catch WineServerStop.Failure.timedOut {}
        precondition(timeoutStart.duration(to: .now) < .seconds(2))
        try await assertControlGone(hanging)
        let cancelled = try prefix("cancel")
        let task = Task {
            try await WineServerStop.stop(prefix: cancelled, executable: executable,
                                          deadline: .now.advanced(by: .seconds(5)))
        }
        while !FileManager.default.fileExists(atPath: cancelled.appending(path: "pid").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        do { try await task.value; preconditionFailure("Cancellation was ignored") }
        catch is CancellationError {}
        try await assertControlGone(cancelled)
        print("PASS timeout/cancellation are bounded and reap only their owned control process")
    }
}
''')
        binary = work / 'probe'
        command = [
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-target', 'arm64-apple-macos27.0', '-module-cache-path', str(work / 'module-cache'),
            str(coordinator),
            str(repo / 'Flagon/Core/Wine/WineServerStop.swift'), str(probe), '-o', str(binary),
        ]
        subprocess.run(command, check=True)
        subprocess.run([str(binary), str(work)], check=True, timeout=15)


if __name__ == '__main__':
    main()
