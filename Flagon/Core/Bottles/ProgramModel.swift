// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

@MainActor
public final class Program: Identifiable, Hashable {
    public nonisolated let url: URL
    public nonisolated let bottle: Bottle

    public var name: String { url.lastPathComponent }

    public init(url: URL, bottle: Bottle) {
        self.url = url
        self.bottle = bottle
    }

    public var pinned: Bool {
        get { bottle.pin(for: url) != nil }
        set {
            if newValue {
                pin()
            } else {
                bottle.unpin(url)
            }
        }
    }

    public func pin(name: String? = nil) {
        guard !pinned else { return }
        let title = name ?? url.deletingPathExtension().lastPathComponent
        bottle.settings.pins.append(PinnedProgram(name: title, url: url))
    }

    func renamePin(to title: String) {
        bottle.renamePin(for: url, to: title)
    }

    public struct ID: Hashable, Sendable {
        let bottleURL: URL
        let programURL: URL
    }

    public nonisolated var id: ID { ID(bottleURL: bottle.url, programURL: url) }

    public nonisolated static func == (lhs: Program, rhs: Program) -> Bool {
        lhs.id == rhs.id
    }

    public nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
