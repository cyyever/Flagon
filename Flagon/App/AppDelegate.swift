//
//  AppDelegate.swift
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

import Foundation
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate {
    @AppStorage("hasShownMoveToApplicationsAlert") private var hasShownMoveToApplicationsAlert = false

    func application(_: NSApplication, open urls: [URL]) {
        // Test if automatic window tabbing is enabled
        // as it is disabled when ContentView appears
        if NSWindow.allowsAutomaticWindowTabbing, let url = urls.first {
            // Reopen the file after Flagon has been opened
            // so that the `onOpenURL` handler is actually called
            NSWorkspace.shared.open(url)
        }
    }

    func applicationDidFinishLaunching(_: Notification) {
        if !hasShownMoveToApplicationsAlert && !Self.insideAppsFolder {
            DispatchQueue.main.asyncAfter(deadline: .now()) {
                NSApp.activate(ignoringOtherApps: true)
                self.showAlertOnFirstLaunch()
                self.hasShownMoveToApplicationsAlert = true
            }
        }
    }

    private let termination = AppTerminationRequest()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        termination.request(
            stopEnabled: UserDefaults.standard.bool(forKey: "killOnTerminate"),
            stop: { try await FlagonApp.stopBottlesForTermination() },
            reply: { result in
                switch result {
                case .success:
                    sender.reply(toApplicationShouldTerminate: true)
                case .failure(let error):
                    sender.reply(toApplicationShouldTerminate: false)
                    sender.presentError(error)
                }
            }
        ) ? .terminateLater : .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        return true
    }

    private static var appUrl: URL? {
        Bundle.main.resourceURL?.deletingLastPathComponent().deletingLastPathComponent()
    }

    private static let expectedUrl = URL(fileURLWithPath: "/Applications/Flagon.app")

    private static var insideAppsFolder: Bool {
        appUrl?.path.contains(expectedUrl.path) ?? false
    }

    @MainActor
    private func showAlertOnFirstLaunch() {
        let alert = NSAlert()
        alert.messageText = String(localized: "showAlertOnFirstLaunch.messageText")
        alert.informativeText = String(localized: "showAlertOnFirstLaunch.informativeText")
        alert.addButton(withTitle: String(localized: "showAlertOnFirstLaunch.button.moveToApplications"))
        alert.addButton(withTitle: String(localized: "showAlertOnFirstLaunch.button.dontMove"))

        let response = alert.runModal()

        if response == .alertFirstButtonReturn {
            let appURL = Bundle.main.bundleURL

            do {
                _ = try FileManager.default.replaceItemAt(Self.expectedUrl, withItemAt: appURL)
                NSWorkspace.shared.open(Self.expectedUrl)
            } catch {
                print("Failed to move the app: \(error)")
            }
        }
    }
}

/// Keeps the application alive until its requested cleanup has completed.
@MainActor
final class AppTerminationRequest {
    private var pending: Task<Void, Never>?

    /// Returns true while an asynchronous termination reply is pending.
    func request(
        stopEnabled: Bool,
        stop: @escaping @MainActor () async throws -> Void,
        reply: @escaping @MainActor (Result<Void, Error>) -> Void
    ) -> Bool {
        if pending != nil { return true }
        guard stopEnabled else { return false }
        pending = Task {
            let result: Result<Void, Error>
            do {
                try await stop()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            pending = nil
            reply(result)
        }
        return true
    }
}
