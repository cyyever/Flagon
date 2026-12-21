// Copyright (c) 2026 cyy. All rights reserved.

import Foundation
import os.log

public extension Bundle {
    static var flagonBundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "dev.cyyever.Flagon"
    }
}

public extension Logger {
    static let wineKit = Logger(subsystem: Bundle.flagonBundleIdentifier, category: "Flagon")
}
