// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

/// Single-instance launch guard and pre-launch helper reaper for Epic Games Launcher.
public enum Epic {
    static let reaperProfile = StorefrontProcessReaper.Profile(
        name: "Epic Games",
        helperNames: [
            "crashreportclient.exe",
            "eosoverlayrenderer-win32-shipping.exe",
            "eosoverlayrenderer-win64-shipping.exe",
            "epicgamesupdater.exe",
            "epiconlineservicesuserhelper.exe",
            "epicwebhelper.exe",
        ],
        isClientRunning: { prefix in isEpicRunning(inPrefix: prefix) }
    )

    /// True when `url` is the Epic Games Launcher client executable.
    public static func isEpicClient(_ url: URL) -> Bool {
        url.lastPathComponent.caseInsensitiveCompare("EpicGamesLauncher.exe") == .orderedSame
    }

    /// True when `EpicGamesLauncher.exe` is currently running in `bottle`.
    public static func isEpicRunning(in bottle: Bottle) -> Bool {
        isEpicRunning(inPrefix: bottle.url)
    }

    static func isEpicRunning(inPrefix prefix: URL) -> Bool {
        !WineProcesses.matching(patterns: ["EpicGamesLauncher.exe"], inPrefix: prefix).isEmpty
    }

    /// Stop confirmed Epic helpers left behind in `bottle` when the launcher is not running.
    public static func reapEpicProcesses(in bottle: Bottle) async throws {
        try await StorefrontProcessReaper.reap(in: bottle.url, profile: reaperProfile)
    }

    /// Map observed lowercased Wine process argvs in a bottle to a monotonic Epic
    /// startup milestone before the main window maps.
    static func launchMilestone(forLowercasedArgvs argvs: [String]) -> (epicRunning: Bool, progress: Double) {
        var epicRunning = false
        var hasOnlineServices = false
        var webHelperCount = 0
        for argv in argvs {
            if argv.contains("epicgameslauncher.exe") {
                epicRunning = true
            }
            if argv.contains("epiconlineservicesuserhelper.exe") {
                hasOnlineServices = true
            }
            if argv.contains("epicwebhelper.exe") {
                webHelperCount += 1
            }
        }
        guard epicRunning else { return (false, 0.0) }
        if webHelperCount >= 2 { return (true, 0.85) }
        if webHelperCount >= 1 || hasOnlineServices { return (true, 0.65) }
        return (true, 0.40)
    }

    /// Wait after launching Epic until its window maps (or exits early / reaches ~45s).
    public static func waitForWindowAfterLaunch(
        in bottle: Bottle,
        onProgress: @Sendable (Double, String?) async -> Void
    ) async {
        await StorefrontProcessReaper.waitForWindowAfterLaunch(
            in: bottle,
            milestone: { argvs in
                let m = launchMilestone(forLowercasedArgvs: argvs)
                return (m.epicRunning, m.progress)
            },
            onProgress: onProgress
        )
    }
}
