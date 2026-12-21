// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

/// Consumers can retain events without keeping a subprocess or its pipes alive.
enum ProcessEvent: Sendable {
    enum Channel: Sendable {
        case stdout, stderr
    }

    case started(pid: Int32)
    case output(Channel, String)
    case finished(ProcessExit)
}

enum ProcessExit: Sendable, Equatable {
    case exited(Int32)
    case signalled(Int32)

    init(_ completed: Process) {
        let status = completed.terminationStatus
        self = completed.terminationReason == .uncaughtSignal ? .signalled(status) : .exited(status)
    }
}
