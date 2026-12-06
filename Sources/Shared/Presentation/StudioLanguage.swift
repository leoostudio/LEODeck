import Foundation

enum StudioLanguage: String, CaseIterable, Identifiable {
    case system
    case simplifiedChinese
    case english

    static let defaultsKey = "studioLanguage"
    var id: Self { self }

    static var preference: Self {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .system
    }

    func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> Self {
        guard self == .system else { return self }
        for identifier in preferredLanguages {
            switch Locale(identifier: identifier).language.languageCode?.identifier {
            case "zh": return .simplifiedChinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }

    var locale: Locale {
        Locale(identifier: resolved() == .simplifiedChinese ? "zh-Hans" : "en")
    }

    var label: String {
        switch self {
        case .system: studioText("跟随系统")
        case .simplifiedChinese: "简体中文"
        case .english: "English"
        }
    }
}

struct StudioMessage: ExpressibleByStringInterpolation {
    private let key: String
    private let arguments: [String]

    init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key
        arguments = stringInterpolation.arguments
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var key = ""
        fileprivate var arguments: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            arguments.reserveCapacity(interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) { key += literal }

        mutating func appendInterpolation<Value>(_ value: Value) {
            arguments.append(String(describing: value))
            key += "{\(arguments.count)}"
        }
    }

    fileprivate func localized(language: StudioLanguage = .preference) -> String {
        let template = StudioTranslations.lookup(key, language: language)
        guard !arguments.isEmpty else { return template }
        let output = NSMutableString(string: template)
        let fullRange = NSRange(template.startIndex..<template.endIndex, in: template)
        for match in StudioTranslations.placeholders.matches(in: template, range: fullRange).reversed() {
            if let digits = Range(match.range(at: 1), in: template),
               let position = Int(template[digits]), arguments.indices.contains(position - 1) {
                output.replaceCharacters(in: match.range, with: arguments[position - 1])
            }
        }
        return output as String
    }
}

enum StudioTranslations {
    fileprivate static let placeholders = try! NSRegularExpression(pattern: #"\{([1-9][0-9]*)\}"#)
    private static let english: [String: String] = {
        guard let file = Bundle.main.url(forResource: "StudioEnglish", withExtension: "json"),
              let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }()

    static func lookup(_ key: String, language: StudioLanguage = .preference) -> String {
        guard language.resolved() == .english else { return key }
        return english[key] ?? key
    }
}

func studioText(_ message: StudioMessage) -> String { message.localized() }

func studioText(_ message: StudioMessage, language: StudioLanguage) -> String { message.localized(language: language) }
