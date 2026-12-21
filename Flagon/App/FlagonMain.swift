// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import SwiftUI

@main
struct FlagonApp: App {
    @PropertyState private var showSetup: Bool = false
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.openURL) var openURL

    var body: some Scene {
        WindowGroup("Flagon") {
            ContentView(showSetup: $showSetup)
                .font(FlagonTheme.titleFont(size: 13, weight: .regular))
                .frame(minWidth: 520, minHeight: 380)
                .tint(FlagonTheme.goldAccent)
                .environmentObject(BottleVM.shared)
                .onAppear {
                    NSWindow.allowsAutomaticWindowTabbing = false
                    Task.detached(priority: .utility) {
                        Self.pruneOldLogs()
                    }
                }
        }
        .defaultSize(width: 740, height: 500)
        .handlesExternalEvents(matching: ["{same path of URL?}"])
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Flagon") {
                    Self.showAboutPanel()
                }
            }
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .importExport) {
                Button("open.logs") {
                    Self.openLogsFolder()
                }
                .keyboardShortcut("L", modifiers: [.command])

                Button("Stop All Apps") {
                    Self.killBottles()
                }
                .keyboardShortcut("K", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Button("help.github") {
                    if let url = URL(string: "https://github.com/cyyever/Flagon") {
                        openURL(url)
                    }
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
            string: "\"Don't leave your golden flagon staring at the moon with nothing inside.\"\n— Li Bai (trans. Arthur Cooper)",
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

    static func openLogsFolder() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: Wine.logsFolder.path)
    }

    nonisolated static func pruneOldLogs() {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: Wine.logsFolder,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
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
