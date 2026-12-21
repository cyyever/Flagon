// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import Foundation

extension Program {
    public func run() {
        Task.detached(priority: .userInitiated) {
            await self.launch()
        }
    }

    public func launch() async {
        await ProgramLaunchCoordinator.shared.run(
            bottle: bottle.url,
            program: url,
            steam: Steam.isSteamClient(url)
        ) {
            await self.performLaunch()
        }
    }

    private func performLaunch() async {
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
            if isSteam {
                await bottle.beginLaunching(
                    url,
                    status: String(localized: "launch.preparingSteam"),
                    progress: 0.12
                )
                try await Steam.reapSteamProcesses(in: bottle)
                await bottle.updateLaunchingStatus(
                    String(localized: "launch.startingSteam"),
                    progress: 0.25
                )
            } else if isEpic {
                await bottle.beginLaunching(
                    url,
                    status: String(localized: "launch.preparingEpic"),
                    progress: 0.12
                )
                try await Epic.reapEpicProcesses(in: bottle)
                await bottle.updateLaunchingStatus(
                    String(localized: "launch.startingEpic"),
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
                environment: generateEnvironment(),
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

    private func waitForLaunchWindow(isSteam: Bool, isEpic: Bool) async {
        if isSteam {
            await Steam.waitForWindowAfterLaunch(in: bottle) { progress, status in
                await MainActor.run {
                    if let status {
                        bottle.updateLaunchingStatus(status, progress: progress)
                    } else {
                        bottle.updateLaunchingProgress(progress)
                    }
                }
            }
        } else if isEpic {
            await Epic.waitForWindowAfterLaunch(in: bottle) { progress, status in
                await MainActor.run {
                    if let status {
                        bottle.updateLaunchingStatus(status, progress: progress)
                    } else {
                        bottle.updateLaunchingProgress(progress)
                    }
                }
            }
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
            message: String(localized: "alert.steamRunning.message"),
            info: String(localized: "alert.steamRunning.info")
        )
    }

    @MainActor
    private func showEpicAlreadyRunningAlert() {
        presentAlert(
            style: .warning,
            message: String(localized: "alert.epicRunning.message"),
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
