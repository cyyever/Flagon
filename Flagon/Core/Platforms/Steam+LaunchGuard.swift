//
//  Steam+LaunchGuard.swift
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

import CoreGraphics
import Darwin
import Foundation

// Single-instance launch guard: keeps Steam to one clean CEF login tree.
public enum Steam {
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
        let prefix = bottle.url.resolvingSymlinksInPath().standardizedFileURL
        let staleSteam = WineProcesses.all().compactMap { SteamProcessReaper.target($0, in: prefix) }
        guard !staleSteam.isEmpty else { return }
        try await SteamProcessReaper.stop(staleSteam, in: prefix)
    }

    /// True when any Wine process running inside `bottle` has mapped a visible,
    /// normal-layer window onto the macOS screen. Uses `CGWindowListCopyWindowInfo`
    /// (window metadata only — no Screen Recording or Accessibility permission needed).
    public static func hasVisibleBottleWindow(in bottle: Bottle) -> Bool {
        let prefix = bottle.url.path(percentEncoded: false)
        let pids = Set(WineProcesses.withWorkingDirectory(under: prefix))
        guard !pids.isEmpty,
            let raw = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]]
        else {
            return false
        }
        for entry in raw {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                pids.contains(ownerPID),
                let layer = entry[kCGWindowLayer as String] as? Int,
                layer == 0
            else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict)
            else { continue }
            if rect.width >= 80, rect.height >= 60 { return true }
        }
        return false
    }

    /// Wait after `wine start Steam.exe` returns until Steam actually maps a window
    /// (or exits early / reaches a ~45s bound). Progress reflects process/window
    /// observations rather than renderer counts or a simulated percentage.
    public static func waitForWindowAfterLaunch(
        in bottle: Bottle,
        onProgress: @Sendable (Double, String?) async -> Void
    ) async {
        var sawSteam = false
        var missingTicksAfterSawSteam = 0
        for _ in 0..<180 {  // ~45s at 250ms
            guard !Task.isCancelled else { return }
            if hasVisibleBottleWindow(in: bottle) {
                await onProgress(1.0, String(localized: "launch.ready", defaultValue: "Ready"))
                try? await Task.sleep(for: .milliseconds(350))
                return
            }

            let running = !WineProcesses.matching(patterns: ["steam.exe"], in: bottle).isEmpty
            if running {
                if !sawSteam {
                    sawSteam = true
                    await onProgress(0.4, nil)
                }
                missingTicksAfterSawSteam = 0
            } else if sawSteam {
                // Allow a brief gap (~1.5s) in case Steam's bootstrapper restarts steam.exe.
                missingTicksAfterSawSteam += 1
                if missingTicksAfterSawSteam >= 6 {
                    return
                }
            }

            try? await Task.sleep(for: .milliseconds(250))
        }
    }

}
