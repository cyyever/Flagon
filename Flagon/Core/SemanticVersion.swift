// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

/// Lightweight semantic version matching the on-disk plist schema (`major`, `minor`, `patch`,
/// `preRelease`, `build`) used by `Metadata.plist`, `BottleVM.plist`, and `RuntimeManifest.plist`.
public struct SemanticVersion: Codable, Hashable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int
    public var preRelease: String
    public var build: String

    public init(
        _ major: Int,
        _ minor: Int,
        _ patch: Int,
        _ preRelease: String = "",
        _ build: String = ""
    ) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.preRelease = preRelease
        self.build = build
    }

    public var description: String {
        var result = "\(major).\(minor).\(patch)"
        if !preRelease.isEmpty { result += "-\(preRelease)" }
        if !build.isEmpty { result += "+\(build)" }
        return result
    }
}
