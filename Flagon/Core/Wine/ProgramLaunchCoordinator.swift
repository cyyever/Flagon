//
//  ProgramLaunchCoordinator.swift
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

/// Serializes a bottle's preparation and launch as one operation. Repeated clicks
/// on the same program coalesce; distinct programs wait their turn. Steam also
/// shares one queue across bottles because its instance check is global.
actor ProgramLaunchCoordinator {
    static let shared = ProgramLaunchCoordinator()

    private struct Key: Hashable {
        let bottle: String
        let program: String
    }

    private struct Pending {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var requested: Set<Key> = []
    private var bottles: [String: Pending] = [:]
    private var steam: Pending?

    func run(
        bottle: URL, program: URL, steam isSteam: Bool,
        operation: @escaping @Sendable () async -> Void
    ) async {
        let key = Key(
            bottle: bottle.resolvingSymlinksInPath().standardizedFileURL.path,
            program: program.resolvingSymlinksInPath().standardizedFileURL.path
        )
        guard requested.insert(key).inserted else { return }
        let previousBottle = bottles[key.bottle]?.task
        let previousSteam = isSteam ? steam?.task : nil
        let id = UUID()
        let task = Task {
            await previousBottle?.value
            await previousSteam?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
        let pending = Pending(id: id, task: task)
        bottles[key.bottle] = pending
        if isSteam { steam = pending }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        requested.remove(key)
        if bottles[key.bottle]?.id == id { bottles.removeValue(forKey: key.bottle) }
        if steam?.id == id { steam = nil }
    }
}
