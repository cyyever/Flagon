//
//  Constants.swift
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

import CoreText
import Foundation
import SwiftUI

enum ViewWidth {
    static let small: Double = 400
}

/// Refined native macOS palette accented with Flagon's antique gilded-bronze tone.
enum FlagonTheme {
    /// Primary antique gilded-bronze accent.
    static let goldAccent = Color(red: 0.79, green: 0.63, blue: 0.34)

    /// Match the language selected by the app bundle, including macOS per-app language overrides.
    static var language: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }

    @MainActor
    private static let fontDescriptors: [String: CTFontDescriptor] = {
        let names = [
            "FlagonSeal", "FlagonLatinTitle", "FlagonLatinCaption", "FlagonChineseSC",
            "FlagonChineseTC", "FlagonJapanese", "FlagonKorean", "FlagonThai",
        ]
        return names.reduce(into: [:]) { descriptors, name in
            guard let url = Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts"),
                let data = try? Data(contentsOf: url),
                let descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData)
            else { return }
            // SwiftUI resolves weight and digit variants by name; register only for this process.
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            descriptors[name] = descriptor
        }
    }()

    private static var localizedFontName: String? {
        let locale = Locale(identifier: language)
        switch locale.language.languageCode?.identifier {
        case "zh": return locale.language.script?.identifier == "Hant" ? "FlagonChineseTC" : "FlagonChineseSC"
        case "ja": return "FlagonJapanese"
        case "ko": return "FlagonKorean"
        case "th": return "FlagonThai"
        default: return nil
        }
    }

    @MainActor
    private static let titleDescriptor = textDescriptor(latinFont: "FlagonLatinTitle")

    @MainActor
    private static let captionDescriptor = textDescriptor(latinFont: "FlagonLatinCaption")

    /// Keep the language's own CJK glyph forms, then fall back for user-entered names outside the UI subset.
    @MainActor
    private static func textDescriptor(latinFont: String) -> CTFontDescriptor {
        let system = NSFont.systemFont(ofSize: 13)
        let serif =
            system.fontDescriptor.withDesign(.serif)
            .flatMap { NSFont(descriptor: $0, size: 13) } ?? system
        var cascade = [CTFontDescriptor]()
        if let name = localizedFontName, let descriptor = fontDescriptors[name] {
            cascade.append(descriptor)
        }
        if let descriptor = fontDescriptors[latinFont] {
            cascade.append(descriptor)
        }
        cascade.append(CTFontCopyFontDescriptor(serif as CTFont))
        let defaultCascade = CTFontCopyDefaultCascadeListForLanguages(serif as CTFont, [language] as CFArray)
        if let defaults = defaultCascade as? [CTFontDescriptor] {
            cascade.append(contentsOf: defaults)
        }
        let primary = cascade.removeFirst()
        return CTFontDescriptorCreateCopyWithAttributes(
            primary,
            [kCTFontCascadeListAttribute: cascade, kCTFontLanguagesAttribute: [language]] as CFDictionary
        )
    }

    @MainActor
    static func sealFont(size: CGFloat) -> Font {
        if let descriptor = fontDescriptors["FlagonSeal"] {
            return Font(CTFontCreateWithFontDescriptor(descriptor, size, nil))
        }
        return .system(size: size, weight: .regular, design: .serif)
    }

    @MainActor
    static func titleFont(size: CGFloat = 15, weight: Font.Weight = .semibold) -> Font {
        Font(CTFontCreateWithFontDescriptor(titleDescriptor, size, nil)).weight(weight)
    }

    @MainActor
    static func captionFont(size: CGFloat = 12.5) -> Font {
        Font(captionNSFont(size: size))
    }

    @MainActor
    static func captionNSFont(size: CGFloat) -> NSFont {
        CTFontCreateWithFontDescriptor(captionDescriptor, size, nil) as NSFont
    }

    static func gold(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.85, green: 0.69, blue: 0.39)
            : Color(red: 0.42, green: 0.30, blue: 0.12)
    }

    static func colophon(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.86, green: 0.72, blue: 0.44).opacity(0.72)
            : Color(red: 0.32, green: 0.23, blue: 0.10).opacity(0.88)
    }

    static func cardFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.07)
            : Color.white
    }

    /// Warm gilded-amber surface tint distinguishing a running app card from idle cards.
    static func runningCardFill(for scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color(red: 0.72, green: 0.50, blue: 0.16).opacity(0.28),
                    Color(red: 0.34, green: 0.22, blue: 0.07).opacity(0.22),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [
                    Color(red: 0.99, green: 0.95, blue: 0.85),
                    Color(red: 0.95, green: 0.87, blue: 0.69),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    /// Distinct luminous icon platter background shown behind the app icon while running.
    static func runningIconFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.88, green: 0.66, blue: 0.24).opacity(0.28)
            : Color(red: 0.84, green: 0.60, blue: 0.16).opacity(0.22)
    }

    static func cardBorder(for scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color.white.opacity(0.14),
                    Color.white.opacity(0.05),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            return LinearGradient(
                colors: [
                    Color.black.opacity(0.09),
                    Color.black.opacity(0.07),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    static func trayFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.03)
            : Color.white.opacity(0.45)
    }

    static func trayBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.16)
    }

    static func statusFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.07)
            : Color.white.opacity(0.95)
    }
}

/// Clean native macOS translucent window background with clear light-mode canvas separation.
struct FlagonCanvasBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            if colorScheme == .dark {
                Rectangle()
                    .fill(.regularMaterial)
            } else {
                Color(nsColor: .windowBackgroundColor)
                    .overlay(Color.black.opacity(0.03))
            }

            RadialGradient(
                colors: [
                    FlagonTheme.gold(for: colorScheme).opacity(colorScheme == .dark ? 0.05 : 0.06),
                    .clear,
                ],
                center: .init(x: 0.5, y: 0.0),
                startRadius: 10,
                endRadius: 420
            )
        }
        .ignoresSafeArea()
    }
}
