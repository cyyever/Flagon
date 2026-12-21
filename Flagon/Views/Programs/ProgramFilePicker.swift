// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import UniformTypeIdentifiers

extension ProgramFile {
    @MainActor
    static func choose(in directory: URL? = nil, onSelection: @escaping @MainActor (ProgramFile) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Kind.allCases.compactMap { UTType(filenameExtension: $0.rawValue) }
        if let directory, FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            panel.directoryURL = directory
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url, let file = ProgramFile(url) else { return }
            onSelection(file)
        }
    }
}
