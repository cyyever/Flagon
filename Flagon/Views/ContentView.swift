//
//  ContentView.swift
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

import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var bottleVM: BottleVM
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Binding var showSetup: Bool

    @PropertyState private var path = NavigationPath()
    @PropertyState private var pendingInstall: PendingBottleInstall?
    @PropertyState private var installError: String?
    @PropertyState private var addCardHovered: Bool = false

    private struct PendingBottleInstall: Equatable {
        let title: String
        let symbol: String
        var status: String
        var progress: Double?
        let startedAt: Date
    }

    private var programLoading: Bool {
        pendingInstall != nil
    }

    private let gridLayout = [GridItem(.adaptive(minimum: 148, maximum: 168), spacing: 16)]

    private var gold: Color { FlagonTheme.gold(for: colorScheme) }

    private var availableBottles: [Bottle] {
        bottleVM.bottles.filter(\.isAvailable)
    }

    private var standaloneBottles: [Bottle] {
        availableBottles.filter { $0.pinnedPrograms.count == 1 }
    }

    private var groupedBottles: [Bottle] {
        availableBottles.filter { $0.pinnedPrograms.count > 1 }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                FlagonCanvasBackground()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 16) {
                            ForEach(standaloneBottles) { bottle in
                                StandaloneAppCard(bottle: bottle, path: $path)
                                    .id(ObjectIdentifier(bottle))
                            }
                            if let pending = pendingInstall {
                                PendingInstallCard(
                                    title: pending.title,
                                    symbol: pending.symbol,
                                    status: pending.status,
                                    progress: pending.progress,
                                    startedAt: pending.startedAt
                                )
                                .transition(.scale(scale: 0.96).combined(with: .opacity))
                            }
                            addProgramCard
                        }
                        .animation(.flagonDefault, value: pendingInstall?.title)

                        ForEach(groupedBottles) { bottle in
                            SharedAppGroupView(bottle: bottle, gridLayout: gridLayout, path: $path)
                                .id(ObjectIdentifier(bottle))
                        }

                        if availableBottles.contains(where: { !$0.installedPrograms.isEmpty }) {
                            Text("library.installedPlatforms")
                                .font(FlagonTheme.titleFont(size: 12, weight: .medium))
                                .foregroundStyle(gold)
                            LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 16) {
                                ForEach(availableBottles) { bottle in
                                    InstalledPlatformCards(bottle: bottle, path: $path)
                                }
                            }
                        }
                    }
                    .padding(24)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Text(verbatim: "莫使金樽空对月")
                        .font(FlagonTheme.sealFont(size: 24))
                        .tracking(8)
                        .foregroundStyle(FlagonTheme.colophon(for: colorScheme))
                        .padding(.bottom, 14)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle("")
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    if FlagonTheme.language.hasPrefix("zh") {
                        Text(verbatim: "金樽")
                            .font(FlagonTheme.sealFont(size: 21))
                            .tracking(4)
                            .foregroundStyle(gold)
                            .padding(.leading, 4)
                    } else {
                        Text(verbatim: "Flagon")
                            .font(FlagonTheme.titleFont(size: 17))
                            .tracking(3.6)
                            .foregroundStyle(gold)
                            .padding(.leading, 4)
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(.hidden, for: .windowToolbar)
            .navigationDestination(for: Program.self) { program in
                ProgramView(program: program, bottle: program.bottle)
            }
        }
        .alert(
            "menu.platformInstallFailed",
            isPresented: Binding(get: { installError != nil }, set: { if !$0 { installError = nil } })
        ) {
            Button(role: .cancel) {
                installError = nil
            } label: {
                Text(verbatim: "OK")
            }
        } message: {
            if let installError { Text(installError) }
        }
        .sheet(isPresented: $showSetup) {
            SetupView(showSetup: $showSetup)
        }
        .handlesExternalEvents(preferring: [], allowing: ["*"])
        .onOpenURL { url in
            openExternalFile(url)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { bottleVM.loadBottles() }
        }
        .task {
            bottleVM.loadBottles()
            if !WineRuntime.isAvailable || !Rosetta2.isRosettaInstalled {
                showSetup = true
            }
        }
        .task(id: scenePhase == .active ? bottleVM.bottles.map(ObjectIdentifier.init) : []) {
            guard scenePhase == .active, !bottleVM.bottles.isEmpty else { return }
            while !Task.isCancelled {
                await WineProcesses.refreshRunningPrograms(in: bottleVM.bottles)
                try? await Task.sleep(for: .seconds(2.5))
            }
        }
    }

}

