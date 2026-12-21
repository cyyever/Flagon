// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import SwiftUI

@main
struct FlagonApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Flagon", id: "library") {
            ContentView()
                .environmentObject(BottleVM.shared)
                .font(FlagonTheme.titleFont(size: 13, weight: .regular))
                .tint(FlagonTheme.goldAccent)
                .frame(minWidth: 520, minHeight: 380)
        }
        .handlesExternalEvents(matching: ["*"])
        .defaultSize(width: 740, height: 500)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Flagon", action: Self.showAboutPanel)
            }
            CommandGroup(after: .importExport) {
                Button("open.logs") {
                    do {
                        try FileManager.default.createDirectory(at: Wine.logsFolder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(Wine.logsFolder)
                    } catch {
                        NSApp.presentError(error)
                    }
                }
                .keyboardShortcut("l")
                Button("Stop All Apps", action: Self.killBottles)
                    .keyboardShortcut("k", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                if let project = URL(string: "https://github.com/cyyever/Flagon") {
                    Link("help.github", destination: project)
                }
            }
        }

        Settings {
            SettingsView()
                .font(FlagonTheme.titleFont(size: 13, weight: .regular))
        }
    }

    @MainActor
    static func showAboutPanel() {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center

        let credits = NSAttributedString(
            string: """
                "Don't leave your golden flagon staring at the moon with nothing inside."
                — Li Bai (trans. Arthur Cooper)
                """,
            attributes: [
                .font: FlagonTheme.captionNSFont(size: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraphStyle,
            ]
        )

        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "Flagon",
            .credits: credits,
        ]
        if let buildSHA = Bundle.main.infoDictionary?["FlagonBuildSHA"] as? String, !buildSHA.isEmpty {
            options[.version] = buildSHA
        }

        NSApplication.shared.orderFrontStandardAboutPanel(options: options)
    }

    @MainActor
    static func killBottles() {
        for bottle in BottleVM.shared.bottles {
            Wine.killBottle(bottle: bottle)
        }
    }

    @MainActor
    static func stopBottlesForTermination() async throws {
        let prefixes = BottleVM.shared.bottles.map(\.url)
        Wine.beginTermination()
        do {
            try await Wine.stopBottles(at: prefixes)
        } catch {
            Wine.cancelTermination()
            throw error
        }
    }

    nonisolated static func pruneOldLogs() {
        let fileManager = FileManager.default
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: Wine.logsFolder,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return
        }

        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 60 * 60)
        for url in entries where url.pathExtension == "log" {
            guard let createdAt = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate,
                createdAt < cutoff
            else {
                continue
            }
            try? fileManager.removeItem(at: url)
        }
    }
}
