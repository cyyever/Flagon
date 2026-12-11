//
//  GamingPlatformInstaller.swift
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

import Foundation
import OSLog

public enum GamingPlatformInstaller {
    /// Download `platform`'s official installer (cached per-bottle so a retry or a
    /// second platform doesn't re-fetch) and launch it inside `bottle`.
    public static func install(
        _ platform: GamingPlatform, in bottle: Bottle,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws {
        if let client = platform.installedExecutable(in: bottle.url) {
            await launchClient(platform, at: client, in: bottle)
            return
        }
        if platform.requiresDotNet {
            try await WineMonoInstaller.ensureInstalled(in: bottle, onStatus: onStatus)
        }
        let installer = try await download(platform, in: bottle, onStatus: onStatus)
        onStatus?(
            String(format: NSLocalizedString("menu.platformInstalling", comment: ""), platform.name),
            nil
        )
        do {
            try await Wine.runProgram(
                at: installer, args: platform.installerArgs, bottle: bottle, waitForExit: true
            )
        } catch {
            // An installer can write its client before a later step fails.
            await MainActor.run { bottle.refreshProgramLibrary() }
            throw error
        }
        guard let client = platform.installedExecutable(in: bottle.url) else {
            await MainActor.run { bottle.refreshProgramLibrary() }
            return
        }
        await launchClient(platform, at: client, in: bottle)
    }

    @MainActor
    private static func launchClient(_ platform: GamingPlatform, at client: URL, in bottle: Bottle) async {
        let candidates = Set(platform.executableCandidates(in: bottle.url).map(BottlePaths.identity))
        let pinnedClient = bottle.settings.pins.compactMap(\.url).first {
            candidates.contains(BottlePaths.identity($0)) && BottlePaths.isRegularFile($0)
        }
        let selectedClient = platform.isUserLocalExecutable(client, in: bottle.url) ? client : (pinnedClient ?? client)
        if GogGalaxy.isGalaxyClient(selectedClient) { GogGalaxy.clearStaleLocks(in: bottle) }
        let program = Program(url: selectedClient, bottle: bottle)
        program.pin(name: platform.name)
        bottle.refreshProgramLibrary()
        await program.launch()
    }

    private static func cacheDirectory(for bottle: Bottle) -> URL {
        bottle.url.appending(path: "Installers", directoryHint: .isDirectory)
    }

    private static func download(
        _ platform: GamingPlatform, in bottle: Bottle,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws -> URL {
        let dir = cacheDirectory(for: bottle)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appending(path: platform.installerFilename)

        if isValidInstaller(dest) {
            Logger.wineKit.info("Reusing cached \(platform.name) installer at \(dest.path)")
            return dest
        }
        try? FileManager.default.removeItem(at: dest)

        Logger.wineKit.info("Downloading \(platform.name) installer from \(platform.installerURL)")
        try await NativeHttpBridge.download(
            from: platform.installerURL, to: dest, displayName: platform.name, onStatus: onStatus
        )

        guard isValidInstaller(dest) else {
            try? FileManager.default.removeItem(at: dest)
            throw GamingPlatformError.corruptDownload(platform: platform.name)
        }
        return dest
    }

    /// True if `url` exists and begins with an installer magic number: "MZ" for a
    /// PE `.exe`, or the OLE compound-file signature for an `.msi`.
    private static func isValidInstaller(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), !head.isEmpty else { return false }
        let peMagic: [UInt8] = [0x4D, 0x5A]  // "MZ" (PE/exe)
        let oleMagic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]  // MSI compound file
        let bytes = [UInt8](head)
        return bytes.starts(with: peMagic) || bytes.starts(with: oleMagic)
    }
}

public enum GamingPlatformError: LocalizedError {
    case badResponse(platform: String, status: Int)
    case corruptDownload(platform: String)
    case transferFailed(platform: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .badResponse(let platform, let status):
            return "Failed to download the \(platform) installer (HTTP \(status))."
        case .corruptDownload(let platform):
            return "The downloaded \(platform) installer was not a valid program — please try again."
        case .transferFailed(let platform, let detail):
            return detail.isEmpty
                ? "Failed to download the \(platform) installer."
                : "Failed to download the \(platform) installer (\(detail))."
        }
    }
}
