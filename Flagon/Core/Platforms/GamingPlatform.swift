// Copyright (c) 2026 cyy. All rights reserved.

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
    /// Paths are relative to drive C or each user's local AppData directory.
    public var perUser = false
    public let installedExecutablePaths: [String]

    public func executableCandidates(in bottleURL: URL) -> [URL] {
        let drive = bottleURL.appending(path: "drive_c", directoryHint: .isDirectory)
        guard perUser else { return installedExecutablePaths.map { drive.appending(path: $0) } }

        let usersDir = drive.appending(path: "users", directoryHint: .isDirectory)
        let userDirs =
            ((try? FileManager.default.contentsOfDirectory(
                at: usersDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            )) ?? [])
            .filter { url in
                let name = url.lastPathComponent.lowercased()
                guard name != "public", name != "default", name != "all users" else { return false }
                return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
        return userDirs.flatMap { userDir in
            // Directory enumeration can resolve symlinks in the bottle path.
            let localAppData = usersDir.appending(
                path: "\(userDir.lastPathComponent)/AppData/Local", directoryHint: .isDirectory
            )
            return installedExecutablePaths.map { localAppData.appending(path: $0) }
        }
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
            perUser: true,
            installedExecutablePaths: ["Epic Games/Launcher/EpicGamesLauncher.exe"]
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
