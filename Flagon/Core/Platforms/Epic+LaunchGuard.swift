//
//  Epic+LaunchGuard.swift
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

import Foundation

/// Single-instance launch guard and orphan helper reaper for Epic Games Launcher.
///
/// Unlike Steam (whose `steamwebhelper.exe` exits when `-steampid` disappears),
/// Epic leaves standalone background daemons (`EpicOnlineServicesUserHelper.exe`,
/// `EOSOverlayRenderer-*.exe`, `EpicWebHelper.exe`) alive after the launcher exits,
/// keeping `wineserver` and `winedevice.exe` running indefinitely.
public enum Epic {
    static let helperNames: Set<String> = [
        "crashreportclient.exe",
        "eosoverlayrenderer-win32-shipping.exe",
        "eosoverlayrenderer-win64-shipping.exe",
        "epicgamesupdater.exe",
        "epiconlineservicesuserhelper.exe",
        "epicwebhelper.exe",
    ]

    static let reaperProfile = StorefrontProcessReaper.Profile(
        name: "Epic Games",
        helperNames: helperNames,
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
        try await reapEpicProcesses(inPrefix: bottle.url)
    }

    static func reapEpicProcesses(inPrefix prefix: URL) async throws {
        let canonical = prefix.resolvingSymlinksInPath().standardizedFileURL
        let staleHelpers = WineProcesses.all().compactMap {
            StorefrontProcessReaper.target($0, in: canonical, profile: reaperProfile)
        }
        guard !staleHelpers.isEmpty else { return }
        try await StorefrontProcessReaper.stop(staleHelpers, in: canonical, profile: reaperProfile)
    }

    /// Automatic post-exit cleanup: after `EpicGamesLauncher.exe` exits, wait briefly
    /// for any `-ForcedRestart`, verify no games or installers are running in `prefix`,
    /// and reap orphaned Epic helpers so `wineserver` can exit cleanly.
    public static func reapOrphanedHelpersIfIdle(
        in prefix: URL,
        gracePeriod: Duration = .milliseconds(1500)
    ) async {
        let canonical = prefix.resolvingSymlinksInPath().standardizedFileURL
        if gracePeriod > .zero {
            try? await Task.sleep(for: gracePeriod)
        }
        guard !Task.isCancelled else { return }
        guard !isEpicRunning(inPrefix: canonical) else { return }
        guard !StorefrontProcessReaper.hasActiveNonHelperProcesses(in: canonical, helperNames: helperNames) else {
            return
        }
        try? await reapEpicProcesses(inPrefix: canonical)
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
    /// Progress reflects real startup milestones (`EpicGamesLauncher.exe` -> helpers -> window).
    public static func waitForWindowAfterLaunch(
        in bottle: Bottle,
        onProgress: @Sendable (Double, String?) async -> Void
    ) async {
        var sawEpic = false
        var reportedProgress = 0.0
        var missingTicksAfterSawEpic = 0
        for _ in 0..<180 {  // ~45s at 250ms
            guard !Task.isCancelled else { return }
            let snapshot = WineProcesses.bottleSnapshot(inPrefix: bottle.url)
            if Steam.hasVisibleWindow(ownedBy: snapshot.pids) {
                await onProgress(1.0, String(localized: "launch.ready", defaultValue: "Ready"))
                try? await Task.sleep(for: .milliseconds(350))
                return
            }

            let milestone = launchMilestone(forLowercasedArgvs: snapshot.lowercasedArgvs)
            if milestone.epicRunning {
                sawEpic = true
                missingTicksAfterSawEpic = 0
                if milestone.progress > reportedProgress {
                    reportedProgress = milestone.progress
                    await onProgress(reportedProgress, nil)
                }
            } else if sawEpic {
                // Allow a brief gap (~1.5s) in case Epic's bootstrapper restarts with -ForcedRestart.
                missingTicksAfterSawEpic += 1
                if missingTicksAfterSawEpic >= 6 {
                    return
                }
            }

            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}
