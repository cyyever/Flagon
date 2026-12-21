// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

struct ProgramFile: Equatable, Sendable {
    enum Kind: String, CaseIterable {
        case exe, msi, bat
    }

    let url: URL
    let kind: Kind

    init?(_ url: URL) {
        guard url.isFileURL, let kind = Kind(rawValue: url.pathExtension.lowercased()),
            BottlePaths.isRegularFile(url)
        else { return nil }
        self.url = url
        self.kind = kind
    }

    var name: String { url.deletingPathExtension().lastPathComponent }

    private var shouldPin: Bool {
        guard kind == .exe else { return false }
        let stem = name.lowercased()
        return !["setup", "install", "patch", "update", "unins"].contains(where: stem.contains)
    }

    @MainActor
    func prepare(in bottle: Bottle) -> Program {
        bottle.refreshProgramLibrary()
        let program = Program(url: url, bottle: bottle)
        if shouldPin { program.pin(name: name) }
        return program
    }
}

/// Keep the current request in the queue until bottle selection completes.
/// Opening the same file twice during setup must not create two bottles.
struct ProgramOpenQueue {
    private var requests: [ProgramFile] = []

    mutating func enqueue(_ file: ProgramFile) {
        if !requests.contains(file) { requests.append(file) }
    }

    func next(whenReady ready: Bool) -> ProgramFile? {
        ready ? requests.first : nil
    }

    mutating func finish(_ file: ProgramFile) {
        guard requests.first == file else { return }
        requests.removeFirst()
    }
}
