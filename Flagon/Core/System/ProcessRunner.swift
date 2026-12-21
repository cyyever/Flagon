// Copyright (c) 2026 cyy. All rights reserved.

import Foundation
import os.log

public enum ProcessOutput: Hashable, @unchecked Sendable {
    case started(Process)
    case message(String)
    case error(String)
    case terminated(Process)
}

public extension Process {
    func runStream(name: String, fileHandle: FileHandle?) throws -> AsyncStream<ProcessOutput> {
        let executablePath = executableURL?.path(percentEncoded: false) ?? "<unknown>"
        let args = arguments?.joined(separator: " ") ?? ""
        let workingDir = currentDirectoryURL?.path(percentEncoded: false) ?? "<default>"
        let envSummary = environment?
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ") ?? ""

        Logger.wineKit.info(
            "Launching process '\(name, privacy: .public)': \(executablePath, privacy: .public) \(args, privacy: .public) (cwd: \(workingDir, privacy: .public), env: \(envSummary, privacy: .public))"
        )

        fileHandle?.writeInfo(for: self)
        return try ProcessStream(process: self, name: name, log: fileHandle).run()
    }
}
