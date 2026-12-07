#!/usr/bin/env python3
"""Exercise concurrent GUI launch requests against the actual Swift coordinator."""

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
    with tempfile.TemporaryDirectory(prefix='flagon-launch-test-') as temporary:
        work = Path(temporary)
        source = work / 'Probe.swift'
        source.write_text('''import Foundation
actor Gate {
    var opened = false
    var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { opened = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
}
actor Events {
    var values: [String] = []
    func add(_ value: String) { values.append(value) }
    func contains(_ value: String) -> Bool { values.contains(value) }
    func waitFor(_ value: String) async {
        while !values.contains(value) { try? await Task.sleep(for: .milliseconds(1)) }
    }
}
@main struct Probe {
    static let bottle = URL(fileURLWithPath: "/tmp/bottle-one")
    static let other = URL(fileURLWithPath: "/tmp/bottle-two")
    static let program = URL(fileURLWithPath: "/tmp/bottle-one/game.exe")
    static let second = URL(fileURLWithPath: "/tmp/bottle-one/second.exe")
    static func main() async {
        let coordinator = ProgramLaunchCoordinator()
        let gate = Gate(), events = Events()
        let first = Task {
            await coordinator.run(bottle: bottle, program: program, steam: false) {
                await events.add("first")
                await gate.wait()
            }
        }
        await events.waitFor("first")
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    await coordinator.run(bottle: bottle, program: program, steam: false) {
                        await events.add("duplicate")
                    }
                }
            }
        }
        let duplicate = await events.contains("duplicate")
        precondition(!duplicate)
        print("PASS repeated clicks coalesce while the first launch is pending")
        let queued = Task {
            await coordinator.run(bottle: bottle, program: second, steam: false) { await events.add("queued") }
        }
        await coordinator.run(bottle: other, program: second, steam: false) { await events.add("independent") }
        let premature = await events.contains("queued")
        precondition(!premature)
        await gate.open()
        await first.value
        await queued.value
        print("PASS one bottle serializes preparation/launch; other bottles remain independent")

        let steamGate = Gate()
        let steam = Task {
            await coordinator.run(bottle: bottle, program: program, steam: true) {
                await events.add("steam")
                await steamGate.wait()
            }
        }
        await events.waitFor("steam")
        let cancelled = Task {
            await coordinator.run(bottle: other, program: second, steam: true) { await events.add("cancelled") }
        }
        try? await Task.sleep(for: .milliseconds(30))
        cancelled.cancel()
        await steamGate.open()
        await steam.value
        await cancelled.value
        let ranCancelled = await events.contains("cancelled")
        precondition(!ranCancelled)
        await coordinator.run(bottle: other, program: second, steam: true) { await events.add("retry") }
        let retried = await events.contains("retry")
        precondition(retried)
        print("PASS Steam queues across bottles, cancellation skips queued work, retry releases reservations")
    }
}
''')
        binary = work / 'probe'
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(binary),
            str(repo / 'Flagon/Core/Wine/ProgramLaunchCoordinator.swift'), str(source),
        ], check=True)
        subprocess.run([str(binary)], check=True, timeout=15)


if __name__ == '__main__':
    main()
