//
//  StaleLocks.swift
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
import os.log

/// Remove GOG Galaxy's stale client state, with failures recorded in the log.
/// Callers must establish that the client is no longer running in this bottle.
enum StaleLocks {
    /// Remove one lock file if it is there. `what` names it in the log.
    @discardableResult
    static func remove(_ url: URL, describing what: String) -> Bool {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path(percentEncoded: false)) else { return false }
        do {
            try manager.removeItem(at: url)
        } catch {
            // Worth a line rather than silence: a lock that could not be removed
            // is about to cause the failure this whole path exists to prevent,
            // and "Removed" logged over a failed removal is worse than nothing.
            Logger.wineKit.error("Failed to remove stale \(what): \(error.localizedDescription)")
            return false
        }
        Logger.wineKit.info("Removed stale \(what)")
        return true
    }

    /// Remove every file named `name` anywhere under `root`.
    ///
    /// A sweep rather than a list of known paths: these are LevelDB stores, and
    /// the client's embedded Chromium adds new ones between versions, where a
    /// single missed lock is enough to reproduce the whole failure.
    static func removeAll(named name: String, under root: URL, describing what: String) {
        let manager = FileManager.default
        guard
            let walker = manager.enumerator(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }

        var removed = 0
        for case let url as URL in walker where url.lastPathComponent == name {
            do {
                try manager.removeItem(at: url)
                removed += 1
            } catch {
                Logger.wineKit.error(
                    "Failed to remove stale \(what) at \(url.lastPathComponent): \(error.localizedDescription)"
                )
            }
        }
        if removed > 0 {
            Logger.wineKit.info("Removed \(removed) stale \(what)")
        }
    }

    /// Empty `directory` without removing it — safer than deleting the directory,
    /// which the client may expect to exist. It recreates the contents itself.
    static func empty(_ directory: URL, describing what: String) {
        let manager = FileManager.default
        guard
            let entries = try? manager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)
        else { return }

        for entry in entries {
            remove(entry, describing: "\(what) \(entry.lastPathComponent)")
        }
    }
}
