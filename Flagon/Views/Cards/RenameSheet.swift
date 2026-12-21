// Copyright (c) 2026 cyy. All rights reserved.

import SwiftUI

struct RenameView: View {
    private let title: LocalizedStringKey
    private let renameAction: (String) -> Void

    @PropertyState private var name: String
    @Environment(\.dismiss) private var dismiss

    init(_ title: LocalizedStringKey, name: String, renameAction: @escaping (String) -> Void) {
        self.title = title
        self._name = PropertyState(initialValue: name)
        self.renameAction = renameAction
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("rename.name", text: $name)
                    .onSubmit(submit)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .navigationTitle(Text(title))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("create.cancel") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("rename.rename", action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(name.isEmpty)
                }
            }
            .background(FlagonCanvasBackground())
            .toolbarBackground(.hidden, for: .windowToolbar)
        }
        .font(FlagonTheme.titleFont(size: 13, weight: .regular))
        .tint(FlagonTheme.goldAccent)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 400)
    }

    private func submit() {
        guard !name.isEmpty else { return }
        renameAction(name)
        dismiss()
    }
}
