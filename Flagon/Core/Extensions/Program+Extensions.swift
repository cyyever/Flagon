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

    private func prepareLaunch(isSteam: Bool, isEpic: Bool, isMSI: Bool) async throws -> Bool {
        if isSteam {
            if Steam.isSteamRunning() {
                await showSteamAlreadyRunningAlert()
                return false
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
            return true
        }
        if isEpic {
            if Epic.isEpicRunning(in: bottle) {
                await showEpicAlreadyRunningAlert()
                return false
            }
            await bottle.beginLaunching(
                url,
                status: String(localized: "launch.preparingEpic", defaultValue: "Preparing Epic Games…"),
                progress: 0.12
            )
            try await Epic.reapEpicProcesses(in: bottle)
            await bottle.updateLaunchingStatus(
                String(localized: "launch.startingEpic", defaultValue: "Starting Epic Games…"),
                progress: 0.24
            )
            return true
        }
        let displayName = url.deletingPathExtension().lastPathComponent
        let format = NSLocalizedString(
            isMSI ? "menu.platformInstalling" : "launch.startingProgram",
            value: isMSI ? "Installing %@…" : "Starting %@…", comment: "")
        await bottle.beginLaunching(url, status: String(format: format, displayName), progress: 0.18)
        return true
    }

    private func launchReserved() async {
        guard !Task.isCancelled else { return }
        let launchURL = bottle.resolvedProgramURL(for: url)
        let isSteam = Steam.isSteamClient(launchURL)
        let isEpic = Epic.isEpicClient(launchURL)
        let isMSI = launchURL.pathExtension.lowercased() == "msi"
        // Steam and Epic are single-instance storefronts whose background helpers can
        // outlive the main client. Guard against duplicate instances and reap confirmed
        // stale helpers in this bottle before starting a fresh client.
        do {
            guard try await prepareLaunch(isSteam: isSteam, isEpic: isEpic, isMSI: isMSI) else { return }

            // GOG Galaxy is single-instance too, but decides that from lock files that
            // outlive a killed process — leaving every later launch to quit silently
            // (exit 0, nothing on screen). Clear them when no client is running.
            if GogGalaxy.isGalaxyClient(url), !GogGalaxy.isGalaxyRunning(in: bottle) {
                GogGalaxy.clearStaleLocks(in: bottle)
            }
            try await Wine.runProgram(
                at: launchURL, bottle: bottle, environment: generateEnvironment(), waitForExit: isMSI
            )
            if isMSI || launchURL != url {
                await MainActor.run { bottle.refreshProgramLibrary() }
            }
            if !isMSI {
                await waitForLaunchWindow(isSteam: isSteam, isEpic: isEpic)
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

    private func waitForLaunchWindow(isSteam: Bool, isEpic: Bool) async {
        if isSteam {
            let targetBottle = bottle
            await Steam.waitForWindowAfterLaunch(in: targetBottle) { progress, status in
                if let status {
                    await targetBottle.updateLaunchingStatus(status, progress: progress)
                } else {
                    await targetBottle.updateLaunchingProgress(progress)
                }
            }
        } else if isEpic {
            let targetBottle = bottle
            await Epic.waitForWindowAfterLaunch(in: targetBottle) { progress, status in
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

    @MainActor private func showEpicAlreadyRunningAlert() {
        let alert = NSAlert()
        alert.messageText = String(
            localized: "alert.epicRunning.message", defaultValue: "Epic Games Launcher is already running")
        alert.informativeText = String(
            localized: "alert.epicRunning.info",
            defaultValue: "Quit the running Epic Games Launcher or stop its bottle before launching it again.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "button.ok"))
        alert.runModal()
    }
}
