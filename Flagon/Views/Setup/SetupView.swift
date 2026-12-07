//
//  SetupView.swift
//  Whisky
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import OSLog
import SwiftUI

struct SetupView: View {
    @State private var showRosetta: Bool = false
    @State private var wineInstalled = WineInstaller.isWineInstalled()
    @Binding var showSetup: Bool

    var body: some View {
        NavigationStack {
            if wineInstalled {
                WelcomeView(showRosetta: $showRosetta, showSetup: $showSetup)
                    .navigationBarBackButtonHidden(true)
                    .navigationDestination(isPresented: $showRosetta) {
                        RosettaView(showSetup: $showSetup)
                    }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    Text("setup.wineMissing.title")
                        .font(FlagonTheme.titleFont(size: 22))
                    Text("setup.wineMissing.detail")
                        .font(FlagonTheme.captionFont())
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("setup.quit") { NSApplication.shared.terminate(nil) }
                            .keyboardShortcut(.cancelAction)
                        Spacer()
                        Button("setup.retry") {
                            wineInstalled = WineInstaller.isWineInstalled()
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(24)
                .frame(width: 420)
                .onAppear {
                    Logger.wineKit.error(
                        "Incomplete runtime; repair: cmake --build build/cmake --target all-stack"
                    )
                }
            }
        }
        .background(FlagonCanvasBackground())
        .font(FlagonTheme.titleFont(size: 13, weight: .regular))
        .tint(FlagonTheme.goldAccent)
        .interactiveDismissDisabled()
    }
}
