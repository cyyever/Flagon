// Copyright (c) 2026 cyy. All rights reserved.

import SwiftUI

struct SettingsView: View {
    @AppStorage("killOnTerminate") var killOnTerminate = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle("Stop apps when quitting Flagon", isOn: $killOnTerminate)
                .toggleStyle(.switch)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(FlagonTheme.cardFill(for: colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(FlagonTheme.cardBorder(for: colorScheme), lineWidth: 1)
                )
        }
        .padding(20)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        .background(FlagonCanvasBackground())
        .tint(FlagonTheme.goldAccent)
    }
}
