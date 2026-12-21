// Copyright (c) 2026 cyy. All rights reserved.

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

    static func reap(in prefix: URL, profile: Profile) async throws {
        let canonical = prefix.resolvingSymlinksInPath().standardizedFileURL
        let staleHelpers = WineProcesses.all().compactMap {
            target($0, in: canonical, profile: profile)
        }
        guard !staleHelpers.isEmpty else { return }
        try await stop(staleHelpers, in: canonical, profile: profile)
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

    /// Wait after launching a storefront client until a bottle window maps
    /// (or the client exits early / reaches a ~45s bound).
    static func waitForWindowAfterLaunch(
        in bottle: Bottle,
        milestone: @Sendable ([String]) -> (running: Bool, progress: Double),
        onProgress: @Sendable (Double, String?) async -> Void
    ) async {
        var sawClient = false
        var reportedProgress = 0.0
        var missingTicksAfterSawClient = 0
        for _ in 0..<180 {  // ~45s at 250ms
            guard !Task.isCancelled else { return }
            if Steam.hasVisibleBottleWindow(in: bottle) {
                await onProgress(1.0, String(localized: "launch.ready", defaultValue: "Ready"))
                try? await Task.sleep(for: .milliseconds(350))
                return
            }

            let state = milestone(WineProcesses.argvs(inPrefix: bottle.url))
            if state.running {
                sawClient = true
                missingTicksAfterSawClient = 0
                if state.progress > reportedProgress {
                    reportedProgress = state.progress
                    await onProgress(reportedProgress, nil)
                }
            } else if sawClient {
                // Allow a brief gap (~1.5s) in case the bootstrapper restarts the client.
                missingTicksAfterSawClient += 1
                if missingTicksAfterSawClient >= 6 {
                    return
                }
            }

            try? await Task.sleep(for: .milliseconds(250))
        }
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
