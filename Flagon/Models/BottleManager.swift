// Copyright (c) 2026 cyy. All rights reserved.

import Combine
import Foundation

final class BottleVM: ObservableObject, @unchecked Sendable {
    @MainActor static let shared = BottleVM()

    var bottlesList = BottleData()

    private var bottleSubscriptions: [AnyCancellable] = []
    private var observedBottleIDs: [ObjectIdentifier] = []

    @Published var bottles: [Bottle] = [] {
        didSet {
            let currentIDs = bottles.map(ObjectIdentifier.init)
            guard currentIDs != observedBottleIDs else { return }
            observedBottleIDs = currentIDs
            bottleSubscriptions = bottles.map { bottle in
                bottle.startWatchingProgramLibrary()
                return bottle.objectWillChange
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in
                        self?.objectWillChange.send()
                    }
            }
        }
    }

    @MainActor
    func loadBottles() {
        bottles = bottlesList.loadBottles(reusing: bottles)
        for bottle in bottles {
            bottle.refreshProgramLibrary()
        }
    }

    @MainActor
    func bottleContaining(fileURL: URL) -> Bottle? {
        bottles.first { bottle in
            bottle.isAvailable && BottlePaths.contains(fileURL, in: bottle.url)
        }
    }

    func bottleForPlatform(_ platform: GamingPlatform) async throws -> Bottle {
        let existing: Bottle? = await MainActor.run {
            let available = bottles.filter(\.isAvailable)
            if let installed = available.first(where: { platform.installedExecutable(in: $0.url) != nil }) {
                return installed
            }
            return available.first {
                $0.settings.name.caseInsensitiveCompare(platform.name) == .orderedSame
            }
        }
        if let existing {
            return existing
        }
        return try await createIsolatedBottle(named: platform.name)
    }

    func bottleForExternalFile(_ fileURL: URL) async throws -> Bottle {
        if let existing = await bottleContaining(fileURL: fileURL) {
            return existing
        }
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let bottleName = baseName.isEmpty ? "App" : baseName
        return try await createIsolatedBottle(named: bottleName)
    }

    @MainActor
    func createIsolatedBottle(named name: String) async throws -> Bottle {
        let bottleURL = bottlesList.directory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: bottleURL, withIntermediateDirectories: true)
        let bottle = Bottle(bottleUrl: bottleURL)
        bottle.settings.name = name
        bottles = bottlesList.loadBottles(reusing: bottles + [bottle])
        return bottle
    }
}
