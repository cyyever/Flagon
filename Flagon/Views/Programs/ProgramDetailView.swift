// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import SwiftUI

struct ProgramMenuView: View {
    let program: Program
    @Binding var path: NavigationPath
    var pinName: String? = nil

    var body: some View {
        Button {
            path.append(program)
        } label: {
            Label("program.config", systemImage: "gearshape")
        }

        if program.pinned {
            Button {
                program.pinned = false
            } label: {
                Label("button.unpin", systemImage: "pin.slash")
            }
        } else {
            Button {
                program.pin(name: pinName)
            } label: {
                Label("button.pin", systemImage: "pin")
            }
        }
    }
}

struct ProgramView: View {
    let program: Program
    @ObservedObject var bottle: Bottle
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("configSectionExpanded") private var configSectionExpanded = true
    @PropertyState private var icon: NSImage?

    private var isLaunching: Bool {
        bottle.isLaunching(program.url)
    }

    private var isRunning: Bool {
        !isLaunching && bottle.isRunning(program.url)
    }

    var body: some View {
        Form {
            Section("program.config", isExpanded: $configSectionExpanded) {
                Picker(selection: $bottle[localeFor: program.url]) {
                    ForEach(ProgramLocale.allCases) { choice in
                        Text(verbatim: choice.displayName).tag(choice)
                    }
                } label: {
                    Label("locale.title", systemImage: "globe")
                }
                .pickerStyle(.menu)
                .listRowBackground(FlagonTheme.cardFill(for: colorScheme))
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .navigationTitle(program.name)
        .background(FlagonCanvasBackground())
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            if let icon {
                ToolbarItem(placement: .navigation) {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 24, height: 24)
                }
            }

            ToolbarItem(placement: .primaryAction) {
                if isLaunching {
                    HStack(spacing: 6) {
                        WineDropletIndicator(size: 18)
                        Text("\(Int((bottle.launchingProgress * 100).rounded()))%")
                            .font(FlagonTheme.captionFont(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                } else if isRunning {
                    Button(role: .destructive) {
                        Wine.killBottle(bottle: bottle)
                        bottle.updateRunningPrograms([])
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                } else {
                    Button {
                        program.run()
                    } label: {
                        Label("button.run", systemImage: "play.fill")
                    }
                }
            }
        }
        .task(id: program.url) {
            icon = await program.loadIcon()
        }
    }
}

extension Program {
    func loadIcon() async -> NSImage? {
        let image = await Task.detached(priority: .utility) { [url] () -> CGImage? in
            guard let file = try? PEFile(url: url),
                let icon = file.bestIcon(), icon.isValid,
                icon.size.width > 0, icon.size.height > 0
            else { return nil }
            return icon.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }.value
        guard !Task.isCancelled, let image else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
