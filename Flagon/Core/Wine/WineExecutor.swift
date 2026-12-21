// Copyright (c) 2026 cyy. All rights reserved.

import Foundation
import OSLog
import Synchronization

public enum Wine {
    // MARK: - Termination Guard

    private static let terminating = Mutex(false)

    static func beginTermination() {
        terminating.withLock { $0 = true }
    }

    static func cancelTermination() {
        terminating.withLock { $0 = false }
    }

    // MARK: - Logging

    public static let logsFolder: URL = FileManager.default.urls(
        for: .libraryDirectory,
        in: .userDomainMask
    )[0]
        .appending(path: "Logs")
        .appending(path: Bundle.flagonBundleIdentifier)

    public static func makeFileHandle() throws -> FileHandle {
        try FileManager.default.createDirectory(at: logsFolder, withIntermediateDirectories: true)
        let fileURL = logsFolder.appending(path: "\(Date.now.ISO8601Format())-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: fileURL.path(percentEncoded: false), contents: nil)
        return try FileHandle(forWritingTo: fileURL)
    }

    // MARK: - Public API

    public static func runProgram(
        at url: URL,
        args: [String] = [],
        bottle: Bottle,
        environment: [String: String] = [:],
        waitForExit: Bool = false
    ) async throws {
        try Task.checkCancellation()

        let runtime = try WineRuntime.bundled()
        let baseEnvironment = wineEnvironment(for: bottle, overrides: environment)
        let name = url.lastPathComponent

        if waitForExit {
            let logHandle = try makeFileHandle()
            logHandle.writeAppHeader()
            logHandle.writeInfo(for: bottle)

            let launchArgs = ["start", "/wait", "/unix", url.path(percentEncoded: false)] + args
            let stream = try startStream(
                executable: runtime.wineURL,
                arguments: launchArgs,
                environment: baseEnvironment,
                name: name,
                fileHandle: logHandle
            )
            _ = try await complete(stream, name: name, collectOutput: false)
            return
        }

        let directExe = url.pathExtension.lowercased() == "exe"
        let executableURL: URL
        let launchArgs: [String]
        let workingDirectory: URL
        var launchEnvironment = baseEnvironment

        if directExe {
            let winPath = windowsPath(for: url, in: bottle)
            launchArgs = [winPath] + args
            workingDirectory = url.deletingLastPathComponent()

            let displayName = AppLauncherWrapper.displayName(for: url, in: bottle)
            if let wrapper = try? AppLauncherWrapper.prepare(displayName: displayName, runtime: runtime) {
                executableURL = wrapper
                launchEnvironment["WINELOADER"] = wrapper.path
            } else {
                executableURL = runtime.wineURL
            }
        } else {
            executableURL = runtime.wineURL
            launchArgs = ["start", "/unix", url.path(percentEncoded: false)] + args
            workingDirectory = executableURL.deletingLastPathComponent()
        }

        let process = makeProcess(
            executable: executableURL,
            arguments: launchArgs,
            currentDirectory: workingDirectory,
            environment: launchEnvironment
        )

        let logHandle = try? makeFileHandle()
        defer { try? logHandle?.close() }
        if let logHandle {
            logHandle.writeAppHeader()
            logHandle.writeInfo(for: bottle)
            logHandle.writeInfo(for: process)
            process.standardOutput = logHandle
            process.standardError = logHandle
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }

        try Task.checkCancellation()
        try terminating.withLock { isTerminating in
            if isTerminating {
                throw CancellationError()
            }
            try process.run()
        }

        if directExe {
            return
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        do {
            while process.isRunning {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else {
                    process.terminate()
                    throw CommandFailure.timedOut(name)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch is CancellationError {
            if process.isRunning {
                process.terminate()
            }
            throw CancellationError()
        }

        if process.terminationReason == .uncaughtSignal {
            throw CommandFailure.signalled(name, process.terminationStatus)
        }
        guard process.terminationStatus == 0 else {
            throw CommandFailure.exited(name, process.terminationStatus)
        }
    }

    @discardableResult
    public static func runWine(
        _ args: [String],
        bottle: Bottle?,
        environment: [String: String] = [:]
    ) async throws -> String {
        try Task.checkCancellation()

        let runtime = try WineRuntime.bundled()
        let logHandle = try makeFileHandle()
        logHandle.writeAppHeader()
        if let bottle {
            logHandle.writeInfo(for: bottle)
        }

        let launchEnvironment = bottle.map { wineEnvironment(for: $0, overrides: environment) } ?? environment
        let name = args.first ?? "wine"
        let stream = try startStream(
            executable: runtime.wineURL,
            arguments: args,
            environment: launchEnvironment,
            name: name,
            fileHandle: logHandle
        )
        return try await complete(stream, name: name, collectOutput: true)
    }

    public static func killBottle(bottle: Bottle) {
        Task.detached(priority: .userInitiated) {
            do {
                try Task.checkCancellation()
                let runtime = try WineRuntime.bundled()
                let stream = try startStream(
                    executable: runtime.wineserverURL,
                    arguments: ["-k"],
                    environment: wineserverEnvironment(for: bottle),
                    name: "wineserver",
                    fileHandle: nil
                )
                _ = try await complete(stream, name: "wineserver", collectOutput: false)
            } catch {
                Logger.wineKit.warning(
                    "Failed to kill bottle \(bottle.url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    static func stopBottles(at urls: [URL]) async throws {
        var seen: Set<String> = []
        var prefixes: [URL] = []
        for url in urls {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            if seen.insert(resolved.path).inserted {
                prefixes.append(resolved)
            }
        }
        guard !prefixes.isEmpty else { return }

        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        let server = try WineRuntime.bundled().wineserverURL

        let failures = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for prefix in prefixes {
                group.addTask {
                    do {
                        try await WineServerStop.stop(prefix: prefix, executable: server, deadline: deadline)
                        return nil
                    } catch {
                        return "\(prefix.path): \(error.localizedDescription)"
                    }
                }
            }
            var errors: [String] = []
            for await message in group {
                if let message {
                    errors.append(message)
                }
            }
            return errors
        }

        let targetPaths = Set(prefixes.map(\.path))
        let targetSlashPrefixes = prefixes.map { url -> String in
            let path = url.path
            return path.hasSuffix("/") ? path : path + "/"
        }

        let remainingPIDs = try await WineServerStop.waitForClients(deadline: deadline) {
            WineProcesses.all().filter { pid in
                if let envPrefix = WineProcesses.argvAndEnv(pid)?.env["WINEPREFIX"],
                   envPrefix.hasPrefix("/")
                {
                    let canonical = URL(fileURLWithPath: envPrefix)
                        .resolvingSymlinksInPath()
                        .standardizedFileURL
                        .path
                    if targetPaths.contains(canonical) {
                        return true
                    }
                }
                if let cwd = WineProcesses.workingDirectory(pid) {
                    if targetPaths.contains(cwd) || targetSlashPrefixes.contains(where: { cwd.hasPrefix($0) }) {
                        return true
                    }
                }
                return false
            }
        }

        if !failures.isEmpty || !remainingPIDs.isEmpty {
            let failureSummary = failures.joined(separator: "; ")
            let pidSummary = remainingPIDs.map(String.init).joined(separator: ", ")
            Logger.wineKit.error(
                "Failed to stop bottles cleanly (errors: [\(failureSummary, privacy: .public)], remaining PIDs: [\(pidSummary, privacy: .public)])"
            )
            throw WineServerStop.Failure.incomplete
        }
    }

    // MARK: - Environment Helpers

    private static func wineEnvironment(for bottle: Bottle, overrides: [String: String] = [:]) -> [String: String] {
        [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "-all",
            "ROSETTA_ADVERTISE_AVX": "1",
            "PROTON_REAP_BACKGROUND_HELPERS": "1",
        ].merging(overrides, uniquingKeysWith: { $1 })
    }

    private static func wineserverEnvironment(for bottle: Bottle, overrides: [String: String] = [:]) -> [String: String] {
        [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "-all",
            "PROTON_REAP_BACKGROUND_HELPERS": "1",
        ].merging(overrides, uniquingKeysWith: { $1 })
    }

    private static func mergedHostEnvironment(overlay: [String: String]) -> [String: String] {
        ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") }
            .merging(overlay, uniquingKeysWith: { $1 })
    }

    // MARK: - Process Execution Primitives

    private enum CommandFailure: LocalizedError {
        case exited(String, Int32)
        case signalled(String, Int32)
        case incomplete(String)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .exited(let name, let status):
                "\(name) exited with status \(status)."
            case .signalled(let name, let signal):
                "\(name) terminated with signal \(signal)."
            case .incomplete(let name):
                "\(name) did not complete."
            case .timedOut(let name):
                "\(name) timed out."
            }
        }
    }

    private static func makeProcess(
        executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]
    ) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory ?? executable.deletingLastPathComponent()
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") }
            .merging(environment, uniquingKeysWith: { $1 })
        process.qualityOfService = .userInitiated
        return process
    }

    private static func startStream(
        executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String],
        name: String,
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        let process = makeProcess(
            executable: executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment
        )
        return try terminating.withLock { isTerminating in
            if isTerminating {
                try? fileHandle?.close()
                throw CancellationError()
            }
            return try process.runStream(name: name, fileHandle: fileHandle)
        }
    }

    private static func complete(
        _ stream: AsyncStream<ProcessOutput>,
        name: String,
        collectOutput: Bool = true
    ) async throws -> String {
        var chunks: [String] = []
        var terminatedProcess: Process?

        for await event in stream {
            switch event {
            case .started:
                break
            case .message(let text), .error(let text):
                if collectOutput {
                    chunks.append(text)
                }
            case .terminated(let process):
                terminatedProcess = process
            }
        }

        try Task.checkCancellation()

        guard let process = terminatedProcess else {
            throw CommandFailure.incomplete(name)
        }
        if process.terminationReason == .uncaughtSignal {
            throw CommandFailure.signalled(name, process.terminationStatus)
        }
        guard process.terminationStatus == 0 else {
            throw CommandFailure.exited(name, process.terminationStatus)
        }
        return collectOutput ? chunks.joined() : ""
    }

    private static func windowsPath(for url: URL, in bottle: Bottle) -> String {
        let driveC = bottle.url
            .appending(path: "drive_c", directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path(percentEncoded: false)
        let driveCPrefix = driveC.hasSuffix("/") ? driveC : driveC + "/"
        let resolvedTarget = url
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path(percentEncoded: false)
        if resolvedTarget.hasPrefix(driveCPrefix) {
            let relative = String(resolvedTarget.dropFirst(driveCPrefix.count))
            return "C:\\" + relative.replacingOccurrences(of: "/", with: "\\")
        }
        return url.path(percentEncoded: false)
    }
}
