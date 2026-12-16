//
//  FileHandle+Extensions.swift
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

import Darwin
import Foundation
import os.log

extension [UInt8] {
    func extract<T>(_: T.Type, offset: Int) -> T? {
        let size = MemoryLayout<T>.size
        guard size > 0, offset >= 0, offset <= count - size else { return nil }
        return withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: T.self)
        }
    }
}

extension FileHandle {
    func preadBytes(count: Int, offset: UInt64) -> [UInt8]? {
        guard count >= 0, offset <= UInt64(off_t.max) else { return nil }
        if count == 0 { return [] }
        let fd = self.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: count)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var total = 0
            while total < count {
                let n = Darwin.pread(fd, base.advanced(by: total), count - total, off_t(offset) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                total += n
            }
            return true
        }
        return ok ? buffer : nil
    }

    func extract<T>(_: T.Type, offset: UInt64 = 0) -> T? {
        let size = MemoryLayout<T>.size
        guard size > 0, offset <= UInt64(off_t.max) else { return nil }
        let fd = self.fileDescriptor
        return withUnsafeTemporaryAllocation(byteCount: size, alignment: MemoryLayout<T>.alignment) { raw in
            guard let base = raw.baseAddress else { return nil }
            var total = 0
            while total < size {
                let n = Darwin.pread(fd, base.advanced(by: total), size - total, off_t(offset) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if n == 0 { return nil }
                total += n
            }
            return raw.loadUnaligned(as: T.self)
        }
    }

    func write(line: String) {
        do {
            guard let data = line.data(using: .utf8) else { return }
            try write(contentsOf: data)
        } catch {
            Logger.wineKit.info("Failed to write line: \(error)")
        }
    }

    func writeApplicaitonInfo() {
        var header = String()
        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersion

        header += "Flagon Version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "")\n"
        // Which BUILD, not just which version. The marketing version is identical
        // across rebuilds, so a stale app is invisible in a log: it runs, it opens
        // bottles, it just carries different code. Stamped by the CMake `install-app` target;
        // absent for a bundle installed some other way, which is itself the answer
        // to "where did this app come from?".
        let buildSHA = Bundle.main.infoDictionary?["FlagonBuildSHA"] as? String
        let buildDate = Bundle.main.infoDictionary?["FlagonBuildDate"] as? String
        if let sha = buildSHA {
            header += "Flagon Build: \(sha) built \(buildDate ?? "?")\n"
        } else {
            header += "Flagon Build: unstamped (not installed by `install-app`)\n"
        }
        header += "Date: \(ISO8601DateFormatter().string(from: Date.now))\n"
        header +=
            "macOS Version: \(macOSVersion.majorVersion).\(macOSVersion.minorVersion).\(macOSVersion.patchVersion)\n\n"
        write(line: header)
    }

    func writeInfo(for process: Process) {
        var header = String()

        if let arguments = process.arguments {
            header += "Arguments: \(arguments.joined(separator: " "))\n\n"
        }

        if let environment = process.environment, !environment.isEmpty {
            header += "Environment:\n\(environment as AnyObject)\n\n"
        }

        write(line: header)
    }

    func writeInfo(for bottle: Bottle) {
        var header = String()
        header += "Bottle Name: \(bottle.settings.name)\n"
        header += "Bottle URL: \(bottle.url.path)\n\n"

        if let runtime = try? WineRuntime.bundled() {
            header += "Flagon Runtime: \(runtime.manifest.runtimeID) (\(runtime.manifest.buildType))\n"
            header += "Wine Version: \(runtime.manifest.wineVersion)\n"
            header += "Wine Entrypoint: \(runtime.wineURL.path)\n"
        } else {
            header += "*** Incomplete app runtime; repair: cmake --build build/cmake --target all-stack\n"
        }
        header += "\n"

        write(line: header)
    }
}
