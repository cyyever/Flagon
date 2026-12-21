// Copyright (c) 2026 cyy. All rights reserved.

import Foundation

public enum ProgramLocale: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto
    case german = "de_DE"
    case english = "en_US"
    case spanish = "es_ES"
    case french = "fr_FR"
    case italian = "it_IT"
    case japanese = "ja_JP"
    case korean = "ko_KR"
    case russian = "ru_RU"
    case ukrainian = "uk_UA"
    case thai = "th_TH"
    case chineseSimplified = "zh_Hans"
    case chineseTraditional = "zh_Hant"

    public var id: Self { self }

    var displayName: String {
        guard self != .auto else { return String(localized: "locale.auto") }
        let native = Locale(identifier: rawValue)
        let language = native.language.languageCode?.identifier ?? rawValue
        let label = native.localizedString(forIdentifier: language == "zh" ? rawValue : language)
        return label?.capitalized(with: native) ?? rawValue
    }

    var launchEnvironment: [String: String] {
        let locale: String
        switch self {
        case .auto: return [:]
        case .chineseSimplified: locale = "zh_CN"
        case .chineseTraditional: locale = "zh_TW"
        default: locale = rawValue
        }
        return ["LC_ALL": locale + ".UTF-8"]
    }
}
