//
//  SteamProcessReaper.swift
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

/// A captured Steam helper, never a whole prefix or a name-only PID match.
enum SteamProcessReaper {
    struct Target: Equatable, Sendable {
        let identity: WineProcesses.ProcessIdentity
        let command: String
    }

    enum Failure: LocalizedError {
        case clientRunning
        case identityChanged
        case signalFailed(Int32)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .clientRunning: return "Steam is already running. Quit it before trying again."
            case .identityChanged: return "A previous Steam helper changed while being stopped. Please try again."
            case .signalFailed(let code): return "Could not stop a previous Steam helper (error \(code))."
            case .timedOut: return "A previous Steam helper did not exit in time. Please try again."
            }
        }
    }

    private static let helperNames: Set<String> = [
        "steamwebhelper.exe", "steamservice.exe", "steamerrorreporter.exe", "steamerrorreporter64.exe",
    ]

    static func target(_ pid: pid_t, in prefix: URL) -> Target? {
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
            helperNames.contains(
                command.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map {
                    $0.lowercased()
                } ?? ""),
            WineProcesses.identity(pid) == identity
        else { return nil }
        return Target(identity: identity, command: command)
    }

    static func stop(
        _ targets: [Target], in prefix: URL,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5))
    ) async throws {
        guard !targets.isEmpty else { return }
        try signal(targets, in: prefix, value: SIGTERM, deadline: deadline)
        let grace = min(deadline, ContinuousClock.now.advanced(by: .seconds(1)))
        var remaining = try await wait(targets, until: grace)
        guard !remaining.isEmpty else { return }
        guard ContinuousClock.now < deadline else { throw Failure.timedOut }
        try signal(remaining, in: prefix, value: SIGKILL, deadline: deadline)
        remaining = try await wait(remaining, until: deadline)
        guard remaining.isEmpty else { throw Failure.timedOut }
    }

    private static func signal(
        _ targets: [Target], in prefix: URL, value: Int32, deadline: ContinuousClock.Instant
    ) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Failure.timedOut }
        guard !Steam.isSteamRunning() else { throw Failure.clientRunning }
        for captured in targets {
            try Task.checkCancellation()
            let pid = captured.identity.pid
            guard WineProcesses.identity(pid) == captured.identity else { continue }
            guard target(pid, in: prefix) == captured else { throw Failure.identityChanged }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            if kill(pid, value) != 0 && errno != ESRCH { throw Failure.signalFailed(errno) }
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