private extension ContentView {
    private var addProgramCard: some View {
        Menu {
            Section("menu.installPlatform") {
                ForEach(GamingPlatform.all) { platform in
                    Button {
                        install(platform)
                    } label: {
                        Label {
                            Text(verbatim: platform.name)
                        } icon: {
                            Image(systemName: platform.symbol)
                        }
                    }
                    .accessibilityIdentifier("install." + platform.name)
                }
            }
            Divider()
            Button {
                runFileFromPanel()
            } label: {
                Label("menu.chooseFile", systemImage: "folder")
            }
            .accessibilityIdentifier("bottle.chooseFile")
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(addCardHovered ? gold : .secondary)
                Text("button.addProgram")
                    .font(FlagonTheme.titleFont(size: 13.5, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(addCardHovered ? .primary : .secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        addCardHovered
                            ? gold.opacity(colorScheme == .dark ? 0.08 : 0.07)
                            : FlagonTheme.trayFill(for: colorScheme).opacity(0.55)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        addCardHovered ? gold.opacity(0.65) : FlagonTheme.trayBorder(for: colorScheme),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering in
            addCardHovered = hovering
        }
        .animation(.easeOut(duration: 0.15), value: addCardHovered)
        .accessibilityLabel("button.addProgram")
        .accessibilityIdentifier("bottle.installRun")
        .disabled(programLoading)
    }

    private func install(_ platform: GamingPlatform) {
        pendingInstall = PendingBottleInstall(
            title: platform.name,
            symbol: platform.symbol,
            status: String(format: NSLocalizedString("menu.platformInstalling", comment: ""), platform.name),
            progress: nil,
            startedAt: .now
        )
        Task(priority: .userInitiated) {
            do {
                let bottle = try await bottleVM.bottleForPlatform(platform)
                try await GamingPlatformInstaller.install(platform, in: bottle) { status, fraction in
                    Task { @MainActor in
                        pendingInstall?.status = status
                        pendingInstall?.progress = fraction
                    }
                }
                bottleVM.loadBottles()
            } catch {
                installError = error.localizedDescription
            }
            pendingInstall = nil
        }
    }

    private func runFileFromPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [
            UTType.exe,
            UTType(exportedAs: "com.microsoft.msi-installer"),
        ]
        panel.begin { result in
            guard result == .OK, let url = panel.urls.first else { return }
            openExternalFile(url)
        }
    }

    private func openExternalFile(_ url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        pendingInstall = PendingBottleInstall(
            title: name,
            symbol: "app.dashed",
            status: String(localized: "launch.startingShort"),
            progress: nil,
            startedAt: .now
        )
        Task(priority: .userInitiated) {
            do {
                let bottle = try await bottleVM.bottleForExternalFile(url)
                let program = Program(url: url, bottle: bottle)
                if !program.pinned { program.pinned = true }
                pendingInstall = nil
                await program.launch()
                bottleVM.loadBottles()
            } catch {
                installError = error.localizedDescription
                pendingInstall = nil
            }
        }
    }

}

private struct InstalledPlatformCards: View {
    @ObservedObject var bottle: Bottle
    @Binding var path: NavigationPath

    var body: some View {
        ForEach(bottle.installedPrograms) { entry in
            PinView(
                bottle: bottle, programURL: entry.url,
                pin: PinnedProgram(name: entry.platform.name, url: entry.url), path: $path
            )
            .accessibilityIdentifier("installed." + entry.platform.id)
        }
    }
}

private struct PendingInstallCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @PropertyState private var pulse = false

    let title: String
    let symbol: String
    let status: String
    let progress: Double?
    let startedAt: Date

    private var gold: Color { FlagonTheme.gold(for: colorScheme) }

    var body: some View {
        VStack(alignment: .center, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(gold.opacity(0.85))
                .frame(width: 56, height: 56)
                .opacity(0.76)

            VStack(alignment: .center, spacing: 2) {
                Text(title)
                    .font(FlagonTheme.titleFont(size: 15, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(status)
                    .font(FlagonTheme.captionFont(size: 11.5))
                    .foregroundStyle(gold)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132, alignment: .center)
        .overlay(alignment: .topTrailing) {
            if let progress {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(FlagonTheme.titleFont(size: 10).monospacedDigit())
                    .foregroundStyle(gold)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(FlagonTheme.cardFill(for: colorScheme).opacity(0.82))
                    )
                    .padding(.top, 8)
                    .padding(.trailing, 9)
            }
        }
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(FlagonTheme.cardFill(for: colorScheme))
                WinePourOverlay(
                    progress: progress,
                    colorScheme: colorScheme,
                    mode: .cardBackground,
                    syncedStartDate: startedAt
                )
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        )
        .overlay {
            WinePourOverlay(
                progress: progress,
                colorScheme: colorScheme,
                mode: .cardForeground,
                syncedStartDate: startedAt
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(gold.opacity(pulse ? 0.45 : 0.95), lineWidth: 1.45)
        )
        .shadow(
            color: gold.opacity(colorScheme == .dark ? (pulse ? 0.22 : 0.42) : (pulse ? 0.14 : 0.28)),
            radius: pulse ? 8 : 14,
            y: 3
        )
        .onAppear {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

private struct StandaloneAppCard: View {
    @ObservedObject var bottle: Bottle
    @Binding var path: NavigationPath

    var body: some View {
        if let pinnedProgram = bottle.pinnedPrograms.first {
            PinView(
                bottle: bottle,
                programURL: pinnedProgram.url,
                pin: pinnedProgram.pin,
                path: $path
            )
            .id(pinnedProgram.id)
        }
    }
}

private struct SharedAppGroupView: View {
    @ObservedObject var bottle: Bottle
    @Environment(\.colorScheme) private var colorScheme
    let gridLayout: [GridItem]
    @Binding var path: NavigationPath

    private var groupTitle: String {
        bottle.pinnedPrograms.first?.pin.name ?? bottle.settings.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(groupTitle, systemImage: "link")
                .font(FlagonTheme.titleFont(size: 12, weight: .medium))
                .foregroundStyle(FlagonTheme.gold(for: colorScheme).opacity(0.85))

            LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 14) {
                ForEach(bottle.pinnedPrograms, id: \.id) { pinnedProgram in
                    PinView(
                        bottle: bottle,
                        programURL: pinnedProgram.url,
                        pin: pinnedProgram.pin,
                        path: $path
                    )
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(FlagonTheme.trayFill(for: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(FlagonTheme.trayBorder(for: colorScheme), lineWidth: 0.75)
        )
    }
}
