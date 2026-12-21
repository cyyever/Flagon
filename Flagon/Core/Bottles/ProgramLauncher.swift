// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import Foundation

extension Program {
    public func run() {
        Task(priority: .userInitiated) {
            await self.launch()
        }
    }

    public func launch() async {
        let environment = bottle[localeFor: url].launchEnvironment
        await ProgramLaunchCoordinator.shared.run(
            bottle: bottle.url,
            program: url,
            steam: Steam.isSteamClient(url)
        ) {
            await self.performLaunch(environment: environment)
        }
    }

    private nonisolated func performLaunch(environment: [String: String]) async {
        let launchURL = bottle.resolvedProgramURL(for: url)
        let isSteam = Steam.isSteamClient(launchURL)
        let isEpic = Epic.isEpicClient(launchURL)
        let isMSI = launchURL.pathExtension.lowercased() == "msi"

        if isSteam, Steam.isSteamRunning() {
            await showSteamAlreadyRunningAlert()
            return
        }

        if isEpic, Epic.isEpicRunning(in: bottle) {
            await showEpicAlreadyRunningAlert()
            return
        }

        do {
            if isSteam || isEpic {
                let client = isSteam ? "Steam" : "Epic Games"
                await bottle.beginLaunching(
                    url,
                    status: String(format: String(localized: "launch.preparingProgram"), client),
                    progress: 0.12
                )
                if isSteam {
                    try await Steam.reapSteamProcesses(in: bottle)
                } else {
                    try await Epic.reapEpicProcesses(in: bottle)
                }
                await bottle.updateLaunchingStatus(
                    String(format: String(localized: "launch.startingProgram"), client),
                    progress: 0.25
                )
            } else {
                let displayName = launchURL.deletingPathExtension().lastPathComponent
                let formatKey = isMSI ? "menu.platformInstalling" : "launch.startingProgram"
                let status = String(format: NSLocalizedString(formatKey, comment: ""), displayName)
                await bottle.beginLaunching(url, status: status, progress: 0.12)
            }

            if GogGalaxy.isGalaxyClient(url) && !GogGalaxy.isGalaxyRunning(in: bottle) {
                GogGalaxy.clearStaleLocks(in: bottle)
            }

            try await Wine.runProgram(
                at: launchURL,
                bottle: bottle,
                environment: environment,
                waitForExit: isMSI
            )

            if isMSI || launchURL != url {
                await MainActor.run {
                    bottle.refreshProgramLibrary()
                }
            }

            if !isMSI {
                await waitForLaunchWindow(isSteam: isSteam, isEpic: isEpic)
            }

            await bottle.endLaunching(url)
            await WineProcesses.refreshRunningPrograms(in: [bottle])
        } catch {
            if isMSI {
                await MainActor.run {
                    bottle.refreshProgramLibrary()
                }
            }
            await bottle.endLaunching(url)
            if !isMSI || !(error is CancellationError) {
                await showRunError(message: error.localizedDescription)
            }
        }
    }

    private nonisolated func waitForLaunchWindow(isSteam: Bool, isEpic: Bool) async {
        let report: @Sendable (Double, String?) async -> Void = { [bottle] progress, status in
            if let status {
                await bottle.updateLaunchingStatus(status, progress: progress)
            } else {
                await bottle.updateLaunchingProgress(progress)
            }
        }
        if isSteam {
            await Steam.waitForWindowAfterLaunch(in: bottle, onProgress: report)
        } else if isEpic {
            await Epic.waitForWindowAfterLaunch(in: bottle, onProgress: report)
        } else {
            for _ in 0..<12 {
                guard !Task.isCancelled else { break }
                if Steam.hasVisibleBottleWindow(in: bottle) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    @MainActor
    private func showRunError(message: String) {
        presentAlert(
            style: .critical,
            message: String(localized: "alert.message"),
            info: "\(String(localized: "alert.info")) \(url.lastPathComponent): \(message)"
        )
    }

    @MainActor
    private func showSteamAlreadyRunningAlert() {
        presentAlert(
            style: .warning,
            message: String(format: String(localized: "alert.alreadyRunning"), "Steam"),
            info: String(localized: "alert.steamRunning.info")
        )
    }

    @MainActor
    private func showEpicAlreadyRunningAlert() {
        presentAlert(
            style: .warning,
            message: String(format: String(localized: "alert.alreadyRunning"), "Epic Games Launcher"),
            info: String(localized: "alert.epicRunning.info")
        )
    }

    @MainActor
    private func presentAlert(style: NSAlert.Style, message: String, info: String) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: String(localized: "button.ok"))
        alert.runModal()
    }
}
