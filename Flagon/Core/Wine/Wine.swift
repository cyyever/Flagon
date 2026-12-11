//
//  Wine.swift
//  Flagon
//
//  This file is part of Flagon (derived from Whisky).
//
//  Flagon is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Flagon is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Flagon.
//  If not, see https://www.gnu.org/licenses/.
//

import Foundation
import OSLog
import Synchronization

public class Wine {
    private static let terminating = Mutex(false)

    static func beginTermination() {
        terminating.withLock { $0 = true }
    }

    static func cancelTermination() {
        terminating.withLock { $0 = false }
    }

    /// Run a process on a executable file given by the `executableURL`
    private static func runProcess(
        name: String? = nil, args: [String], environment: [String: String], executableURL: URL, directory: URL? = nil,
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = args
        process.currentDirectoryURL = directory ?? executableURL.deletingLastPathComponent()
        // `.environment` replaces, so a bare assignment leaves the bottle with no
        // HOME — the Vulkan loader's ICD search path. Guarded by
        // tests/env-contract-test.sh.
        //
        // Wine's dependencies are statically linked. Strip inherited DYLD_
        // overrides (including those injected by developer tools) so they cannot
        // replace system libraries used by Wine's Unix modules.
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") }
            .merging(environment, uniquingKeysWith: { $1 })
        process.qualityOfService = .userInitiated

        Logger.wineKit.info("Running: \(executableURL.path) \(args.joined(separator: " "))")
        Logger.wineKit.info("Environment: \(environment.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")

        return try terminating.withLock { stopping in
            guard !stopping else { throw CancellationError() }
            return try process.runStream(
                name: name ?? args.joined(separator: " "), fileHandle: fileHandle
            )
        }
    }

    /// Run a `wine` process with the given arguments and environment variables returning a stream of output
    private static func runWineProcess(
        name: String? = nil, args: [String], environment: [String: String] = [:],
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        return try runProcess(
            name: name, args: args, environment: environment, executableURL: WineRuntime.bundled().wineURL,
            fileHandle: fileHandle
        )
    }

    /// Run a `wineserver` process with the given arguments and environment variables returning a stream of output
    private static func runWineserverProcess(
        name: String? = nil, args: [String], environment: [String: String] = [:],
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        return try runProcess(
            name: name, args: args, environment: environment, executableURL: WineRuntime.bundled().wineserverURL,
            fileHandle: fileHandle
        )
    }

    /// Run a `wine` process with the given arguments and environment variables returning a stream of output
    public static func runWineProcess(
        name: String? = nil, args: [String], bottle: Bottle, environment: [String: String] = [:]
    ) throws -> AsyncStream<ProcessOutput> {
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        fileHandle.writeInfo(for: bottle)

        return try runWineProcess(
            name: name, args: args,
            environment: constructWineEnvironment(for: bottle, environment: environment),
            fileHandle: fileHandle
        )
    }

    /// Run a `wineserver` process with the given arguments and environment variables returning a stream of output
    public static func runWineserverProcess(
        name: String? = nil, args: [String], bottle: Bottle, environment: [String: String] = [:]
    ) throws -> AsyncStream<ProcessOutput> {
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        fileHandle.writeInfo(for: bottle)

        return try runWineserverProcess(
            name: name, args: args,
            environment: constructWineServerEnvironment(for: bottle, environment: environment),
            fileHandle: fileHandle
        )
    }

    private static func resolveLauncher(
        for url: URL, in bottle: Bottle, directExe: Bool
    ) throws -> (executable: URL, wineLoader: String?) {
        let runtime = try WineRuntime.bundled()
        guard directExe else { return (runtime.wineURL, nil) }
        let displayName = AppLauncherWrapper.displayName(for: url, in: bottle)
        if let wrapped = try? AppLauncherWrapper.prepare(displayName: displayName, runtime: runtime) {
            return (wrapped, wrapped.path)
        }
        return (runtime.wineURL, nil)
    }

    /// Convert a file URL inside `<bottle>/drive_c/` to a native Windows `C:\...` path
    /// so `.exe` launches can invoke Wine directly without a `start /unix` hop.
    private static func windowsPath(for url: URL, in bottle: Bottle) -> String {
        let driveC = bottle.url.appending(path: "drive_c").standardizedFileURL.path
        let target = url.standardizedFileURL.path
        let prefix = driveC.hasSuffix("/") ? driveC : driveC + "/"
        if target.hasPrefix(prefix) {
            let relative = target.dropFirst(prefix.count).replacingOccurrences(of: "/", with: "\\")
            return "C:\\" + relative
        }
        return url.path(percentEncoded: false)
    }

