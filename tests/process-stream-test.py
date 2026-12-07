#!/usr/bin/env python3
"""Exercise command output, cancellation, spawn failure, and descriptor cleanup."""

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
    with tempfile.TemporaryDirectory(prefix='flagon-stream-test-') as temporary:
        work = Path(temporary)
        helper = work / 'helper'
        helper_source = work / 'helper.c'
        helper_source.write_text(r'''
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "unicode")) {
        unsigned char text[] = {0xe4, 0xb8, 0xad, 0xc3, 0xa9, '\n', 0xff};
        for (unsigned i = 0; i < sizeof(text); ++i) { write(1, text+i, 1); usleep(1000); }
        write(2, "stderr tail", 11);
    } else if (argc > 1 && !strcmp(argv[1], "descendant")) {
        if (!fork()) { sleep(2); _exit(0); }
        write(1, "parent exited", 13);
    } else if (argc > 1 && !strcmp(argv[1], "hold")) {
        sleep(5);
    } else if (argc > 1 && !strcmp(argv[1], "bulk")) {
        char buffer[8192]; memset(buffer, 'x', sizeof(buffer));
        for (int i = 0; i < 32; ++i) write(1, buffer, sizeof(buffer));
    }
    return 7;
}
''')
        subprocess.run(['/usr/bin/clang', '-isysroot', args.sdk, str(helper_source), '-o', str(helper)], check=True)
        probe = work / 'Probe.swift'
        probe.write_text(r'''import Darwin
import Foundation
import OSLog
extension FileHandle { func writeInfo(for process: Process) {} }
final class WeakProcess: @unchecked Sendable {
    weak var value: Process?
    init(_ process: Process) { value = process }
}
struct Result {
    var output = ""
    var error = ""
    var status: Int32?
    let reference: WeakProcess
}
@main struct Probe {
    static func run(_ argument: String, log: FileHandle? = nil) async throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        process.arguments = [argument]
        var result = Result(reference: WeakProcess(process))
        var started = false
        for await event in try process.runStream(name: "fixture", fileHandle: log) {
            switch event {
            case .started: precondition(!started); started = true
            case .message(let value): precondition(started); result.output += value
            case .error(let value): precondition(started); result.error += value
            case .terminated(let completed): result.status = completed.terminationStatus
            }
        }
        return result
    }
    static func descriptors() -> Int { (0..<1024).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
    static func main() async throws {
        let logURL = URL(fileURLWithPath: CommandLine.arguments[2])
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        let unicode = try await run("unicode", log: log)
        precondition(unicode.output == "中é\n�" && unicode.error == "stderr tail" && unicode.status == 7)
        let logged = try Data(contentsOf: logURL)
        precondition(logged.contains(0xff))
        print("PASS split UTF-8, malformed output, stderr tail and exit status")
        let start = ContinuousClock.now
        let inherited = try await run("descendant")
        precondition(inherited.output == "parent exited" && start.duration(to: .now) < .seconds(1.5))
        print("PASS inherited descendant pipe does not block command completion")
        let bulk = try await run("bulk")
        precondition(bulk.output.count == 32 * 8192)
        print("PASS complete large output without pipe backpressure deadlock")

        let cancellable = Process()
        cancellable.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        cancellable.arguments = ["hold"]
        let stream = try cancellable.runStream(name: "cancel fixture", fileHandle: nil)
        let consumer = Task { for await _ in stream {} }
        try await Task.sleep(for: .milliseconds(50))
        consumer.cancel()
        await consumer.value
        for _ in 0..<100 {
            if !cancellable.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!cancellable.isRunning)
        print("PASS consumer cancellation terminates the owned command")

        try await Task.sleep(for: .milliseconds(350))
        let baseline = descriptors()
        var references = [WeakProcess]()
        for _ in 0..<40 {
            references.append(try await run("quick").reference)
            let failed = Process()
            failed.executableURL = URL(fileURLWithPath: "/does-not-exist/flagon-test")
            references.append(WeakProcess(failed))
            do {
                _ = try failed.runStream(name: "missing fixture", fileHandle: nil)
                preconditionFailure("missing executable unexpectedly started")
            } catch {}
        }
        try await Task.sleep(for: .milliseconds(350))
        precondition(references.allSatisfy { $0.value == nil }, "command retained after completion/failure")
        let final = descriptors()
        precondition(final <= baseline + 2, "file descriptors grew: \(baseline) -> \(final)")
        print("PASS 40 exits + 40 spawn failures release Process objects; descriptors \(baseline) -> \(final)")
    }
}
''')
        binary = work / 'probe'
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(binary),
            str(repo / 'Flagon/Core/Extensions/Bundle+Extensions.swift'),
            str(repo / 'Flagon/Core/Extensions/Logger+Extensions.swift'),
            str(repo / 'Flagon/Core/Extensions/Process+Extensions.swift'),
            str(repo / 'Flagon/Core/Wine/ProcessStream.swift'), str(probe),
        ], check=True)
        subprocess.run([str(binary), str(helper), str(work / 'command.log')], check=True, timeout=30)


if __name__ == '__main__':
    main()
