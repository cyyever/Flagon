//
//  SetupView.swift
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

import OSLog
import SwiftUI

struct SetupView: View {
    @PropertyState private var showRosetta: Bool = false
    @PropertyState private var wineInstalled = WineRuntime.isAvailable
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
                            wineInstalled = WineRuntime.isAvailable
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
