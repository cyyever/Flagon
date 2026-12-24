// Copyright (c) 2026 cyy. All rights reserved.

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var bottleVM: BottleVM
    @PropertyState private var showSetup = false
    @PropertyState private var libraryLoaded = false
    @PropertyState private var fileQueue = ProgramOpenQueue()

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @PropertyState private var path = NavigationPath()
    @PropertyState private var pendingInstall: PendingInstall?
    @PropertyState private var errorAlertMessage: String?

    private static let cardMinWidth: CGFloat = 148
    private static let cardMaxWidth: CGFloat = 168
    private static let cardSpacing: CGFloat = 16
    private static let horizontalPadding: CGFloat = 24
    private static let maxContentWidth: CGFloat = 1080
    private static let gridColumns = [
        GridItem(.adaptive(minimum: cardMinWidth, maximum: cardMaxWidth), spacing: cardSpacing)
    ]
    private var nextFile: ProgramFile? {
        fileQueue.next(whenReady: libraryLoaded && !showSetup && pendingInstall == nil && errorAlertMessage == nil)
    }

    private struct PendingInstall {
        let id = UUID()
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

    private var widestGridCount: Int {
        let primaryCount = standaloneBottles.count + (pendingInstall == nil ? 1 : 2)
        let groupedMax = groupedBottles.map(\.pinnedPrograms.count).max() ?? 0
        return max(primaryCount, groupedMax, installedPlatformItems.count)
    }

    private static func fittedWidth(for itemCount: Int, maxWidth: CGFloat) -> CGFloat {
        guard maxWidth > 0 else { return 0 }
        let maxColumns = max(1, Int((maxWidth + cardSpacing) / (cardMinWidth + cardSpacing)))
        let columns = min(max(1, itemCount), maxColumns)
        let preferred = CGFloat(columns) * cardMaxWidth + CGFloat(columns - 1) * cardSpacing
        return min(maxWidth, preferred)
    }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { proxy in
                let availableWidth = max(proxy.size.width - Self.horizontalPadding * 2, 0)
                let contentWidth = Self.fittedWidth(
                    for: widestGridCount,
                    maxWidth: min(availableWidth, Self.maxContentWidth)
                )

                ScrollView {
                    VStack(spacing: 0) {
                        Spacer(minLength: 24)

                        VStack(alignment: .leading, spacing: 24) {
                            LazyVGrid(columns: Self.gridColumns, spacing: 16) {
                                ForEach(standaloneBottles) { bottle in
                                    if let first = bottle.pinnedPrograms.first {
                                        PinView(bottle: bottle, pin: first, path: $path)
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
                                                pin: PinnedProgram(name: item.entry.platform.name, url: item.entry.url),
                                                path: $path
                                            )
                                            .accessibilityIdentifier("installed." + item.entry.platform.id)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: contentWidth, alignment: .leading)
                        .padding(.horizontal, Self.horizontalPadding)

                        Spacer(minLength: 24)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                colophonFooter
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
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL { url in
            if let file = ProgramFile(url) { fileQueue.enqueue(file) }
        }
        .onChange(of: nextFile, initial: true) { _, file in
            if let file { openFile(file) }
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
            libraryLoaded = true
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
    private var colophonFooter: some View {
        Text(verbatim: "莫使金樽空对月")
            .font(FlagonTheme.sealFont(size: 24))
            .tracking(8)
            .foregroundStyle(FlagonTheme.colophon(for: colorScheme))
            .frame(maxWidth: Self.maxContentWidth)
            .frame(maxWidth: .infinity)
            .padding(.top, 14)
            .padding(.bottom, 16)
            .background {
                Group {
                    if colorScheme == .dark {
                        Rectangle().fill(.regularMaterial)
                    } else {
                        Color(nsColor: .windowBackgroundColor)
                            .overlay(Color.black.opacity(0.03))
                    }
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black.opacity(0.85), location: 0.35),
                            .init(color: .black, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .ignoresSafeArea(edges: .bottom)
            }
            .allowsHitTesting(false)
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
                ProgramFile.choose { fileQueue.enqueue($0) }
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
                ForEach(bottle.pinnedPrograms) { pin in
                    PinView(bottle: bottle, pin: pin, path: $path)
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
        let request = PendingInstall(
            title: platform.name,
            symbol: platform.symbol,
            status: initialStatus,
            progress: nil
        )

        pendingInstall = request
        Task {
            defer { pendingInstall = nil }
            do {
                let bottle = try await bottleVM.bottleForPlatform(platform)
                try await GamingPlatformInstaller.install(platform, in: bottle) { status, progress in
                    Task { @MainActor in
                        guard pendingInstall?.id == request.id else { return }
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

    private func openFile(_ file: ProgramFile) {
        pendingInstall = PendingInstall(
            title: file.name,
            symbol: "app.dashed",
            status: String(format: String(localized: "launch.startingProgram"), file.name),
            progress: nil
        )

        Task {
            let program = await prepareProgram(file)
            fileQueue.finish(file)
            pendingInstall = nil

            // Bottle preparation is serial. Wine handles launch ordering per
            // bottle, so another file need not wait for an installer to exit.
            guard let program else { return }
            await program.launch()
            bottleVM.loadBottles()
        }
    }

    private func prepareProgram(_ file: ProgramFile) async -> Program? {
        do {
            // The file may have moved while setup or an installer was running.
            guard BottlePaths.isRegularFile(file.url) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: file.url])
            }
            let bottle = try await bottleVM.bottleForExternalFile(file.url)
            return file.prepare(in: bottle)
        } catch is CancellationError {
            return nil
        } catch {
            errorAlertMessage = error.localizedDescription
            return nil
        }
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
