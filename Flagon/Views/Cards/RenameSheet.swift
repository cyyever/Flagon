// Copyright (c) 2026 cyy. All rights reserved.

import SwiftUI

struct RenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @PropertyState private var draft: String
    private let onSave: (String) -> Void

    init(currentName: String, onSave: @escaping (String) -> Void) {
        _draft = PropertyState(initialValue: currentName)
        self.onSave = onSave
    }

    var body: some View {
        let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 16) {
            Text("rename.pin.title")
                .font(FlagonTheme.titleFont(size: 17, weight: .semibold))

            TextField("rename.name", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($editing)

            HStack {
                Spacer()
                Button("create.cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("rename.rename") {
                    onSave(title)
                    dismiss()
                }
                .disabled(title.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 400)
        .font(FlagonTheme.titleFont(size: 13, weight: .regular))
        .background(FlagonCanvasBackground())
        .tint(FlagonTheme.goldAccent)
        .onAppear { editing = true }
    }
}
