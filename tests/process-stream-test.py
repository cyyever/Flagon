#!/usr/bin/env python3
"""Exercise command output, cancellation, spawn failure, and descriptor cleanup."""

import argparse
import os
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
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(int argc, char **argv) {
    const char *mode = getenv("PROBE_MODE");
    if (mode) {
        const char *marker = getenv("PROBE_MARKER");
        if (marker) {
            FILE *file = fopen(marker, "w");
            if (!file) return 98;
            fprintf(file, "%d", getpid());
            fclose(file);
        }
        write(1, "command output", 14);
        if (!strcmp(mode, "hold")) sleep(60);
        if (!strcmp(mode, "signal")) raise(SIGTERM);
        return !strcmp(mode, "failure") ? 37 : 0;
    }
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
public final class Bottle: @unchecked Sendable {
    struct Settings { let name = "Fixture" }
    let settings = Settings()
    public let url: URL
    var visibleProgramURLs: [URL] { [] }
    init(_ url: URL) { self.url = url }
    func updateRunningPrograms(_ urls: Set<URL>) {}
}
struct WineRuntime {
    let wineURL: URL
    let manifest = (runtimeID: "test", buildType: "test", wineVersion: "test")
    var wineserverURL: URL { wineURL }
    static func bundled() throws -> WineRuntime {
        WineRuntime(wineURL: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
enum AppLauncherWrapper {
    @MainActor static func displayName(for programURL: URL, in bottle: Bottle) -> String {
        programURL.deletingPathExtension().lastPathComponent
    }
    static func prepare(displayName: String, runtime: WineRuntime) throws -> URL {
        runtime.wineURL
    }
}
final class WeakProcess: @unchecked Sendable {
    weak var value: Process?
    init(_ process: Process) { value = process }
}
struct Result {
    var output = ""
    var error = ""
    var exit: ProcessExit?
    let reference: WeakProcess
}
@main struct Probe {
    static func run(_ argument: String, log: FileHandle? = nil) async throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        process.arguments = [argument, "private-argument"]
        process.environment = ["PRIVATE_VARIABLE": "private-value"]
        var result = Result(reference: WeakProcess(process))
        var started = false
        for await event in try ProcessStream(process: process, log: log).run() {
            precondition(result.exit == nil, "unexpected event after exit")
            switch event {
            case .started(let pid):
                precondition(!started && pid > 0 && pid == process.processIdentifier)
                started = true
            case .output(let channel, let value):
                precondition(started)
                switch channel {
                case .stdout: result.output += value
                case .stderr: result.error += value
                }
            case .finished(let resultCode):
                precondition(started)
                result.exit = resultCode
            }
        }
        precondition(result.exit != nil)
        return result
    }
    static func descriptors() -> Int { (0..<1024).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
    static func expectFailure(_ status: String, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            preconditionFailure("failed command returned success")
        } catch {
            precondition(!(error is CancellationError) && error.localizedDescription.contains(status), "\(error)")
        }
    }
    static func childPID(_ marker: URL) async throws -> pid_t {
        for _ in 0..<200 {
            if let text = try? String(contentsOf: marker, encoding: .utf8), let pid = pid_t(text) { return pid }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("helper did not start")
    }
    static func assertStopped(_ pid: pid_t) async throws {
        for _ in 0..<200 {
            if kill(pid, 0) != 0 && errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        kill(pid, SIGKILL)
        preconditionFailure("cancelled command still running")
    }
    static func wineCommands(_ directory: URL) async throws {
        let bottle = Bottle(directory)
        let exe = directory.appending(path: "fixture.exe")
        let document = directory.appending(path: "fixture.msi")
        let output = try await Wine.runWine(["fixture"], bottle: bottle, environment: ["PROBE_MODE": "success"])
        precondition(output == "command output")
        try await Wine.runProgram(at: exe, bottle: bottle, environment: ["PROBE_MODE": "success"], waitForExit: true)
        try await expectFailure("37") {
            _ = try await Wine.runWine(["fixture"], bottle: bottle, environment: ["PROBE_MODE": "failure"])
        }
        try await expectFailure("37") {
            try await Wine.runProgram(at: exe, bottle: bottle, environment: ["PROBE_MODE": "failure"], waitForExit: true)
        }
        try await expectFailure("15") {
            _ = try await Wine.runWine(["fixture"], bottle: bottle, environment: ["PROBE_MODE": "signal"])
        }
        try await expectFailure("37") {
            try await Wine.runProgram(at: document, bottle: bottle, environment: ["PROBE_MODE": "failure"])
        }
        print("PASS Wine command/installer failure and launcher failure propagate; zero exit succeeds")

        for kind in ["command", "installer", "launcher"] {
            let marker = directory.appending(path: "cancel-\(kind).pid")
            let environment = ["PROBE_MODE": "hold", "PROBE_MARKER": marker.path]
            let task = Task {
                if kind == "command" {
                    _ = try await Wine.runWine(["fixture"], bottle: bottle, environment: environment)
                } else {
                    try await Wine.runProgram(at: kind == "installer" ? exe : document, bottle: bottle,
                                              environment: environment, waitForExit: kind == "installer")
                }
            }
            let pid = try await childPID(marker)
            task.cancel()
            do { try await task.value; preconditionFailure("cancelled \(kind) returned success") }
            catch { precondition(error is CancellationError, "\(error)") }
            try await assertStopped(pid)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await Wine.runProgram(at: exe, bottle: bottle, environment: ["PROBE_MODE": "success"])
        }
        do { try await cancelled.value; preconditionFailure("already-cancelled launch returned success") }
        catch { precondition(error is CancellationError, "\(error)") }
        print("PASS cancellation throws and stops the owned command; cancelled tasks cannot launch")

        let marker = directory.appending(path: "direct.pid")
        let start = ContinuousClock.now
        try await Wine.runProgram(at: exe, bottle: bottle,
                                  environment: ["PROBE_MODE": "hold", "PROBE_MARKER": marker.path])
        precondition(start.duration(to: .now) < .seconds(1))
        let pid = try await childPID(marker)
        precondition(kill(pid, 0) == 0)
        kill(pid, SIGTERM)
        try await assertStopped(pid)
        print("PASS direct executable launch returns promptly and leaves its application running")
    }
    static func main() async throws {
        let logURL = URL(fileURLWithPath: CommandLine.arguments[2])
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        let unicode = try await run("unicode", log: log)
        precondition(unicode.output == "中é\n�" && unicode.error == "stderr tail" && unicode.exit == .exited(7))
        let logged = try Data(contentsOf: logURL)
        precondition(logged.contains(0xff))
        let text = String(decoding: logged, as: UTF8.self)
        precondition(text.contains("2 arguments") && text.contains("1 explicit environment"))
        for secret in ["private-argument", "PRIVATE_VARIABLE", "private-value"] {
            precondition(!text.contains(secret), "raw launch metadata leaked into the log")
        }
        print("PASS launch log omits command line and environment values")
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
        let stream = try ProcessStream(process: cancellable).run()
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
                _ = try ProcessStream(process: failed).run()
                preconditionFailure("missing executable unexpectedly started")
            } catch {}
        }
        try await Task.sleep(for: .milliseconds(350))
        precondition(references.allSatisfy { $0.value == nil }, "command retained after completion/failure")
        let final = descriptors()
        precondition(final <= baseline + 2, "file descriptors grew: \(baseline) -> \(final)")
        print("PASS 40 exits + 40 spawn failures release Process objects; descriptors \(baseline) -> \(final)")
        try await wineCommands(logURL.deletingLastPathComponent())
    }
}
''')
        binary = work / 'probe'
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(binary),
            str(repo / 'Flagon/Core/System/FlagonIdentity.swift'),
            str(repo / 'Flagon/Core/System/ProcessRunner.swift'),
            str(repo / 'Flagon/Core/System/PlatformSupport.swift'),
            str(repo / 'Flagon/Core/Wine/ProcessStream.swift'),
            str(repo / 'Flagon/Core/Wine/WineExecutor.swift'),
            str(repo / 'Flagon/Core/Wine/WineProcesses.swift'),
            str(repo / 'Flagon/Core/Wine/WineServerStop.swift'), str(probe),
        ], check=True)
        subprocess.run([str(binary), str(helper), str(work / 'command.log')], check=True, timeout=30,
                       env={**os.environ, 'CFFIXED_USER_HOME': str(work)})


if __name__ == '__main__':
    main()
