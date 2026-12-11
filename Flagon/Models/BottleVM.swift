//
//  BottleVM.swift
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

import Combine
import Foundation

// swiftlint:disable:next todo
// TODO: Don't use unchecked!
final class BottleVM: ObservableObject, @unchecked Sendable {
    @MainActor static let shared = BottleVM()

    var bottlesList = BottleData()
    @Published var bottles: [Bottle] = [] {
        didSet {
            for bottle in bottles { bottle.startWatchingProgramLibrary() }
            guard bottles.map(ObjectIdentifier.init) != oldValue.map(ObjectIdentifier.init) else { return }
            bottleObservers = bottles.map { bottle in
                bottle.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
            }
        }
    }
    private var bottleObservers: [AnyCancellable] = []

    @MainActor
    func loadBottles() {
        bottles = bottlesList.loadBottles(reusing: bottles)
        for bottle in bottles { bottle.refreshProgramLibrary() }
    }

    /// Finds the existing available environment whose directory contains `fileURL`.
    @MainActor
    func bottleContaining(fileURL: URL) -> Bottle? {
        return bottles.first { bottle in
            guard bottle.isAvailable else { return false }
            return BottlePaths.contains(fileURL, in: bottle.url)
        }
    }

    /// Resolves the environment for installing a storefront platform:
    /// reuses an existing environment that already contains this platform,
    /// otherwise creates a dedicated isolated environment for it.
    func bottleForPlatform(_ platform: GamingPlatform) async throws -> Bottle {
        let existing = await MainActor.run {
            let available = self.bottles.filter(\.isAvailable)
            return available.first { platform.installedExecutable(in: $0.url) != nil }
                ?? available.first { $0.settings.name.caseInsensitiveCompare(platform.name) == .orderedSame }
        }
        if let existing {
            return existing
        }
        return try await createIsolatedBottle(named: platform.name)
    }

    /// Resolves the environment for running an external `.exe`/`.msi`:
    /// if the file already lives inside an existing environment, reuses it;
    /// otherwise creates a fresh isolated environment for this standalone app.
    func bottleForExternalFile(_ fileURL: URL) async throws -> Bottle {
        if let containing = await MainActor.run(body: { self.bottleContaining(fileURL: fileURL) }) {
            return containing
        }
        let appName = fileURL.deletingPathExtension().lastPathComponent
        return try await createIsolatedBottle(named: appName.isEmpty ? "App" : appName)
    }

    /// Transparently creates and initializes a new isolated backing environment.
    @MainActor
    func createIsolatedBottle(named name: String) async throws -> Bottle {
        let newBottleDir = bottlesList.directory.appending(path: UUID().uuidString)

        try FileManager.default.createDirectory(
            atPath: newBottleDir.path(percentEncoded: false),
            withIntermediateDirectories: true
        )
        let bottle = Bottle(bottleUrl: newBottleDir)
        bottle.settings.name = name
        bottles = bottlesList.loadBottles(reusing: bottles + [bottle])
        return bottle
    }
}
