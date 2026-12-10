//
//  ProcessStream.swift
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
import OSLog

/// Owns command output until exit, cancellation, or a failed spawn. All mutable
/// state is confined to queue; pipe reads never wait for descendants to close stdout.
final class ProcessStream: @unchecked Sendable {
    private let process: Process
    private let name: String
    private let log: FileHandle?
    private let queue = DispatchQueue(label: "dev.cyyever.Flagon.command-output", qos: .utility)
    private let pipes = [Pipe(), Pipe()]
    private var sources: [Int: DispatchSourceRead] = [:]
    private var observedPipes: Set<Int> = []
    private var pendingUTF8 = [Data(), Data()]
    private var continuation: AsyncStream<ProcessOutput>.Continuation?
    private var exited = false
    private var finished = false

    init(process: Process, name: String, log: FileHandle?) {
        self.process = process
        self.name = name
        self.log = log
    }

    func run() throws -> AsyncStream<ProcessOutput> {
        let stream = AsyncStream<ProcessOutput> { continuation in
            self.continuation = continuation
            continuation.onTermination = { [weak self] reason in
                guard case .cancelled = reason else { return }
                self?.cancel()
            }
        }
        try queue.sync {
            do {
                process.standardOutput = pipes[0]
                process.standardError = pipes[1]
                try observePipe(0)
                try observePipe(1)
                // The handler owns this session until finish explicitly clears it.
                process.terminationHandler = { [self] _ in
                    queue.async { self.didExit() }
                }
                try process.run()
                for pipe in pipes { try? pipe.fileHandleForWriting.close() }
                continuation?.yield(.started(process))
            } catch {
                finish(reportExit: false)
                throw error
            }
        }
        return stream
    }

    private func observePipe(_ index: Int) throws {
        let handle = pipes[index].fileHandleForReading
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable(index) }
        source.setCancelHandler { try? handle.close() }
        sources[index] = source
        observedPipes.insert(index)
        source.resume()
    }

    private func readAvailable(_ index: Int) {
        guard sources[index] != nil, !finished else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        // Bound each callback so a noisy child cannot starve cancellation/exit.
        for _ in 0..<8 {
            let count = Darwin.read(pipes[index].fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                let bytes = Data(buffer.prefix(count))
                do { try log?.write(contentsOf: bytes) } catch {
                    Logger.wineKit.warning("Writing command output failed: \(error)")
                }
                emit(bytes, from: index)
            } else if count == 0 {
                closePipe(index)
                if exited && sources.isEmpty { finish(reportExit: true) }
                return
            } else if errno != EINTR {
                if errno != EAGAIN && errno != EWOULDBLOCK { closePipe(index) }
                return
            }
        }
    }

    private func emit(_ bytes: Data, from index: Int, flush: Bool = false) {
        pendingUTF8[index].append(bytes)
        let data = pendingUTF8[index]
        var end = data.count
        if !flush, end > 0 {
            var start = end - 1
            while start > 0 && data[start] & 0xC0 == 0x80 { start -= 1 }
            let first = data[start]
            let width = first & 0xF8 == 0xF0 ? 4 : first & 0xF0 == 0xE0 ? 3 : first & 0xE0 == 0xC0 ? 2 : 1
            if end - start < width { end = start }
        }
        guard end > 0 else { return }
        // Keep malformed program output visible using replacement characters.
        // swiftlint:disable:next optional_data_string_conversion
        let text = String(decoding: data.prefix(end), as: UTF8.self)
        pendingUTF8[index] = Data(data.dropFirst(end))
        continuation?.yield(index == 0 ? .message(text) : .error(text))
    }

    private func closePipe(_ index: Int) {
        emit(Data(), from: index, flush: true)
        sources.removeValue(forKey: index)?.cancel()
    }

    private func didExit() {
        guard !finished else { return }
        exited = true
        if sources.isEmpty {
            finish(reportExit: true)
        } else {
            // Normal commands finish at EOF. A descendant retaining a writer must
            // not retain the launcher, log, stream and read descriptors indefinitely.
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                guard !self.finished else { return }
                for index in Array(self.sources.keys) { self.readAvailable(index) }
                self.finish(reportExit: true)
            }
        }
    }

    private func cancel() {
        queue.async {
            guard !self.finished else { return }
            if self.process.isRunning { self.process.terminate() }
            self.finish(reportExit: false)
        }
    }

    private func finish(reportExit: Bool) {
        guard !finished else { return }
        for index in Array(sources.keys) { closePipe(index) }
        finished = true
        process.terminationHandler = nil
        for pipe in pipes { try? pipe.fileHandleForWriting.close() }
        // A pipe which failed before its source was created still needs closing.
        // Active sources close their read end in their cancellation handler.
        for index in pipes.indices where !observedPipes.contains(index) {
            try? pipes[index].fileHandleForReading.close()
        }
        try? log?.close()
        if reportExit {
            Logger.wineKit.info("Terminated \(self.name) with status \(self.process.terminationStatus)")
            continuation?.yield(.terminated(process))
        }
        continuation?.finish()
        continuation = nil
    }
}
