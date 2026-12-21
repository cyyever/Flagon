// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

/// File identity shared by bottle routing, platform discovery and explicit pins.
enum BottlePaths {
    static func components(_ url: URL) -> [String] {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    }

    static func identity(_ url: URL) -> String {
        NSString.path(withComponents: components(url))
    }

    static func contains(_ file: URL, in directory: URL) -> Bool {
        file.isFileURL && components(file).starts(with: components(directory))
    }

    static func isRegularFile(_ url: URL) -> Bool {
        // URL resource values may remain cached after an installer removes a file.
        (try? FileManager.default.attributesOfItem(atPath: identity(url))[.type] as? FileAttributeType) == .typeRegular
    }
}
