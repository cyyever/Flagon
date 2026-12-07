//
//  Steam+LaunchGuard.swift
//  WhiskyKit
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import CoreGraphics
import Darwin
import Foundation

// Single-instance launch guard: keeps Steam to one clean CEF login tree.
public enum Steam {
    /// Substrings unique to Steam's Wine-side process tree — the client `steam.exe`,
    /// its CEF host `steamwebhelper` / `cef.win64` / `cef.win32` subprocesses, and
    /// the background `steamservice` / `steamerrorreporter`. Matched against each
    /// process's argv (see `matchingPIDs`); none appears in the Flagon launcher's own
    /// argv, and a reap only runs before starting a new Steam, so it can neither kill
    /// Flagon itself nor a launch in flight.
    private static let steamProcessPatterns =
        ["steam.exe", "steamwebhelper", "cef.win64", "cef.win32", "steamservice", "steamerrorreporter"]

    /// True when a Steam client (`steam.exe`) is already running in any bottle.
    public static func isSteamRunning() -> Bool {
        !WineProcesses.matching(patterns: ["steam.exe"]).isEmpty
    }

    /// True when `url` is the Steam client executable — the one launch we guard.
    /// Games and other programs are unaffected (they never trigger a reap).
    public static func isSteamClient(_ url: URL) -> Bool {
        url.lastPathComponent.caseInsensitiveCompare("Steam.exe") == .orderedSame
    }

    /// Clear everything Steam left behind so a fresh launch starts clean — kill the
    /// client, its CEF login trees, and the background service, then the bottle's
    /// wineserver. Call only when no live client is running (`isSteamRunning` is false).
    ///
    /// Two things must be cleared. (1) Steam's mutex does not survive Wine's wineserver
    /// lifecycle: when the server is killed or restarts (Wine rebuilds, `wineserver -k`,
    /// crashes), running `steamwebhelper` trees reparent to launchd (PPID 1) and detach
    /// from the new server — `wineserver -k` can no longer reach them, so they are
    /// killed directly. (2) The old wineserver itself: an orphaned/detached one keeps a
    /// Steam bound to a dead session whose windows macOS no longer maps (the
    /// invisible-Steam trap). It is found by its `WINEPREFIX` environment and killed
    /// with `kill(2)` — not `wineserver -k`, which can't reach a detached session.
    public static func reapSteamProcesses(in bottle: Bottle) async {
        await SteamLaunchGuard.shared.serialize {
            let prefix = bottle.url.path(percentEncoded: false)
            let staleSteam = WineProcesses.matching(patterns: steamProcessPatterns)
            if !staleSteam.isEmpty {
                for pid in staleSteam {
                    kill(pid, SIGKILL)
                }
                // SIGKILL is prompt, but reparented children can take a moment to
                // disappear; wait (bounded ~5s) before clearing the server.
                for _ in 0..<25 {
                    if WineProcesses.matching(patterns: steamProcessPatterns).isEmpty { break }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            // Kill the bottle's whole Wine tree by working directory, not by name:
            // the wineserver plus its detached service processes (services.exe,
            // svchost.exe, plugplay.exe, rpcss.exe, tabtip.exe, winedevice.exe,
            // explorer.exe). Once these reparent to launchd their argv/env go
            // unreadable via KERN_PROCARGS2, so the pattern and WINEPREFIX-env
            // matchers above never see them, and killing the server does not
            // cascade to PPID-1 children — so they leak and pile up across every
            // server death (crash, `wineserver -k`, Wine rebuild). Their cwd stays
            // inside this bottle's prefix, readable via proc_pidinfo, and scoped to
            // this bottle so another bottle's Wine is never touched.
            for pid in WineProcesses.withWorkingDirectory(under: prefix) {
                kill(pid, SIGKILL)
            }
            // Belt and suspenders: a wineserver whose cwd is not under the prefix
            // is still caught by its WINEPREFIX environment.
            for pid in WineProcesses.wineservers(forPrefix: prefix) {
                kill(pid, SIGKILL)
            }
        }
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

/// Serializes Steam launch reaps within the process so two overlapping launch
/// requests can't interleave their reap-and-launch and momentarily leave two CEF
/// trees. Each call chains after the previous one's completion.
private actor SteamLaunchGuard {
    static let shared = SteamLaunchGuard()
    private var tail: Task<Void, Never> = Task {}

    func serialize(_ body: @escaping @Sendable () async -> Void) async {
        let previous = tail
        let task = Task {
            await previous.value
            await body()
        }
        tail = task
        await task.value
    }
}
