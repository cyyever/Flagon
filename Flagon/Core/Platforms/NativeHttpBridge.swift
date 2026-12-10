//
//  NativeHttpBridge.swift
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
import Synchronization

/// Thin Swift bridge to `runtime/http` (`libflagon_http.a`). Keeps all HTTP
/// transport, Range chunking, retries, and `.part`/`.resume` persistence in C++.
enum NativeHttpBridge {
    private struct SpeedTracker {
        var lastTime: Double = CFAbsoluteTimeGetCurrent()
        var lastBytes: Int64 = 0
        var emaBytesPerSec: Double = 0
    }

    private final class CallbackBox: @unchecked Sendable {
        let displayName: String
        let onStatus: (@Sendable (String, Double?) -> Void)?
        let cancelled = Mutex<Bool>(false)
        let speed = Mutex<SpeedTracker>(SpeedTracker())

        init(displayName: String, onStatus: (@Sendable (String, Double?) -> Void)?) {
            self.displayName = displayName
            self.onStatus = onStatus
        }

        func markCancelled() {
            cancelled.withLock { $0 = true }
        }

        func isCancelled() -> Bool {
            cancelled.withLock { $0 }
        }

        func reportProgress(downloaded: Int64, total: Int64) {
            guard let onStatus else { return }
            let speedSuffix = formattedSpeed(downloaded: downloaded).map { " · \($0)" } ?? ""
            if total > 0 {
                let doneMB = Double(downloaded) / (1024 * 1024)
                let totalMB = Double(total) / (1024 * 1024)
                let fraction = min(1.0, max(0.0, Double(downloaded) / Double(total)))
                onStatus(
                    String(format: "%.0f / %.0f MB%@", doneMB, totalMB, speedSuffix),
                    fraction
                )
            } else {
                let doneMB = Double(downloaded) / (1024 * 1024)
                onStatus(
                    String(format: "%.1f MB%@", doneMB, speedSuffix),
                    nil
                )
            }
        }

        func formattedSpeed(downloaded: Int64) -> String? {
            let rate: Double = speed.withLock { state in
                let now = CFAbsoluteTimeGetCurrent()
                let elapsed = now - state.lastTime
                if elapsed >= 0.25 && downloaded >= state.lastBytes {
                    let instant = Double(downloaded - state.lastBytes) / elapsed
                    state.emaBytesPerSec =
                        state.emaBytesPerSec > 0
                        ? state.emaBytesPerSec * 0.65 + instant * 0.35
                        : instant
                    state.lastTime = now
                    state.lastBytes = downloaded
                }
                return state.emaBytesPerSec
            }
            guard rate >= 1024 else { return nil }
            if rate >= 1024 * 1024 {
                return String(format: "%.1f MB/s", rate / (1024 * 1024))
            }
            return String(format: "%.0f KB/s", rate / 1024)
        }
    }

    static func download(
        from url: URL,
        to dest: URL,
        displayName: String,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws {
        let box = CallbackBox(displayName: displayName, onStatus: onStatus)
        let urlString = url.absoluteString
        let destPath = dest.path(percentEncoded: false)

        let result: FlagonHttpResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let retained = Unmanaged.passRetained(box)
                    defer { retained.release() }

                    var opts = FlagonHttpDownloadOptions()
                    flagon_http_default_options(&opts)
                    opts.user_data = retained.toOpaque()
                    opts.on_progress = { downloaded, total, userData in
                        guard let userData else { return }
                        let ctx = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                        ctx.reportProgress(downloaded: downloaded, total: total)
                    }
                    opts.is_cancelled = { userData in
                        guard let userData else { return false }
                        let ctx = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                        return ctx.isCancelled()
                    }

                    let res = urlString.withCString { cURL in
                        destPath.withCString { cDest in
                            flagon_http_download(cURL, cDest, &opts)
                        }
                    }
                    continuation.resume(returning: res)
                }
            }
        } onCancel: {
            box.markCancelled()
        }

        switch result.status {
        case FLAGON_HTTP_OK:
            return
        case FLAGON_HTTP_ERR_CANCELLED:
            throw CancellationError()
        case FLAGON_HTTP_ERR_HTTP_STATUS:
            throw GamingPlatformError.badResponse(platform: displayName, status: Int(result.http_code))
        case FLAGON_HTTP_ERR_CORRUPT:
            throw GamingPlatformError.corruptDownload(platform: displayName)
        default:
            let message = withUnsafePointer(to: result.error_message) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            throw GamingPlatformError.transferFailed(platform: displayName, detail: message)
        }
    }
}
