//
//  RosettaView.swift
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

struct RosettaView: View {
    @Environment(\.colorScheme) private var colorScheme
    @PropertyState private var installing: Bool = true
    @PropertyState private var successful: Bool = true
    @Binding var showSetup: Bool

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text("setup.rosetta")
                    .font(FlagonTheme.titleFont(size: 22))
                Text("setup.rosetta.subtitle")
                    .font(FlagonTheme.captionFont(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Group {
                if installing {
                    ProgressView()
                        .scaleEffect(1.5)
                } else {
                    if successful {
                        Image(systemName: "checkmark.circle")
                            .resizable()
                            .foregroundStyle(FlagonTheme.gold(for: colorScheme))
                            .frame(width: 64, height: 64)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "xmark.circle")
                                .resizable()
                                .foregroundStyle(.red.opacity(0.85))
                                .frame(width: 64, height: 64)
                            Text("setup.rosetta.fail")
                                .font(FlagonTheme.captionFont(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer()
            HStack {
                if !successful {
                    Button("setup.quit") {
                        exit(0)
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("setup.retry") {
                        installing = true
                        successful = true

                        Task.detached {
                            await checkOrInstall()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 420, height: 270)
        .onAppear {
            Task.detached {
                await checkOrInstall()
            }
        }
    }

    func checkOrInstall() async {
        do {
            successful = try await Rosetta2.installRosetta()
            installing = false
            guard successful, Rosetta2.isRosettaInstalled else {
                successful = false
                return
            }
            try await Task.sleep(for: .seconds(2))
            proceed()
        } catch {
            successful = false
            installing = false
        }
    }

    @MainActor
    func proceed() {
        showSetup = false
    }
}
