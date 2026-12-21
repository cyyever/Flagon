// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import Foundation
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let termination = AppTerminationRequest()

    func application(_: NSApplication, open urls: [URL]) {
        if NSWindow.allowsAutomaticWindowTabbing, let url = urls.first {
            NSWorkspace.shared.open(url)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let shouldDefer = termination.request(
            stopEnabled: UserDefaults.standard.bool(forKey: "killOnTerminate"),
            stop: {
                try await FlagonApp.stopBottlesForTermination()
            },
            reply: { result in
                switch result {
                case .success:
                    sender.reply(toApplicationShouldTerminate: true)
                case .failure(let error):
                    sender.reply(toApplicationShouldTerminate: false)
                    sender.presentError(error)
                }
            }
        )
        return shouldDefer ? .terminateLater : .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }
}

@MainActor
final class AppTerminationRequest {
    private var pending: Task<Void, Never>?

    func request(
        stopEnabled: Bool,
        stop: @escaping @MainActor () async throws -> Void,
        reply: @escaping @MainActor (Result<Void, Error>) -> Void
    ) -> Bool {
        if pending != nil {
            return true
        }
        guard stopEnabled else {
            return false
        }

        pending = Task { @MainActor in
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
