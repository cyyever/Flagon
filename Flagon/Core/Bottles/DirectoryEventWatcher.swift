//
//  DirectoryEventWatcher.swift
//  Flagon
//
//  This file is part of Flagon.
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

import CoreServices
import Foundation

/// Recursive FSEvents watcher delivering coalesced, directory-level batches on the main queue.
/// Directory granularity keeps bulk writes (game downloads, logs) to one event per directory
/// per latency window instead of one per file.
final class DirectoryEventWatcher: @unchecked Sendable {
    struct Batch {
        /// Directories whose contents changed, as reported by FSEvents (real paths).
        let directories: [String]
        /// A reliable list of changed directories is unavailable.
        let requiresRescan: Bool
    }

    private var stream: FSEventStreamRef?
    private var rescanTask: Task<Void, Error>?
    private let handler: @MainActor (Batch) -> Void

    init?(root: URL, latency: TimeInterval = 1, handler: @escaping @MainActor (Batch) -> Void) {
        self.handler = handler
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard
            let stream = FSEventStreamCreate(
                nil, Self.callback, &context, [root.path(percentEncoded: false)] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags
            )
        else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    /// Keep a bounded set of known paths up to date when FSEvents cannot start.
    init(rescanningEvery interval: Duration, handler: @escaping @MainActor (Batch) -> Void) {
        self.handler = handler
        rescanTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try await Task.sleep(for: interval, tolerance: interval / 10)
                self?.handler(Batch(directories: [], requiresRescan: true))
            }
        }
    }

    deinit {
        rescanTask?.cancel()
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private static let rescanFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
    )

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let watcher = Unmanaged<DirectoryEventWatcher>.fromOpaque(info).takeUnretainedValue()
        let directories = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String]) ?? []
        let requiresRescan = (0..<count).contains { flags[$0] & rescanFlags != 0 }
        let batch = Batch(directories: directories, requiresRescan: requiresRescan)
        // The stream is scheduled on the main dispatch queue.
        MainActor.assumeIsolated { watcher.handler(batch) }
    }
}
