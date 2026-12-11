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

    /// Wait after launching Epic until its window maps (or exits early / reaches ~45s).
    public static func waitForWindowAfterLaunch(
        in bottle: Bottle,
        onProgress: @Sendable (Double, String?) async -> Void
    ) async {
        var sawEpic = false
        var missingTicksAfterSawEpic = 0
        for _ in 0..<180 {  // ~45s at 250ms
            guard !Task.isCancelled else { return }
            if Steam.hasVisibleBottleWindow(in: bottle) {
                await onProgress(1.0, String(localized: "launch.ready", defaultValue: "Ready"))
                try? await Task.sleep(for: .milliseconds(350))
                return
            }

            if isEpicRunning(in: bottle) {
                if !sawEpic {
                    sawEpic = true
                    await onProgress(0.4, nil)
                }
                missingTicksAfterSawEpic = 0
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
