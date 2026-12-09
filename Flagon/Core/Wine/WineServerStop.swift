//
//  WineServerStop.swift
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

import Darwin
import Foundation

enum WineServerStop {
    enum Failure: LocalizedError {
        case incomplete
        case timedOut
        case command(String, Int32)

        var errorDescription: String? {
            switch self {
            case .incomplete: return "Some apps could not be stopped. Flagon has cancelled quitting."
            case .timedOut: return "The request to stop apps timed out."
            case .command(let argument, let status): return "wineserver \(argument) exited with status \(status)."
            }
        }
    }

    static func stop(prefix: URL, executable: URL, deadline: ContinuousClock.Instant) async throws {
        let killed = try await command("-k", prefix: prefix, executable: executable, deadline: deadline)
        // -k returns 1 when no server exists. -w must still confirm completion.
        guard killed == 0 || killed == 1 else { throw Failure.command("-k", killed) }
        let waited = try await command("-w", prefix: prefix, executable: executable, deadline: deadline)
        guard waited == 0 else { throw Failure.command("-w", waited) }
    }

    /// The server lock can disappear before macOS finishes removing its clients.
    /// Give those processes the remaining shutdown budget without signalling them.
    static func waitForClients(
        deadline: ContinuousClock.Instant, remaining: @Sendable () -> [pid_t]
    ) async throws -> [pid_t] {
        try Task.checkCancellation()
        var clients = remaining()
        while !clients.isEmpty && ContinuousClock.now < deadline {
            let nextCheck = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(50)))
            try await Task.sleep(until: nextCheck, clock: .continuous)
            clients = remaining()
        }
        return clients
    }

    private static func command(
        _ argument: String, prefix: URL, executable: URL, deadline: ContinuousClock.Instant
    ) async throws -> Int32 {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Failure.timedOut }
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument]
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("WINE") }
            .merging(["WINEPREFIX": prefix.path, "WINEDEBUG": "-all"], uniquingKeysWith: { $1 })
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            while process.isRunning {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.timedOut }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch {
            // Only our short-lived -k/-w control process is signalled here.
            // The daemon and client scope remains the explicit WINEPREFIX.
            if process.isRunning { process.terminate() }
            for _ in 0..<10 where process.isRunning {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw error
        }
        guard process.terminationReason == .exit else {
            throw Failure.command(argument, process.terminationStatus)
        }
        return process.terminationStatus
    }
}