    /// Execute a Windows program in `bottle`.
    ///
    /// Fire-and-forget `.exe` launches invoke Wine directly (skipping the extra
    /// `start.exe` process hop); installers (`waitForExit: true`) and non-`.exe`
    /// files use `start /unix` (with `/wait` when waiting for exit).
    public static func runProgram(
        at url: URL, args: [String] = [], bottle: Bottle,
        environment: [String: String] = [:], waitForExit: Bool = false
    ) async throws {
        try Task.checkCancellation()
        // Installer path: stream + log the output. `start /wait` keeps the `wine`
        // process alive until the installer exits, so the stream completes cleanly
        // (no surviving child holds the pipe open).
        if waitForExit {
            let allArgs = ["start", "/wait", "/unix", url.path(percentEncoded: false)] + args
            let stream = try Self.runWineProcess(
                name: url.lastPathComponent, args: allArgs, bottle: bottle, environment: environment
            )
            _ = try await complete(stream, name: url.lastPathComponent, collectOutput: false)
            return
        }

        // Fire-and-forget launch (a game, Steam): write output to a log file so
        // there is no pipe backpressure and launched programs inherit the fd.
        // Direct `.exe` launches skip `start.exe` to save a full Wine process spawn.
        let directExe = url.pathExtension.lowercased() == "exe"
        let launchArgs =
            directExe
            ? [windowsPath(for: url, in: bottle)] + args
            : ["start", "/unix", url.path(percentEncoded: false)] + args
        let launcher = try resolveLauncher(for: url, in: bottle, directExe: directExe)
        let process = Process()
        process.executableURL = launcher.executable
        process.arguments = launchArgs
        process.currentDirectoryURL =
            directExe
            ? url.deletingLastPathComponent()
            : launcher.executable.deletingLastPathComponent()
        // As in `runProcess`, merge Flagon's environment with inherited values.
        var wineEnv = constructWineEnvironment(for: bottle, environment: environment)
        if let customLoader = launcher.wineLoader {
            wineEnv["WINELOADER"] = customLoader
        }
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") }
            .merging(wineEnv, uniquingKeysWith: { $1 })
        process.qualityOfService = .userInitiated
        let fileHandle = try? makeFileHandle()
        defer { try? fileHandle?.close() }
        if let fileHandle {
            fileHandle.writeApplicaitonInfo()
            fileHandle.writeInfo(for: bottle)
            fileHandle.writeInfo(for: process)
            process.standardOutput = fileHandle
            process.standardError = fileHandle
        } else {
            // Logging is a debugging aid; never let it stop a launch.
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        Logger.wineKit.info("Launching: \(launchArgs.joined(separator: " "))")
        try Task.checkCancellation()
        try Self.terminating.withLock { stopping in
            guard !stopping else { throw CancellationError() }
            try process.run()
        }

        // Direct `.exe` launch: `process` is the app itself, so return immediately.
        if directExe { return }
        try await waitForLauncher(process)
    }

    /// Run a `wineserver` command with the given arguments and return the output result
    private static func runWineserver(_ args: [String], bottle: Bottle) async throws -> String {
        try Task.checkCancellation()
        let stream = try Self.runWineserverProcess(args: args, bottle: bottle, environment: [:])
        return try await complete(stream, name: "wineserver")
    }

    @discardableResult
    /// Run a `wine` command with the given arguments and return the output result
    public static func runWine(
        _ args: [String], bottle: Bottle?, environment: [String: String] = [:]
    ) async throws -> String {
        try Task.checkCancellation()
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        var environment = environment

        if let bottle {
            fileHandle.writeInfo(for: bottle)
            environment = constructWineEnvironment(for: bottle, environment: environment)
        }

        let stream = try runWineProcess(
            args: args, environment: environment, fileHandle: fileHandle
        )
        return try await complete(stream, name: args.first ?? "wine")
    }

    public static func killBottle(bottle: Bottle) {
        Task.detached(priority: .userInitiated) {
            do {
                _ = try await runWineserver(["-k"], bottle: bottle)
            } catch {
                Logger.wineKit.warning("Failed to kill wineserver: \(error.localizedDescription)")
            }
        }
    }

    /// Await this app's server shutdown for every selected prefix, with one
    /// shared deadline. No unrelated runtime or unscoped process is terminated.
    static func stopBottles(at urls: [URL]) async throws {
        let prefixes = Set(urls.map { $0.resolvingSymlinksInPath().standardizedFileURL })
        guard !prefixes.isEmpty else { return }
        let server = try WineRuntime.bundled().wineserverURL
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        let failures = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for prefix in prefixes {
                group.addTask {
                    do {
                        try await WineServerStop.stop(prefix: prefix, executable: server, deadline: deadline)
                        return nil
                    } catch {
                        return "\(prefix.lastPathComponent): \(error.localizedDescription)"
                    }
                }
            }
            var failures: [String] = []
            for await failure in group {
                if let failure { failures.append(failure) }
            }
            return failures
        }
        let paths = Set(prefixes.map(\.path))
        let remaining = try await WineServerStop.waitForClients(deadline: deadline) {
            WineProcesses.all().filter { pid in
                if let value = WineProcesses.argvAndEnv(pid)?.env["WINEPREFIX"] {
                    let path = URL(fileURLWithPath: value).resolvingSymlinksInPath().standardizedFileURL.path
                    if paths.contains(path) { return true }
                }
                guard let cwd = WineProcesses.workingDirectory(pid) else { return false }
                return paths.contains { cwd == $0 || cwd.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
            }
        }
        guard failures.isEmpty && remaining.isEmpty else {
            Logger.wineKit.error(
                "Quit cleanup failed: \(failures.joined(separator: "; ")); remaining Wine PIDs: \(remaining)")
            throw WineServerStop.Failure.incomplete
        }
    }

}

private extension Wine {
    enum CommandFailure: LocalizedError {
        case exited(String, Int32)
        case signalled(String, Int32)
        case incomplete(String)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .exited(let name, let status): return "\(name) exited with status \(status)."
            case .signalled(let name, let signal): return "\(name) was terminated by signal \(signal)."
            case .incomplete(let name): return "\(name) ended without a process result."
            case .timedOut(let name): return "\(name) did not finish within 30 seconds."
            }
        }
    }

    static func requireSuccess(_ process: Process, name: String) throws {
        if process.terminationReason == .uncaughtSignal {
            throw CommandFailure.signalled(name, process.terminationStatus)
        }
        if process.terminationStatus != 0 {
            throw CommandFailure.exited(name, process.terminationStatus)
        }
    }

    /// Bounded wait for `wine start` to hand off and exit.
    static func waitForLauncher(_ process: Process) async throws {
        do {
            for _ in 0..<300 {  // ~30s at 100ms
                if !process.isRunning { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
        if process.isRunning {
            Logger.wineKit.warning("`wine start` did not exit within ~30s; abandoning the launcher")
            process.terminate()
            throw CommandFailure.timedOut("wine start")
        }
        try requireSuccess(process, name: "wine start")
    }

    /// An AsyncStream ends normally when its consumer is cancelled. Preserve that
    /// distinction, and the command's exit status, before callers continue setup.
    static func complete(
        _ stream: AsyncStream<ProcessOutput>, name: String, collectOutput: Bool = true
    ) async throws -> String {
        var result: [String] = []
        var completed: Process?
        for await output in stream {
            switch output {
            case .started: break
            case .terminated(let process): completed = process
            case .message(let message), .error(let message):
                if collectOutput { result.append(message) }
            }
        }
        try Task.checkCancellation()
        guard let completed else { throw CommandFailure.incomplete(name) }
        try requireSuccess(completed, name: name)
        return result.joined()
    }

    /// Construct an environment merging the bottle values with the given values
    private static func constructWineEnvironment(
        for bottle: Bottle, environment: [String: String] = [:]
    ) -> [String: String] {
        // Only what the launcher alone can know. All Wine third-party libraries
        // (GnuTLS, GMP, FreeType, SDL2, FFmpeg, Vulkan-Loader) are statically linked
        // into Wine's unixlib .so modules, so no DYLD_FALLBACK_LIBRARY_PATH is needed.
        // Runtime defaults (Windows 11, Retina + display DPI, NVAPI/NGX fake DLLs,
        // MULLION_ENABLE_NVEXT, macOS system proxy inheritance, WINEMSYNC,
        // WINE_DISABLE_IPV6, WINE_NX_COMPAT, PROTON_DISABLE_LSTEAMCLIENT,
        // SDL_JOYSTICK_MFI) live in proton-wine and Mullion.
        var result: [String: String] = [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "-all",
            // Rosetta reads this before Wine starts. All supported macOS
            // versions translate AVX/AVX2; advertise it so games can detect
            // those instructions without a per-bottle preference.
            "ROSETTA_ADVERTISE_AVX": "1",
            // Let wineserver reap orphaned background helpers (e.g. storefront
            // web helpers / crash reporters) once the last GUI process exits.
            "PROTON_REAP_BACKGROUND_HELPERS": "1",
        ]
        result.merge(environment, uniquingKeysWith: { $1 })
        return result
    }

    /// Minimal environment for native arm64 `wineserver` (no Rosetta, x86_64 dylibs, or proxy injection).
    private static func constructWineServerEnvironment(
        for bottle: Bottle, environment: [String: String] = [:]
    ) -> [String: String] {
        var result: [String: String] = [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "-all",
            "PROTON_REAP_BACKGROUND_HELPERS": "1",
        ]
        result.merge(environment, uniquingKeysWith: { $1 })
        return result
    }
}

extension Wine {
    public static let logsFolder = FileManager.default.urls(
        for: .libraryDirectory, in: .userDomainMask
    )[0].appending(path: "Logs").appending(path: Bundle.flagonBundleIdentifier)

    public static func makeFileHandle() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: Self.logsFolder.path) {
            try FileManager.default.createDirectory(at: Self.logsFolder, withIntermediateDirectories: true)
        }

        let dateString = Date.now.ISO8601Format()
        let fileURL = Self.logsFolder.appending(path: "\(dateString)-\(UUID().uuidString)").appendingPathExtension(
            "log")
        try "".write(to: fileURL, atomically: true, encoding: .utf8)
        return try FileHandle(forWritingTo: fileURL)
    }
}
