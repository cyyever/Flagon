// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var bottleVM: BottleVM
    @Binding var showSetup: Bool

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @PropertyState private var path = NavigationPath()
    @PropertyState private var pendingInstall: PendingInstall?
    @PropertyState private var errorAlertMessage: String?

    private static let gridColumns = [GridItem(.adaptive(minimum: 148, maximum: 168), spacing: 16)]
    private static let supportedExtensions: Set<String> = ["exe", "msi", "bat"]
    private static let transientInstallerTokens = ["setup", "install", "patch", "update", "unins"]

    private struct PendingInstall {
        let title: String
        let symbol: String
        var status: String
        var progress: Double?
        let startDate: Date = .now
    }

    private struct InstalledPlatformItem: Identifiable {
        let bottle: Bottle
        let entry: Bottle.InstalledPlatformEntry
        var id: String { "\(bottle.url.path)//\(entry.id)" }
    }

    private var availableBottles: [Bottle] {
        bottleVM.bottles.filter(\.isAvailable)
    }

    private var standaloneBottles: [Bottle] {
        availableBottles.filter { $0.pinnedPrograms.count == 1 }
    }

    private var groupedBottles: [Bottle] {
        availableBottles.filter { $0.pinnedPrograms.count > 1 }
    }

    private var installedPlatformItems: [InstalledPlatformItem] {
        availableBottles.flatMap { bottle in
            bottle.installedPrograms.map { InstalledPlatformItem(bottle: bottle, entry: $0) }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    LazyVGrid(columns: Self.gridColumns, spacing: 16) {
                        ForEach(standaloneBottles) { bottle in
                            if let first = bottle.pinnedPrograms.first {
                                PinView(
                                    bottle: bottle,
                                    programURL: first.url,
                                    pin: first.pin,
                                    path: $path
                                )
                                .id(first.id)
                            }
                        }

                        if let pendingInstall {
                            PendingInstallCard(
                                title: pendingInstall.title,
                                symbol: pendingInstall.symbol,
                                status: pendingInstall.status,
                                progress: pendingInstall.progress,
                                startDate: pendingInstall.startDate
                            )
                        }

                        addProgramCard
                    }

                    ForEach(groupedBottles) { bottle in
                        groupedBottleTray(for: bottle)
                    }

                    if !installedPlatformItems.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("library.installedPlatforms")
                                .font(FlagonTheme.titleFont(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)

                            LazyVGrid(columns: Self.gridColumns, spacing: 16) {
                                ForEach(installedPlatformItems) { item in
                                    PinView(
                                        bottle: item.bottle,
                                        programURL: item.entry.url,
                                        pin: PinnedProgram(name: item.entry.platform.name, url: item.entry.url),
                                        path: $path
                                    )
                                    .accessibilityIdentifier("installed." + item.entry.platform.id)
                                }
                            }
                        }
                    }
                }
                .padding(24)
            }
            .safeAreaInset(edge: .bottom) {
                Text(verbatim: "莫使金樽空对月")
                    .font(FlagonTheme.sealFont(size: 24))
                    .tracking(8)
                    .foregroundStyle(FlagonTheme.colophon(for: colorScheme))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .allowsHitTesting(false)
            }
            .background(FlagonCanvasBackground())
            .navigationTitle("")
            .toolbarBackground(.hidden, for: .windowToolbar)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    brandTitle
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .navigationDestination(for: Program.self) { program in
                ProgramView(program: program, bottle: program.bottle)
            }
        }
        .alert(
            "menu.platformInstallFailed",
            isPresented: Binding(
                get: { errorAlertMessage != nil },
                set: { if !$0 { errorAlertMessage = nil } }
            ),
            presenting: errorAlertMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .sheet(isPresented: $showSetup) {
            SetupView(showSetup: $showSetup)
        }
        .handlesExternalEvents(preferring: [], allowing: ["*"])
        .onOpenURL { url in
            openExternalFile(url)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                bottleVM.loadBottles()
            }
        }
        .task {
            bottleVM.loadBottles()
            if !WineRuntime.isAvailable || !Rosetta2.isRosettaInstalled {
                showSetup = true
            }
        }
        .task(id: scenePhase == .active ? bottleVM.bottles.map(ObjectIdentifier.init) : []) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await WineProcesses.refreshRunningPrograms(in: bottleVM.bottles)
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @ViewBuilder
    private var brandTitle: some View {
        if FlagonTheme.language.hasPrefix("zh") {
            Text(verbatim: "金樽")
                .font(FlagonTheme.sealFont(size: 21))
                .tracking(4)
                .foregroundStyle(FlagonTheme.gold(for: colorScheme))
                .padding(.leading, 4)
        } else {
            Text(verbatim: "Flagon")
                .font(FlagonTheme.titleFont(size: 17))
                .tracking(3.6)
                .foregroundStyle(FlagonTheme.gold(for: colorScheme))
                .padding(.leading, 4)
        }
    }

    private var addProgramCard: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        return Menu {
            Section("menu.installPlatform") {
                ForEach(GamingPlatform.all) { platform in
                    Button {
                        installPlatform(platform)
                    } label: {
                        Label(platform.name, systemImage: platform.symbol)
                    }
                    .accessibilityIdentifier("install." + platform.name)
                }
            }

            Divider()

            Button {
                chooseFile()
            } label: {
                Label("menu.chooseFile", systemImage: "folder")
            }
            .accessibilityIdentifier("bottle.chooseFile")
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.secondary)

                Text("button.addProgram")
                    .font(FlagonTheme.titleFont(size: 13.5, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132)
            .background(shape.fill(FlagonTheme.trayFill(for: colorScheme).opacity(0.55)))
            .overlay(
                shape.strokeBorder(
                    FlagonTheme.trayBorder(for: colorScheme),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
            )
            .contentShape(shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(pendingInstall != nil)
        .accessibilityLabel("button.addProgram")
        .accessibilityIdentifier("bottle.installRun")
    }

    private func groupedBottleTray(for bottle: Bottle) -> some View {
        let trayShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        return VStack(alignment: .leading, spacing: 12) {
            Text(bottle.settings.name)
                .font(FlagonTheme.titleFont(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: Self.gridColumns, spacing: 16) {
                ForEach(bottle.pinnedPrograms) { entry in
                    PinView(
                        bottle: bottle,
                        programURL: entry.url,
                        pin: entry.pin,
                        path: $path
                    )
                }
            }
        }
        .padding(16)
        .background(trayShape.fill(FlagonTheme.trayFill(for: colorScheme)))
        .overlay(trayShape.strokeBorder(FlagonTheme.trayBorder(for: colorScheme), lineWidth: 1))
    }

    private func installPlatform(_ platform: GamingPlatform) {
        guard pendingInstall == nil else { return }
        let initialStatus = String(
            format: NSLocalizedString("menu.platformInstalling", comment: ""),
            platform.name
        )
        pendingInstall = PendingInstall(
            title: platform.name,
            symbol: platform.symbol,
            status: initialStatus,
            progress: nil
        )

        Task {
            defer { pendingInstall = nil }
            do {
                let bottle = try await bottleVM.bottleForPlatform(platform)
                try await GamingPlatformInstaller.install(platform, in: bottle) { status, progress in
                    Task { @MainActor in
                        pendingInstall?.status = status
                        pendingInstall?.progress = progress
                    }
                }
                bottleVM.loadBottles()
            } catch is CancellationError {
                return
            } catch {
                errorAlertMessage = error.localizedDescription
            }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType.exe,
            UTType(exportedAs: "com.microsoft.msi-installer"),
        ]
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            openExternalFile(url)
        }
    }

    private func openExternalFile(_ fileURL: URL) {
        guard fileURL.isFileURL,
              Self.supportedExtensions.contains(fileURL.pathExtension.lowercased()),
              pendingInstall == nil
        else {
            return
        }

        let displayName = fileURL.deletingPathExtension().lastPathComponent
        let initialStatus = String(
            format: NSLocalizedString("launch.startingProgram", comment: ""),
            displayName
        )
        pendingInstall = PendingInstall(
            title: displayName,
            symbol: "app.dashed",
            status: initialStatus,
            progress: nil
        )

        Task {
            defer { pendingInstall = nil }
            do {
                let bottle = try await bottleVM.bottleForExternalFile(fileURL)
                let program = Program(url: fileURL, bottle: bottle)
                if Self.shouldAutoPin(fileURL) {
                    program.pin(name: displayName)
                }
                bottle.refreshProgramLibrary()
                pendingInstall = nil
                await program.launch()
                bottleVM.loadBottles()
            } catch is CancellationError {
                return
            } catch {
                errorAlertMessage = error.localizedDescription
            }
        }
    }

    private static func shouldAutoPin(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "exe" else { return false }
        let lower = url.lastPathComponent.lowercased()
        return !transientInstallerTokens.contains { lower.contains($0) }
    }
}

private struct PendingInstallCard: View {
    let title: String
    let symbol: String
    let status: String
    let progress: Double?
    let startDate: Date

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        ZStack(alignment: .topTrailing) {
            ZStack {
                cardShape.fill(FlagonTheme.cardFill(for: colorScheme))
                WinePourOverlay(
                    progress: progress,
                    colorScheme: colorScheme,
                    mode: .cardBackground,
                    syncedStartDate: startDate
                )
            }

            VStack(spacing: 10) {
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 34, height: 34)
                    .foregroundStyle(FlagonTheme.gold(for: colorScheme))
                    .frame(width: 56, height: 56)

                VStack(spacing: 2) {
                    Text(title)
                        .font(FlagonTheme.titleFont(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(status)
                        .font(FlagonTheme.captionFont(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            WinePourOverlay(
                progress: progress,
                colorScheme: colorScheme,
                mode: .cardForeground,
                syncedStartDate: startDate
            )
            .clipShape(cardShape)

            if let progress {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(FlagonTheme.captionFont(size: 11))
                    .monospacedDigit()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(FlagonTheme.statusFill(for: colorScheme)))
                    .overlay(Capsule().strokeBorder(FlagonTheme.goldAccent.opacity(0.45), lineWidth: 0.75))
                    .padding(10)
            }
        }
        .frame(height: 132)
        .clipShape(cardShape)
        .overlay(cardShape.strokeBorder(FlagonTheme.cardBorder(for: colorScheme), lineWidth: 1))
    }
}
