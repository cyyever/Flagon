//
//  RenameView.swift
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

struct RenameView: View {
    let title: Text
    var renameAction: (String) -> Void

    @PropertyState private var name: String = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    init(_ title: LocalizedStringKey, name: String, renameAction: @escaping (String) -> Void) {
        self.title = Text(title)
        self._name = PropertyState(initialValue: name)
        self.renameAction = renameAction
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("rename.name", text: $name)
                    .listRowBackground(FlagonTheme.cardFill(for: colorScheme))
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(FlagonCanvasBackground())
            .toolbarBackground(.hidden, for: .windowToolbar)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("create.cancel") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("rename.rename") {
                        submit()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isNameValid)
                }
            }
            .onSubmit {
                submit()
            }
        }
        .font(FlagonTheme.titleFont(size: 13, weight: .regular))
        .tint(FlagonTheme.goldAccent)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: ViewWidth.small)
    }

    var isNameValid: Bool {
        !name.isEmpty
    }

    func submit() {
        renameAction(name)
        dismiss()
    }
}
