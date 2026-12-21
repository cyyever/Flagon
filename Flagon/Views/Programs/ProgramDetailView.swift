// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import SwiftUI

struct ProgramMenuView: View {
    @ObservedObject var program: Program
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
    @ObservedObject var program: Program
    @ObservedObject var bottle: Bottle

    @AppStorage("configSectionExpanded") private var configSectionExpanded = true
    @PropertyState private var icon: NSImage?

    private var isLaunching: Bool {
        bottle.isLaunching(program.url)
    }

    private var isRunning: Bool {
        bottle.isRunning(program.url)
    }

    var body: some View {
        Form {
            Section("program.config", isExpanded: $configSectionExpanded) {
                Picker("locale.title", selection: $program.settings.locale) {
                    ForEach(Locales.allCases, id: \.self) { locale in
                        Text(locale.pretty()).tag(locale)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .navigationTitle(program.name)
        .background(FlagonCanvasBackground())
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Group {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "app.dashed")
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 24, height: 24)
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
            let peFile = program.peFile
            let cgImage = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let image = peFile?.bestIcon(),
                      image.isValid,
                      image.size.width > 0,
                      image.size.height > 0
                else {
                    return nil
                }
                return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }.value
            if !Task.isCancelled {
                icon = cgImage.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            }
        }
    }
}
