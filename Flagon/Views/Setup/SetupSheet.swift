// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import OSLog
import SwiftUI

struct SetupView: View {
    @Binding var showSetup: Bool
    @Environment(\.colorScheme) private var colorScheme

    @PropertyState private var wineInstalled: Bool = WineRuntime.isAvailable
    @PropertyState private var rosettaInstalled: Bool = Rosetta2.isRosettaInstalled
    @PropertyState private var phase: Phase = .check

    private enum Phase {
        case check
        case installing
        case succeeded
        case failed
    }

    var body: some View {
        Group {
            if !wineInstalled {
                missingRuntimeView
            } else {
                rosettaSetupView
            }
        }
        .padding(24)
        .frame(width: 420, height: 270)
        .background(FlagonCanvasBackground())
        .font(FlagonTheme.titleFont(size: 13, weight: .regular))
        .tint(FlagonTheme.goldAccent)
        .interactiveDismissDisabled()
    }

    private var missingRuntimeView: some View {
        VStack(spacing: 12) {
            Spacer()

            Text("setup.wineMissing.title")
                .font(FlagonTheme.titleFont(size: 22))
                .multilineTextAlignment(.center)

            Text("setup.wineMissing.detail")
                .font(FlagonTheme.captionFont())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Spacer()

            HStack(spacing: 12) {
                Button("setup.quit") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut(.cancelAction)

                Button("setup.retry") {
                    wineInstalled = WineRuntime.isAvailable
                    rosettaInstalled = Rosetta2.isRosettaInstalled
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .onAppear {
            Logger.wineKit.error("Incomplete runtime; repair: cmake --build build/cmake --target all-stack")
        }
    }

    private var rosettaSetupView: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)

            Text("setup.title")
                .font(FlagonTheme.titleFont(size: 20))

            Text("setup.subtitle")
                .font(FlagonTheme.captionFont())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Spacer()

            switch phase {
            case .check:
                rosettaCheckSection
            case .installing:
                rosettaInstallingSection
            case .succeeded:
                rosettaSucceededSection
            case .failed:
                rosettaFailedSection
            }
        }
    }

    private var rosettaCheckSection: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(rosettaInstalled ? Color.green : Color.red)
                    .frame(width: 8, height: 8)

                Text(
                    String(
                        format: String(
                            localized: rosettaInstalled ? "setup.install.installed" : "setup.install.notInstalled"
                        ),
                        "Rosetta"
                    )
                )
            }

            HStack(spacing: 12) {
                if !rosettaInstalled {
                    Button("setup.quit") {
                        NSApplication.shared.terminate(nil)
                    }
                    .keyboardShortcut(.cancelAction)
                }

                Button(rosettaInstalled ? "setup.done" : "setup.next") {
                    if rosettaInstalled {
                        showSetup = false
                    } else {
                        startRosettaInstall()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var rosettaInstallingSection: some View {
        VStack(spacing: 8) {
            Text("setup.rosetta")
                .font(FlagonTheme.titleFont(size: 14))

            Text("setup.rosetta.subtitle")
                .font(FlagonTheme.captionFont())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            ProgressView()
                .controlSize(.small)
                .padding(.top, 4)
        }
    }

    private var rosettaSucceededSection: some View {
        Image(systemName: "checkmark.circle")
            .resizable()
            .scaledToFit()
            .frame(width: 36, height: 36)
            .foregroundStyle(FlagonTheme.gold(for: colorScheme))
            .task {
                try? await Task.sleep(for: .seconds(1))
                showSetup = false
            }
    }

    private var rosettaFailedSection: some View {
        VStack(spacing: 10) {
            Image(systemName: "xmark.circle")
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .foregroundStyle(.red)

            Text("setup.rosetta.fail")
                .font(FlagonTheme.captionFont())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                Button("setup.quit") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut(.cancelAction)

                Button("setup.retry") {
                    startRosettaInstall()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func startRosettaInstall() {
        phase = .installing
        Task {
            let installed = (try? await Rosetta2.installRosetta()) ?? false
            rosettaInstalled = installed || Rosetta2.isRosettaInstalled
            phase = rosettaInstalled ? .succeeded : .failed
        }
    }
}
