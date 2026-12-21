// Copyright (c) 2026 cyy. All rights reserved.

import Darwin
import Foundation
import os.log

public enum Rosetta2 {
    private static let runtimePath = "/Library/Apple/usr/libexec/oah/libRosettaRuntime"

    public static var isRosettaInstalled: Bool {
        FileManager.default.fileExists(atPath: runtimePath)
    }

    public static func installRosetta() async throws -> Bool {
        let logHandle = try Wine.makeFileHandle()
        let process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/softwareupdate")
        process.arguments = ["--install-rosetta", "--agree-to-license"]
        process.standardOutput = logHandle
        process.standardError = logHandle

        logHandle.writeAppHeader()
        logHandle.writeInfo(for: process)

        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { terminatedProcess in
                try? logHandle.close()
                continuation.resume(returning: terminatedProcess.terminationStatus == 0)
            }

            do {
                try process.run()
            } catch {
                try? logHandle.close()
                continuation.resume(throwing: error)
            }
        }
    }
}

extension [UInt8] {
    func extract<T>(_: T.Type, offset: Int) -> T? {
        let size = MemoryLayout<T>.size
        guard offset >= 0, size <= count, offset <= count - size else {
            return nil
        }
        return withUnsafeBytes { buffer in
            buffer.loadUnaligned(fromByteOffset: offset, as: T.self)
        }
    }
}

extension FileHandle {
    func write(line: String) {
        guard let data = line.data(using: .utf8) else { return }
        do {
            try write(contentsOf: data)
        } catch {
            Logger.wineKit.error("Failed to write log line: \(error.localizedDescription, privacy: .public)")
        }
    }

    func writeAppHeader() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let buildSHA = info?["FlagonBuildSHA"] as? String ?? "unstamped"
        let buildDate = info?["FlagonBuildDate"] as? String ?? "unstamped"
        let timestamp = Date.now.ISO8601Format()
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"

        write(line: """
        Flagon Version: \(version) (\(buildSHA), \(buildDate))
        Date: \(timestamp)
        macOS Version: \(osVersion)

        """)
    }

    func writeInfo(for process: Process) {
        if let arguments = process.arguments, !arguments.isEmpty {
            write(line: "Arguments: \(arguments.joined(separator: " "))\n")
        }

        if let environment = process.environment, !environment.isEmpty {
            write(line: "Environment:\n")
            for key in environment.keys.sorted() {
                if let value = environment[key] {
                    write(line: "  \(key)=\(value)\n")
                }
            }
        }
    }

    func writeInfo(for bottle: Bottle) {
        write(line: "Bottle Name: \(bottle.settings.name)\n")
        write(line: "Bottle Path: \(bottle.url.path)\n")
        if let runtime = try? WineRuntime.bundled() {
            write(line: "Runtime ID: \(runtime.manifest.runtimeID)\n")
            write(line: "Runtime Build: \(runtime.manifest.buildType)\n")
            write(line: "Wine Version: \(runtime.manifest.wineVersion)\n")
            write(line: "Wine Path: \(runtime.wineURL.path)\n")
        }
    }

    func preadBytes(count: Int, offset: UInt64) -> [UInt8]? {
        guard count >= 0 else { return nil }
        if count == 0 { return [] }

        var bytes = [UInt8](repeating: 0, count: count)
        let success = bytes.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            return preadFully(into: baseAddress, count: count, offset: offset)
        }
        return success ? bytes : nil
    }

    func extract<T>(_: T.Type, offset: UInt64 = 0) -> T? {
        let size = MemoryLayout<T>.size
        return withUnsafeTemporaryAllocation(byteCount: size, alignment: MemoryLayout<T>.alignment) { buffer in
            guard let baseAddress = buffer.baseAddress,
                  preadFully(into: baseAddress, count: size, offset: offset)
            else {
                return nil
            }
            return buffer.loadUnaligned(as: T.self)
        }
    }

    private func preadFully(into destination: UnsafeMutableRawPointer, count: Int, offset: UInt64) -> Bool {
        let fd = fileDescriptor
        var totalRead = 0
        while totalRead < count {
            let remaining = count - totalRead
            let (currentOffset, overflow) = offset.addingReportingOverflow(UInt64(totalRead))
            guard !overflow, currentOffset <= UInt64(off_t.max) else { return false }

            let bytesRead = Darwin.pread(
                fd,
                destination.advanced(by: totalRead),
                remaining,
                off_t(currentOffset)
            )
            if bytesRead > 0 {
                totalRead += bytesRead
            } else if bytesRead == 0 {
                return false
            } else if errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}
