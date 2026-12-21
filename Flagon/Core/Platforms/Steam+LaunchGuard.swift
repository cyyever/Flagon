// Copyright (c) 2026 cyy. All rights reserved.

import CoreGraphics
import Darwin
import Foundation

// Single-instance launch guard: keeps Steam to one clean CEF login tree.
public enum Steam {
    static let reaperProfile = StorefrontProcessReaper.Profile(
        name: "Steam",
        helperNames: [
            "steamwebhelper.exe",
            "steamservice.exe",
            "steamerrorreporter.exe",
            "steamerrorreporter64.exe",
        ],
        isClientRunning: { _ in Steam.isSteamRunning() }
    )

    /// True when a Steam client (`steam.exe`) is already running in any bottle.
    public static func isSteamRunning() -> Bool {
        !WineProcesses.matching(patterns: ["steam.exe"]).isEmpty
    }

    /// True when `url` is the Steam client executable — the one launch we guard.
    /// Games and other programs are unaffected (they never trigger a reap).
    public static func isSteamClient(_ url: URL) -> Bool {
        url.lastPathComponent.caseInsensitiveCompare("Steam.exe") == .orderedSame
    }

    /// Stop confirmed Steam helpers left after the client exits. Other apps and
    /// the bottle's services/server remain available for reuse.
    public static func reapSteamProcesses(in bottle: Bottle) async throws {
        try await StorefrontProcessReaper.reap(in: bottle.url, profile: reaperProfile)
    }

    /// True when any Wine process running inside `bottle` has mapped a visible,
    /// normal-layer window onto the macOS screen. Uses `CGWindowListCopyWindowInfo`
    /// first so only the handful of on-screen window owners are inspected instead
    /// of scanning every running PID.
    public static func hasVisibleBottleWindow(in bottle: Bottle) -> Bool {
        guard
            let raw = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]]
        else {
            return false
        }
        var checkedPIDs: Set<pid_t> = []
        for entry in raw {
            guard let layer = entry[kCGWindowLayer as String] as? Int,
                layer == 0,
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict),
                rect.width >= 80, rect.height >= 60,
                let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                checkedPIDs.insert(ownerPID).inserted
            else { continue }
            if WineProcesses.belongsToBottle(ownerPID, inPrefix: bottle.url) {
                return true
            }
        }
        return false
    }

    /// Map observed lowercased Wine process argvs in a bottle to a monotonic Steam
    /// startup milestone before the main window maps.
    static func launchMilestone(forLowercasedArgvs argvs: [String]) -> (steamRunning: Bool, progress: Double) {
        var steamRunning = false
        var hasService = false
        var webHelperCount = 0
        for argv in argvs {
            if argv.contains("steam.exe") {
                steamRunning = true
            }
            if argv.contains("steamservice.exe") {
                hasService = true
            }
            if argv.contains("steamwebhelper.exe") {
                webHelperCount += 1
            }
        }
        guard steamRunning else { return (false, 0.0) }
        if webHelperCount >= 3 { return (true, 0.85) }
        if webHelperCount >= 1 { return (true, 0.70) }
        if hasService { return (true, 0.55) }
        return (true, 0.40)
    }

    /// Wait after `wine start Steam.exe` returns until Steam actually maps a window
    /// (or exits early / reaches a ~45s bound).
    public static func waitForWindowAfterLaunch(
        in bottle: Bottle,
        onProgress: @Sendable (Double, String?) async -> Void
    ) async {
        await StorefrontProcessReaper.waitForWindowAfterLaunch(
            in: bottle,
            milestone: { argvs in
                let m = launchMilestone(forLowercasedArgvs: argvs)
                return (m.steamRunning, m.progress)
            },
            onProgress: onProgress
        )
    }
}
