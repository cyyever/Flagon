//
//  ProgramMenuView.swift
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

import SwiftUI

struct ProgramMenuView: View {
    @ObservedObject var program: Program
    @Binding var path: NavigationPath
    var pinName: String?

    var body: some View {
        Button("program.config", systemImage: "gearshape") {
            path.append(program)
        }
        .labelStyle(.titleAndIcon)

        if program.pinned {
            Button("button.unpin", systemImage: "pin.slash") {
                program.pinned = false
            }
            .labelStyle(.titleAndIcon)
        } else {
            Button("button.pin", systemImage: "pin") {
                program.pin(name: pinName)
            }
            .labelStyle(.titleAndIcon)
        }
    }
}
