//
//  GamingPlatform.swift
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

/// A PC gaming storefront whose official installer Flagon can fetch and run into
/// a bottle, so the user does not have to hunt down the right `Setup.exe`.
///
/// Only **Steam** is a validated path on this stack (the whole fork is built
/// around it — Steam CEF flags via Proton, DXVK auto-drop, Proton lock). The others
/// are provided as a convenience and run through the exact same "download the
/// vendor installer, launch it in the bottle" path; their post-install runtime
/// is not specifically tuned here.
///
/// The `installerURL`s are the vendors' stable public installer endpoints. They
/// are the single most likely thing to rot over time — when one 404s, update it
/// here rather than anywhere else.
public struct GamingPlatform: Identifiable, Hashable, Sendable {
    public let id: String
    /// Display name (a proper noun — intentionally not localized).
    public let name: String
    /// SF Symbol shown in the menu.
    public let symbol: String
    /// The vendor's official installer download URL.
    public let installerURL: URL
    /// Filename to save the download as. The extension matters: Wine's `start`
    /// dispatches `.msi` to msiexec and `.exe` directly, so it must be correct.
    public let installerFilename: String
    /// Extra arguments passed to the installer, e.g. a silent-install flag so the
    /// one-click flow doesn't strand the user on an interactive wizard. Only set
    /// where the flag is known-good for that vendor's installer (else interactive).
    public var installerArgs: [String] = []
    /// Whether the platform installer/client requires a `.NET` runtime (satisfied on demand
    /// via WineHQ's official `wine-mono` MSI rather than bundling it in the app image).
    public var requiresDotNet: Bool = false
    /// Where a newer per-user generation of the platform's client lands under
    /// `drive_c/users/<user>/AppData/Local/`, checked before `installedExecutablePaths`
    /// (for example, Epic Games Launcher v2 after self-upgrading from Program Files v1).
    public var installedUserLocalExecutablePaths: [String] = []
    /// Where the platform's client lands inside `drive_c`, relative to it, so the
    /// installed client can be added to the bottle's program list. The first
    /// candidate that exists wins.
    public var installedExecutablePaths: [String] = []

    public func userLocalExecutableCandidates(in bottleURL: URL) -> [URL] {
        guard !installedUserLocalExecutablePaths.isEmpty else { return [] }
        let usersDir = bottleURL.appending(path: "drive_c/users", directoryHint: .isDirectory)
        let userDirs = ((try? FileManager.default.contentsOfDirectory(
            at: usersDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { url in
                let name = url.lastPathComponent.lowercased()
                guard name != "public", name != "default", name != "all users" else { return false }
                return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
        return userDirs.flatMap { userDir in
            let localAppData = usersDir
                .appending(path: userDir.lastPathComponent, directoryHint: .isDirectory)
                .appending(path: "AppData/Local", directoryHint: .isDirectory)
            return installedUserLocalExecutablePaths.map { localAppData.appending(path: $0) }
        }
    }

    public func isUserLocalExecutable(_ executableURL: URL, in bottleURL: URL) -> Bool {
        let target = BottlePaths.identity(executableURL)
        return userLocalExecutableCandidates(in: bottleURL).contains { BottlePaths.identity($0) == target }
    }

    public func executableCandidates(in bottleURL: URL) -> [URL] {
        let driveC = bottleURL.appending(path: "drive_c", directoryHint: .isDirectory)
        return userLocalExecutableCandidates(in: bottleURL)
            + installedExecutablePaths.map { driveC.appending(path: $0) }
    }

    /// Bounded discovery of known clients, without loading PE files or saving preferences.
    public func installedExecutable(in bottleURL: URL) -> URL? {
        executableCandidates(in: bottleURL).first(where: BottlePaths.isRegularFile)
    }

    // swiftlint:disable line_length
    public static let steam = Self(
        id: "steam", name: "Steam", symbol: "cloud",
        installerURL: URL(string: "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe")!,
        installerFilename: "SteamSetup.exe",
        installerArgs: ["/S"],  // NSIS silent install — Steam bootstrapper, no wizard
        installedExecutablePaths: ["Program Files (x86)/Steam/Steam.exe"]
    )

    public static let all: [Self] = [
        steam,
        Self(
            id: "epic", name: "Epic Games", symbol: "e.circle",
            installerURL: URL(
                string:
                    "https://launcher-public-service-prod06.ol.epicgames.com/launcher/api/installer/download/EpicGamesLauncherInstaller.msi"
            )!,
            installerFilename: "EpicGamesLauncherInstaller.msi",
            installedUserLocalExecutablePaths: [
                "Epic Games/Launcher/EpicGamesLauncher.exe",
            ],
            installedExecutablePaths: [
                "Program Files (x86)/Epic Games/Launcher/Portal/Binaries/Win64/EpicGamesLauncher.exe",
                "Program Files (x86)/Epic Games/Launcher/Portal/Binaries/Win32/EpicGamesLauncher.exe",
                "Program Files/Epic Games/Launcher/Portal/Binaries/Win64/EpicGamesLauncher.exe",
                "Program Files/Epic Games/Launcher/Portal/Binaries/Win32/EpicGamesLauncher.exe",
            ]
        ),
        Self(
            id: "gog", name: "GOG Galaxy", symbol: "g.circle",
            installerURL: URL(string: "https://webinstallers.gog-statics.com/download/GOG_Galaxy_2.0.exe")!,
            installerFilename: "GOG_Galaxy_2.0.exe",
            requiresDotNet: true,
            installedExecutablePaths: [
                "Program Files/GOG Galaxy/GalaxyClient.exe",
                "Program Files (x86)/GOG Galaxy/GalaxyClient.exe",
            ]
        ),
        Self(
            id: "ea", name: "EA app", symbol: "a.circle",
            installerURL: URL(
                string: "https://origin-a.akamaihd.net/EA-Desktop-Client-Download/installer-releases/EAappInstaller.exe"
            )!,
            installerFilename: "EAappInstaller.exe",
            installedExecutablePaths: [
                "Program Files/Electronic Arts/EA Desktop/EA Desktop/EADesktop.exe",
                "Program Files (x86)/Electronic Arts/EA Desktop/EA Desktop/EADesktop.exe",
            ]
        ),
        Self(
            id: "ubisoft", name: "Ubisoft Connect", symbol: "u.circle",
            installerURL: URL(
                string: "https://ubistatic3-a.akamaihd.net/orbit/launcher_installer/UbisoftConnectInstaller.exe")!,
            installerFilename: "UbisoftConnectInstaller.exe",
            installedExecutablePaths: [
                "Program Files (x86)/Ubisoft/Ubisoft Game Launcher/UbisoftConnect.exe",
                "Program Files/Ubisoft/Ubisoft Game Launcher/UbisoftConnect.exe",
            ]
        ),
        Self(
            id: "battlenet", name: "Battle.net", symbol: "b.circle",
            installerURL: URL(
                string:
                    "https://downloader.battle.net/download/getInstallerForGame?os=win&gameProgram=BATTLENET_APP&version=Live"
            )!,
            installerFilename: "Battle.net-Setup.exe",
            installedExecutablePaths: [
                "Program Files (x86)/Battle.net/Battle.net Launcher.exe",
                "Program Files/Battle.net/Battle.net Launcher.exe",
            ]
        ),
    ]
    // swiftlint:enable line_length
}
