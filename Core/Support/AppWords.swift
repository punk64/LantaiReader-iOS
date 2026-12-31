import Foundation

enum AppWords {
    static var fixtureRun: UUID? {
        #if DEBUG && targetEnvironment(simulator)
        guard let raw = ProcessInfo.processInfo.environment["M6_RUN"] else { return nil }
        guard let run = UUID(uuidString: raw) else {
            preconditionFailure("Invalid fixture preference domain")
        }
        return run
        #else
        return nil
        #endif
    }

    static let preferences = preferences(for: fixtureRun)

    static func preferences(for id: UUID?) -> UserDefaults {
        guard let id else { return .standard }
        // A failed fixture domain must never fall back to the user's settings.
        guard let suite = UserDefaults(suiteName: "local.lantai.ui." + id.uuidString) else {
            preconditionFailure("Cannot create isolated preferences")
        }
        return suite
    }

    static var language: String { preferences.string(forKey: "language") ?? "zh-Hans" }
    static var locale: Locale { Locale(identifier: language) }
    static let bundles: [String: Bundle] = {
        var result = [String: Bundle]()
        for lang in ["zh-Hans", "ja", "en"] {
            if let path = Bundle.main.path(forResource: lang, ofType: "lproj") {
                result[lang] = Bundle(path: path)
            }
        }
        return result
    }()

    static func instant(_ raw: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions.insert(.withFractionalSeconds)
        return parser.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }

    static func date(_ raw: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let value = parser.date(from: raw) else { return raw }
        return value.formatted(.dateTime.locale(locale).year().month().day())
    }

    static func format(_ template: String, _ values: [Any], locale: Locale) -> String {
        let parts = template.components(separatedBy: "#")
        guard parts.count == values.count + 1 else { return template }
        var result = parts[0]
        for (value, part) in zip(values, parts.dropFirst()) {
            var suffix = part
            if let number = value as? NSNumber {
                let formatter = NumberFormatter()
                formatter.locale = locale
                formatter.numberStyle = .decimal
                formatter.maximumFractionDigits = 2
                formatter.usesGroupingSeparator = false
                result += formatter.string(from: number) ?? number.stringValue
                if number.intValue == 1, locale.language.languageCode == "en" {
                    for plural in [
                        " books", " damaged or restricted copies", " copies", " pages", " volumes",
                        " characters",
                    ] where part.hasPrefix(plural) {
                        suffix =
                            (plural.hasSuffix("copies")
                                ? String(plural.dropLast(3)) + "y" : String(plural.dropLast()))
                            + part.dropFirst(plural.count)
                    }
                }
            } else {
                result += String(describing: value)
            }
            result += suffix
        }
        return result
    }
}

func tr(_ key: String, _ values: Any...) -> String {
    let template =
        AppWords.bundles[AppWords.language]?.localizedString(forKey: key, value: key, table: nil) ?? key
    return AppWords.format(template, values, locale: AppWords.locale)
}
