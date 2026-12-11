//
//  SteamProcessReaper.swift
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

/// A captured Steam helper, never a whole prefix or a name-only PID match.
enum SteamProcessReaper {
    typealias Target = StorefrontProcessReaper.Target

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

    private static let profile = StorefrontProcessReaper.Profile(
        name: "Steam",
        helperNames: [
            "steamwebhelper.exe",
            "steamservice.exe",
            "steamerrorreporter.exe",
            "steamerrorreporter64.exe",
        ],
        isClientRunning: { _ in Steam.isSteamRunning() }
    )

    static func target(_ pid: pid_t, in prefix: URL) -> Target? {
        StorefrontProcessReaper.target(pid, in: prefix, profile: profile)
    }

    static func stop(
        _ targets: [Target], in prefix: URL,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5))
    ) async throws {
        do {
            try await StorefrontProcessReaper.stop(targets, in: prefix, profile: profile, deadline: deadline)
        } catch let failure as StorefrontProcessReaper.Failure {
            switch failure {
            case .clientRunning: throw Failure.clientRunning
            case .identityChanged: throw Failure.identityChanged
            case .signalFailed(_, let code): throw Failure.signalFailed(code)
            case .timedOut: throw Failure.timedOut
            }
        }
    }
}
