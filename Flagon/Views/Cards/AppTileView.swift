// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PinView: View {
    @ObservedObject var bottle: Bottle
    private let program: Program
    let pin: PinnedProgram
    @Binding var path: NavigationPath

    @Environment(\.colorScheme) private var colorScheme

    private var name: String { pin.name }

    @PropertyState private var icon: NSImage?
    @PropertyState private var isHovered = false
    @PropertyState private var isDropTargeted = false
    @PropertyState private var showingRenameSheet = false
    @PropertyState private var pourStartDate: Date = .now

    init(bottle: Bottle, programURL: URL, pin: PinnedProgram, path: Binding<NavigationPath>) {
        self.bottle = bottle
        self.program = Program(url: programURL, bottle: bottle)
        self.pin = pin
        self._path = path
    }

    private var isLaunching: Bool {
        bottle.isLaunching(program.url)
    }

    private var isRunning: Bool {
        !isLaunching && bottle.isRunning(program.url)
    }

    private var titleStack: some View {
        VStack(spacing: 10) {
            iconView
            VStack(spacing: 2) {
                Text(name)
                    .font(FlagonTheme.titleFont(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isLaunching, let status = bottle.launchingStatus, !status.isEmpty {
                    Text(status)
                        .font(FlagonTheme.captionFont(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cardSurface: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return ZStack(alignment: .topTrailing) {
            cardBackground(shape: cardShape)
            titleStack

            if isLaunching {
                WinePourOverlay(
                    progress: bottle.launchingProgress,
                    colorScheme: colorScheme,
                    mode: .cardForeground,
                    syncedStartDate: pourStartDate
                )
                .clipShape(cardShape)
            }

            statusBadge
                .padding(10)
        }
        .frame(height: 132)
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(borderStyle, lineWidth: isDropTargeted ? 2 : 1)
        )
        .overlay {
            if isDropTargeted {
                cardShape
                    .fill(FlagonTheme.cardFill(for: colorScheme).opacity(0.92))
                    .overlay {
                        Label("Run with \(name)", systemImage: "arrow.down.doc")
                            .font(FlagonTheme.titleFont(size: 11))
                            .foregroundStyle(FlagonTheme.gold(for: colorScheme))
                            .padding(.horizontal, 10)
                    }
            }
        }
        .scaleEffect(isHovered && !isLaunching ? 1.015 : 1.0)
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .contentShape(cardShape)
    }

    var body: some View {
        cardSurface
            .onTapGesture(perform: launchIfIdle)
            .onHover { isHovered = $0 }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
            .contextMenu { tileContextMenu }
            .sheet(isPresented: $showingRenameSheet) {
                RenameSheet(currentName: name, onSave: program.renamePin)
            }
            .onChange(of: isLaunching) { _, launching in
                if launching { pourStartDate = .now }
            }
            .task(id: program.url) { icon = await program.loadIcon() }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("pin." + (pin.url?.lastPathComponent ?? pin.name))
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { launchIfIdle() }
            .accessibilityAction(named: Text("button.rename")) {
                if program.pinned { showingRenameSheet = true }
            }
            .accessibilityAction(named: Text("button.showInFinder")) {
                NSWorkspace.shared.activateFileViewerSelecting([program.url])
            }
    }

    @ViewBuilder
    private func cardBackground(shape: RoundedRectangle) -> some View {
        ZStack {
            shape.fill(FlagonTheme.cardFill(for: colorScheme))
            if isRunning {
                shape.fill(FlagonTheme.runningCardFill(for: colorScheme))
            }

            if isLaunching {
                WinePourOverlay(
                    progress: bottle.launchingProgress,
                    colorScheme: colorScheme,
                    mode: .cardBackground,
                    syncedStartDate: pourStartDate
                )
            }
        }
    }

    private var iconView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isRunning ? FlagonTheme.runningIconFill(for: colorScheme) : Color.clear)

            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                Image(systemName: "app.dashed")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 34, height: 34)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 56)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if isLaunching {
            Text("\(Int((bottle.launchingProgress * 100).rounded()))%")
                .font(FlagonTheme.captionFont(size: 11))
                .monospacedDigit()
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(FlagonTheme.statusFill(for: colorScheme))
                )
                .overlay(
                    Capsule().strokeBorder(FlagonTheme.goldAccent.opacity(0.45), lineWidth: 0.75)
                )
        } else if isRunning {
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
        }
    }

    private var borderStyle: AnyShapeStyle {
        if isDropTargeted {
            AnyShapeStyle(FlagonTheme.goldAccent)
        } else if isHovered {
            AnyShapeStyle(FlagonTheme.gold(for: colorScheme).opacity(0.45))
        } else {
            AnyShapeStyle(FlagonTheme.cardBorder(for: colorScheme))
        }
    }

    @ViewBuilder
    private var tileContextMenu: some View {
        if isRunning {
            Button(role: .destructive) {
                Wine.killBottle(bottle: bottle)
                bottle.updateRunningPrograms([])
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            Divider()
        }

        ProgramMenuView(program: program, path: $path, pinName: name)

        Divider()

        Button {
            chooseAndRunCompanionFile()
        } label: {
            Label("Run File with \(name)…", systemImage: "play.rectangle")
        }

        if program.pinned {
            Button {
                showingRenameSheet = true
            } label: {
                Label("button.rename", systemImage: "pencil")
            }
        }

        Button {
            NSWorkspace.shared.activateFileViewerSelecting([program.url])
        } label: {
            Label("button.showInFinder", systemImage: "folder")
        }
    }

    private func launchIfIdle() {
        guard !isLaunching, !isRunning else { return }
        program.run()
    }

    private func chooseAndRunCompanionFile() {
        let drive = bottle.url.appending(path: "drive_c", directoryHint: .isDirectory)
        ProgramFile.choose(in: drive) { file in
            file.prepare(in: bottle).run()
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let sources = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        for source in sources {
            _ = source.loadObject(ofClass: URL.self) { url, _ in
                guard let url, let file = ProgramFile(url) else { return }
                Task { @MainActor in
                    file.prepare(in: bottle).run()
                }
            }
        }
        return !sources.isEmpty
    }
}
