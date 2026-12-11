//
//  StorefrontProcessReaper.swift
//  Flagon
//
//  This file is part of Flagon.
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

import Darwin
import Foundation

/// Captures and stops confirmed storefront helper processes within one bottle prefix.
/// Every signal re-verifies process identity, `WINEPREFIX`, executable name, and client state.
enum StorefrontProcessReaper {
    struct Target: Equatable, Sendable {
        let identity: WineProcesses.ProcessIdentity
        let command: String
    }

    struct Profile: Sendable {
        let name: String
        let helperNames: Set<String>
        let isClientRunning: @Sendable (URL) -> Bool
    }

    enum Failure: LocalizedError, Equatable {
        case clientRunning(String)
        case identityChanged(String)
        case signalFailed(String, Int32)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .clientRunning(let name):
                return "\(name) is already running. Quit it before trying again."
            case .identityChanged(let name):
                return "A previous \(name) helper changed while being stopped. Please try again."
            case .signalFailed(let name, let code):
                return "Could not stop a previous \(name) helper (error \(code))."
            case .timedOut(let name):
                return "A previous \(name) helper did not exit in time. Please try again."
            }
        }
    }

    /// Standard Wine background/system processes that should not block automatic
    /// orphan helper cleanup after a storefront exits.
    private static let wineSystemProcesses: Set<String> = [
        "conhost.exe",
        "explorer.exe",
        "plugplay.exe",
        "rpcss.exe",
        "services.exe",
        "start.exe",
        "svchost.exe",
        "tabtip.exe",
        "wineboot.exe",
        "winedevice.exe",
    ]

    struct ExecutableInfo: Equatable, Sendable {
        let identity: WineProcesses.ProcessIdentity
        let command: String
        let basename: String
    }

    static func executableInfo(of pid: pid_t, in prefix: URL) -> ExecutableInfo? {
        guard let identity = WineProcesses.identity(pid),
            URL(fileURLWithPath: identity.executable).lastPathComponent == "wine",
            let info = WineProcesses.argvAndEnv(pid),
            let value = info.env["WINEPREFIX"], value.hasPrefix("/"),
            URL(fileURLWithPath: value).resolvingSymlinksInPath().standardizedFileURL.pathComponents
                == prefix.pathComponents
        else { return nil }
        var arguments = info.arguments[...]
        // Wine normally shifts the Windows executable into argv[0]. Accept the
        // initial native-loader form too, without examining later app arguments.
        if let first = arguments.first, URL(fileURLWithPath: first).lastPathComponent == "wine" {
            arguments = arguments.dropFirst()
        }
        guard let command = arguments.first,
            let basename = command.replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/").last.map({ $0.lowercased() }),
            WineProcesses.identity(pid) == identity
        else { return nil }
        return ExecutableInfo(identity: identity, command: command, basename: basename)
    }

    static func target(_ pid: pid_t, in prefix: URL, profile: Profile) -> Target? {
        guard let info = executableInfo(of: pid, in: prefix),
            profile.helperNames.contains(info.basename)
        else { return nil }
        return Target(identity: info.identity, command: info.command)
    }

    /// True when any Wine process in `prefix` is neither a known helper in `helperNames`
    /// nor a standard Wine system daemon (e.g. a running game or installer).
    static func hasActiveNonHelperProcesses(in prefix: URL, helperNames: Set<String>) -> Bool {
        let canonical = prefix.resolvingSymlinksInPath().standardizedFileURL
        let prefixPath = canonical.path
        let prefixWithSlash = prefixPath.hasSuffix("/") ? prefixPath : prefixPath + "/"

        for pid in WineProcesses.all() {
            guard let identity = WineProcesses.identity(pid),
                URL(fileURLWithPath: identity.executable).lastPathComponent == "wine"
            else { continue }

            if let info = executableInfo(of: pid, in: canonical) {
                if !helperNames.contains(info.basename) && !wineSystemProcesses.contains(info.basename) {
                    return true
                }
                continue
            }

            // If the process explicitly declares a different WINEPREFIX, it belongs
            // to another bottle regardless of its working directory.
            if let value = WineProcesses.argvAndEnv(pid)?.env["WINEPREFIX"], value.hasPrefix("/") {
                let other = URL(fileURLWithPath: value).resolvingSymlinksInPath().standardizedFileURL
                if other.pathComponents != canonical.pathComponents {
                    continue
                }
            }

            // Conservative fallback: if argv/env cannot be read for a Wine process
            // whose cwd is inside this prefix, treat it as active so we never
            // interrupt an unknown game or installer.
            if let cwd = WineProcesses.workingDirectory(pid), cwd == prefixPath || cwd.hasPrefix(prefixWithSlash) {
                return true
            }
        }
        return false
    }

    static func stop(
        _ targets: [Target], in prefix: URL, profile: Profile,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5))
    ) async throws {
        guard !targets.isEmpty else { return }
        try signal(targets, in: prefix, profile: profile, value: SIGTERM, deadline: deadline)
        let grace = min(deadline, ContinuousClock.now.advanced(by: .seconds(1)))
        var remaining = try await wait(targets, until: grace)
        guard !remaining.isEmpty else { return }
        guard ContinuousClock.now < deadline else { throw Failure.timedOut(profile.name) }
        try signal(remaining, in: prefix, profile: profile, value: SIGKILL, deadline: deadline)
        remaining = try await wait(remaining, until: deadline)
        guard remaining.isEmpty else { throw Failure.timedOut(profile.name) }
    }

    private static func signal(
        _ targets: [Target], in prefix: URL, profile: Profile, value: Int32,
        deadline: ContinuousClock.Instant
    ) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Failure.timedOut(profile.name) }
        guard !profile.isClientRunning(prefix) else { throw Failure.clientRunning(profile.name) }
        for captured in targets {
            try Task.checkCancellation()
            let pid = captured.identity.pid
            guard WineProcesses.identity(pid) == captured.identity else { continue }
            guard target(pid, in: prefix, profile: profile) == captured else {
                throw Failure.identityChanged(profile.name)
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timedOut(profile.name) }
            if kill(pid, value) != 0 && errno != ESRCH {
                throw Failure.signalFailed(profile.name, errno)
            }
        }
    }

    private static func wait(_ targets: [Target], until deadline: ContinuousClock.Instant) async throws -> [Target] {
        var remaining = targets
        while true {
            try Task.checkCancellation()
            // Read only process identity while waiting: argv may disappear during
            // exit, and a reused PID is no longer the process we signalled.
            remaining.removeAll { !WineProcesses.isRunning($0.identity) }
            if remaining.isEmpty || ContinuousClock.now >= deadline { return remaining }
            try await Task.sleep(until: min(deadline, .now.advanced(by: .milliseconds(50))), clock: .continuous)
        }
    }
}
