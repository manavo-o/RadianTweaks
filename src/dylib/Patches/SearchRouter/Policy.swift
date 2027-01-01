import Foundation

enum SearchRoute: Equatable {
    case unchanged, normal(String), ai(String)

    // Keep bare conversions and job-listing lookups in the search engine.
    // Questions and explicit AI requests still follow the usual routing rules.
    private static let conversion: NSRegularExpression = {
        let unit = #"(?:kg|lbs?|oz|g|mg|km|mi|ft|cm|m|mm|[kmgt]i?b|utc|gmt|[pecm][sd]t|(?:sq|square)\s+(?:ft|feet|meters?|metres?|m|yards?)|mpg|l/100km)"#
        return try! NSRegularExpression(
            pattern: #"^(?:\d+(?:[.,:]\d+)?\s*(?:[ap]m\s+)?)?"# + unit + #"\s+(?:to|in)\s+"# + unit + #"$"#,
            options: .caseInsensitive)
    }()

    private static func prefersWeb(_ query: String) -> Bool {
        guard query.utf8.count <= 100 else { return false }
        if conversion.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)) != nil { return true }
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard words.count <= 7, words.contains("jobs"), !query.contains("?"),
              let first = words.first,
              !["what", "why", "how", "can", "are", "do", "which", "explain", "compare", "list"].contains(first)
        else { return false }
        return words.contains("saved") || words.contains("remote") || words.contains("hybrid")
    }

    static func decide(_ input: String, shift: Bool = false, option: Bool = false, automatic: Bool = false) -> Self {
        let query = input.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard let first = query.split(maxSplits: 1, whereSeparator: \.isWhitespace).first else { return .unchanged }
        let prefix = first.lowercased()
        if prefix == "!ai" || (automatic && prefix == "!g") {
            let rest = query.dropFirst(first.count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { return .unchanged }
            return shift || prefix == "!g" ? .normal(rest) : .ai(rest)
        }
        guard automatic || option else { return .unchanged }
        // A time or abbreviation can start a question ("12:30 what is open?").
        let singleToken = first.count == query.count
        let abbreviation = !singleToken && prefix.hasSuffix(".")
        // Never rewrite an address as a search.
        guard !prefix.hasPrefix("!"), !prefix.contains("@"), !prefix.contains("://"),
              prefix.range(of: #"^(?:/|\.{1,2}/|~[\w.-]*/|[a-z][a-z0-9+.-]*:.|javascript:)"#, options: .regularExpression) == nil,
              abbreviation || prefix.range(of: #"^(?:localhost|[\w-]+(?:\.[\w-]+)+|\[[a-f0-9:.]+(?:%[\w.-]+)?\])\.?(?:[/:?#\\]|$)"#, options: .regularExpression) == nil,
              !singleToken || prefix.range(of: #"^[\w-]+:\d{1,5}(?:[/?#\\]|$)"#, options: .regularExpression) == nil
        else { return .unchanged }
        if shift { return .normal(query) }
        if option { return .ai(query) }
        if (!singleToken || query.hasSuffix("?")) && SearchIntent.predict(query) && !prefersWeb(query) {
            return .ai(query)
        }
        return .unchanged
    }
}
