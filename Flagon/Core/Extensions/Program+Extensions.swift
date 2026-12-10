//
//  Program+Extensions.swift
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

import AppKit
import Foundation

extension Program {
    /// GUI entry point: launch this program. Fire-and-forget — the launch (and
    /// its preparation) runs detached; errors surface via an alert.
    public func run() {
        Task.detached(priority: .userInitiated) {
            await self.launch()
        }
    }

    /// The single entry point for launching a program in a bottle. Every caller —
    /// GUI buttons, pins, and the file-open sheet — goes through here for process
    /// cleanup and launch feedback. Runtime defaults and graphics DLL selection
    /// are provided by the installed Proton build.
    public func launch() async {
        await ProgramLaunchCoordinator.shared.run(
            bottle: bottle.url, program: url, steam: Steam.isSteamClient(url)
        ) {
            await self.launchReserved()
        }
    }

    private func launchReserved() async {
        guard !Task.isCancelled else { return }
        let isSteam = Steam.isSteamClient(url)
        let isMSI = url.pathExtension.lowercased() == "msi"
        // Steam is single-instance: if a client is already running, warn and do not
        // start a second (their CEF trees would fight over the one -steampid). If
        // none is running, stop confirmed Steam helpers left by the old client.
        do {
            if isSteam {
                if Steam.isSteamRunning() {
                    await showSteamAlreadyRunningAlert()
                    return
                }
                await bottle.beginLaunching(
                    url,
                    status: String(localized: "launch.preparingSteam", defaultValue: "Preparing Steam…"),
                    progress: 0.12
                )
                try await Steam.reapSteamProcesses(in: bottle)
                await bottle.updateLaunchingStatus(
                    String(localized: "launch.startingSteam", defaultValue: "Starting Steam…"),
                    progress: 0.24
                )
            } else {
                let displayName = url.deletingPathExtension().lastPathComponent
                let format = NSLocalizedString(
                    isMSI ? "menu.platformInstalling" : "launch.startingProgram",
                    value: isMSI ? "Installing %@…" : "Starting %@…", comment: "")
                await bottle.beginLaunching(url, status: String(format: format, displayName), progress: 0.18)
            }

            // GOG Galaxy is single-instance too, but decides that from lock files that
            // outlive a killed process — leaving every later launch to quit silently
            // (exit 0, nothing on screen). Clear them when no client is running.
            if GogGalaxy.isGalaxyClient(url), !GogGalaxy.isGalaxyRunning(in: bottle) {
                GogGalaxy.clearStaleLocks(in: bottle)
            }
            try await Wine.runProgram(
                at: url, bottle: bottle, environment: generateEnvironment(), waitForExit: isMSI
            )
            if isMSI {
                await MainActor.run { bottle.refreshProgramLibrary() }
            } else {
                await waitForLaunchWindow(isSteam: isSteam)
            }
        } catch {
            if isMSI { await MainActor.run { bottle.refreshProgramLibrary() } }
            await bottle.endLaunching(url)
            if !isMSI || !(error is CancellationError) { await showRunError(message: error.localizedDescription) }
            return
        }
        await bottle.endLaunching(url)
        await WineProcesses.refreshRunningPrograms(in: [bottle])
    }

    private func waitForLaunchWindow(isSteam: Bool) async {
        if isSteam {
            let targetBottle = bottle
            await Steam.waitForWindowAfterLaunch(in: targetBottle) { progress, status in
                if let status {
                    await targetBottle.updateLaunchingStatus(status, progress: progress)
                } else {
                    await targetBottle.updateLaunchingProgress(progress)
                }
            }
        } else {
            // Keep feedback visible briefly until a window maps (bounded ~3s) so
            // double-clicking an exe never feels unresponsive.
            for _ in 0..<12 {
                guard !Task.isCancelled else { return }
                if Steam.hasVisibleBottleWindow(in: bottle) {
                    await bottle.updateLaunchingProgress(1.0)
                    try? await Task.sleep(for: .milliseconds(250))
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    @MainActor private func showRunError(message: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "alert.message")
        alert.informativeText =
            String(localized: "alert.info")
            + " \(self.url.lastPathComponent): "
            + message
        alert.alertStyle = .critical
        alert.addButton(withTitle: String(localized: "button.ok"))
        alert.runModal()
    }

    @MainActor private func showSteamAlreadyRunningAlert() {
        let alert = NSAlert()
        alert.messageText = String(
            localized: "alert.steamRunning.message", defaultValue: "Steam is already running")
        alert.informativeText = String(
            localized: "alert.steamRunning.info",
            defaultValue: "Quit the running Steam before launching it again.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "button.ok"))
        alert.runModal()
    }
}
