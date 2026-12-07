//
//  WineProcesses.swift
//  WhiskyKit
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import Darwin
import Foundation

/// Finding the Wine-side processes belonging to a bottle.
///
/// All of it goes through libproc and `sysctl` rather than spawning `ps`/`pgrep`:
/// no subprocess per query, and it keeps working for the processes that matter
/// most here. When a wineserver dies its children reparent to launchd, and from
/// then on `KERN_PROCARGS2` returns nothing for them — so argv matching alone
/// silently misses exactly the orphans a reap exists to clean up.
/// `workingDirectory` still reads, which is why bottle scoping is done that way.
///
/// Scoping matters and is easy to get subtly wrong. A matcher that only tests
/// the client's own name will happily report "a client is running" for a client
/// in a *different* bottle, and the caller then skips cleanup that the bottle in
/// front of it needed.
enum WineProcesses {
    struct PinnedBottleSnapshot: Sendable, Equatable {
        let url: URL
        let pinnedURLs: [URL]
    }

    private struct PinnedBottleTarget {
        let url: URL
        let prefix: String
        let pins: [(url: URL, exeLower: String)]
    }

    private static let runtimeExecutables: Set<String> = {
        let runtime = Bundle.main.bundleURL.appending(path: "Contents/Helpers/Game.app/Contents")
        let legacy = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: Bundle.flagonBundleIdentifier).appending(path: "Libraries/Wine/bin")
        let bundled = [runtime.appending(path: "MacOS/wine"), runtime.appending(path: "Helpers/wineserver")]
        let old = ["wine", "wine64", "wine-preloader", "wine64-preloader", "wineserver"].map {
            legacy.appending(path: $0)
        }
        return Set((bundled + old).flatMap { url -> [String] in
            var paths = [url.path, url.resolvingSymlinksInPath().standardizedFileURL.path]
            if let resolved = realpath(url.path, nil) {
                paths.append(String(cString: resolved))
                free(resolved)
            }
            return paths
        })
    }()

    /// Copy model state before leaving the main actor. Resolving paths and
    /// querying processes happen later, using only these immutable values.
    @MainActor static func pinnedSnapshots(for bottles: [Bottle]) -> [PinnedBottleSnapshot] {
        bottles.map { PinnedBottleSnapshot(url: $0.url, pinnedURLs: $0.settings.pins.compactMap(\.url)) }
    }

    @MainActor static func refreshPinnedPrograms(in bottles: [Bottle]) async {
        let requests = pinnedSnapshots(for: bottles)
        let results = await Task.detached(priority: .utility) {
            runningPinnedURLs(for: requests)
        }.value
        guard !Task.isCancelled else { return }
        for (bottle, request) in zip(bottles, requests) {
            // A pin may change while the process query is running.
            guard pinnedSnapshots(for: [bottle]).first == request else { continue }
            bottle.updateRunningPrograms(results[request.url] ?? [])
        }
    }

    /// Returns standardized pinned URLs running in each bottle, matched by argv
    /// filename and either cwd or WINEPREFIX. One process pass covers all targets.
    static func runningPinnedURLs(for snapshots: [PinnedBottleSnapshot]) -> [URL: Set<URL>] {
        let targets: [PinnedBottleTarget] =
            snapshots.compactMap { snapshot in
                let pins: [(URL, String)] = snapshot.pinnedURLs.map { url in
                    return (url.standardizedFileURL, url.lastPathComponent.lowercased())
                }
                guard !pins.isEmpty else { return nil }
                return PinnedBottleTarget(
                    url: snapshot.url,
                    prefix: snapshot.url.resolvingSymlinksInPath().standardizedFileURL.path,
                    pins: pins
                )
            }
        guard !targets.isEmpty else { return [:] }

        var results: [URL: Set<URL>] = [:]
        for entry in targets {
            results[entry.url] = []
        }

        let pids = all()
        for pid in pids {
            guard let info = argvAndEnv(pid) else { continue }
            let argvLower = info.argv.lowercased()
            // Fast pre-filter: only inspect processes whose argv mentions at least one pinned exe.
            guard targets.contains(where: { $0.pins.contains { argvLower.contains($0.exeLower) } }) else {
                continue
            }
            let cwd = workingDirectory(pid)
            let environmentPrefix = info.env["WINEPREFIX"].flatMap(canonicalPrefix)

            for entry in targets {
                let prefixWithSlash = entry.prefix.hasSuffix("/") ? entry.prefix : entry.prefix + "/"
                let belongsToBottle =
                    environmentPrefix == entry.prefix
                    || (cwd.map { $0 == entry.prefix || $0.hasPrefix(prefixWithSlash) } ?? false)
                guard belongsToBottle else { continue }

                for pin in entry.pins where argvLower.contains(pin.exeLower) {
                    results[entry.url, default: []].insert(pin.url)
                }
            }
        }
        return results
    }

    /// PIDs whose argv contains any of `patterns` (case-insensitive).
    static func matching(patterns: [String]) -> [pid_t] {
        let needles = patterns.map { $0.lowercased() }
        guard !needles.isEmpty else { return [] }
        return all().filter { pid in
            guard let argv = argvAndEnv(pid)?.argv.lowercased() else { return false }
            return needles.contains { argv.contains($0) }
        }
    }

    /// PIDs whose argv matches `patterns` *and* which belong to `bottle`.
    ///
    /// Membership is by working directory, not by looking for the prefix in
    /// argv: a Wine process's argv carries the Windows path of its exe
    /// (`C:\…\GalaxyClient.exe`), which contains no bottle prefix at all, so an
    /// argv test can only ever be a no-op that reads like a scope check.
    static func matching(patterns: [String], in bottle: Bottle) -> [pid_t] {
        let needles = patterns.map { $0.lowercased() }
        guard !needles.isEmpty else { return [] }
        return withWorkingDirectory(under: bottle.url.path(percentEncoded: false)).filter { pid in
            guard let argv = argvAndEnv(pid)?.argv.lowercased() else { return false }
            return needles.contains { argv.contains($0) }
        }
    }

    /// PIDs of the wineserver(s) whose `WINEPREFIX` environment is `prefix` — matched on
    /// argv (the wineserver binary) plus env (the prefix), so this bottle's server is
    /// reached without touching another bottle's.
    static func wineservers(forPrefix prefix: String) -> [pid_t] {
        guard let expectedPrefix = canonicalPrefix(prefix) else { return [] }
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return all().filter { pid in
            guard let info = argvAndEnv(pid) else { return false }
            return executablePath(pid, buffer: &pathBuffer).map {
                URL(fileURLWithPath: $0).lastPathComponent == "wineserver"
            } == true
                && info.env["WINEPREFIX"].flatMap(canonicalPrefix) == expectedPrefix
        }
    }

    /// Wine PIDs whose current working directory is `prefix` or lives inside it, via
    /// `proc_pidinfo(PROC_PIDVNODEPATHINFO)` — readable even for detached processes
    /// whose argv/env `sysctl(KERN_PROCARGS2)` no longer returns.
    static func withWorkingDirectory(under prefix: String) -> [pid_t] {
        guard let prefix = canonicalPrefix(prefix) else { return [] }
        let root = prefix.hasSuffix("/") ? prefix : prefix + "/"
        return all().filter { pid in
            guard let cwd = workingDirectory(pid) else { return false }
            return cwd == prefix || cwd.hasPrefix(root)
        }
    }

    private static func canonicalPrefix(_ prefix: String) -> String? {
        guard prefix.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: prefix).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The current working directory of `pid`, or nil if unreadable/gone.
    static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let written = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, $0, size)
        }
        guard written == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            return canonicalPrefix(String(cString: base.assumingMemoryBound(to: CChar.self)))
        }
    }

    /// Wine processes from this app or its previous runtime installation (best-effort).
    /// Never classify an unrelated native process by its argv or working directory:
    /// callers use these results to terminate stale Wine processes.
    static func all() -> [pid_t] {
        let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard needed > 0 else { return [] }
        let capacity = Int(needed) / MemoryLayout<pid_t>.size + 32
        var pids = [pid_t](repeating: 0, count: capacity)
        let written = proc_listpids(
            UInt32(PROC_ALL_PIDS), 0, &pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard written > 0 else { return [] }
        // Reuse the path storage across the process snapshot.
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(Int(written) / MemoryLayout<pid_t>.size).filter { pid in
            guard pid > 0, let path = executablePath(pid, buffer: &pathBuffer) else { return false }
            return runtimeExecutables.contains(path)
        }
    }

    private static func executablePath(_ pid: pid_t, buffer: inout [CChar]) -> String? {
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        guard
            let path = buffer.withUnsafeBufferPointer({ raw -> String? in
                guard let base = raw.baseAddress else { return nil }
                return String(cString: base)
            })
        else { return nil }
        // proc_pidpath already returns the kernel's executable path. Compare it
        // against the pre-resolved runtime paths without filesystem work per PID.
        return path
    }

    /// The exec path + argv and individual environment variables of `pid`, via
    /// `sysctl(KERN_PROCARGS2)`. Returns nil when the process is gone or unreadable.
    static func argvAndEnv(_ pid: pid_t) -> (argv: String, env: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
            size > MemoryLayout<Int32>.size
        else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }

        // Layout: argc (Int32), exec_path\0, padding\0…, argv[0]\0 … argv[argc-1]\0, env…
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        func nextString() -> String? {
            guard index < buffer.count else { return nil }
            let start = index
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            defer { index += 1 }
            return String(bytes: buffer[start..<index], encoding: .utf8)
        }
        var argvParts: [String] = []
        if let execPath = nextString() { argvParts.append(execPath) }
        while index < buffer.count, buffer[index] == 0 { index += 1 }  // padding before argv
        var read: Int32 = 0
        while read < argc, index < buffer.count, let arg = nextString() {
            argvParts.append(arg)
            read += 1
        }
        var environment: [String: String] = [:]
        while index < buffer.count, buffer[index] == 0 { index += 1 }  // padding before env
        while index < buffer.count, let env = nextString(), !env.isEmpty {
            guard let separator = env.firstIndex(of: "=") else { continue }
            environment[String(env[..<separator])] = String(env[env.index(after: separator)...])
        }
        return (argvParts.joined(separator: " "), environment)
    }
}
