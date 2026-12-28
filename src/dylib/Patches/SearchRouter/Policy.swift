import Foundation

enum SearchRoute: Equatable {
    case unchanged, normal(String), ai(String)

    // Router's reviewed misspellings. General edit distance also matches "show" and "docs".
    private static let keywords: Set<String> = {
        var words = Set("""
        what waht whta hwat wht wat wha whst how hwo ohw hiw hpw why wyh whu
        does deos doea doez vs versus versu verss verus vesus vrsus vresus vesrus veruss verssu
        """.split(whereSeparator: \.isWhitespace).map(String.init))
        for word in ["what", "how", "why", "does", "versus"] {
            for index in word.indices {
                var doubled = word
                doubled.insert(word[index], at: index)
                words.insert(doubled)
            }
        }
        return words
    }()

    private static let starter = try! NSRegularExpression(pattern:
        #"^[^\p{L}\p{N}_]*(?:(?:who|whom|whose|where|when|which|can|could|would|should|will|shall|may|might|must|am|is|are|was|were|do|did|has|have|had)(?:['’](?:s|re|d|ll|ve))?|(?:can|couldn|wouldn|shouldn|won|mustn|isn|aren|wasn|weren|don|didn|doesn|hasn|haven|hadn)['’]t)\s+.*[\p{L}\p{N}]"#)

    static func decide(_ input: String, shift: Bool = false, option: Bool = false, legacy: Bool = false) -> Self {
        let query = input.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard let first = query.split(maxSplits: 1, whereSeparator: \.isWhitespace).first else { return .unchanged }
        let prefix = first.lowercased()
        if ["!g", "!ai"].contains(prefix) {
            let rest = query.dropFirst(first.count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { return .unchanged }
            return shift || prefix == "!g" ? .normal(rest) : .ai(rest)
        }
        // A time or abbreviation can start a question ("12:30 what is open?").
        let singleToken = first.count == query.count
        let abbreviation = !singleToken && prefix.hasSuffix(".")
        // Even with the legacy search engine, never rewrite an address as a search.
        guard !prefix.hasPrefix("!"), !prefix.contains("@"), !prefix.contains("://"),
              prefix.range(of: #"^(?:/|\.{1,2}/|~[\w.-]*/|[a-z][a-z0-9+.-]*:.|javascript:)"#, options: .regularExpression) == nil,
              abbreviation || prefix.range(of: #"^(?:localhost|[\w-]+(?:\.[\w-]+)+|\[[a-f0-9:.]+(?:%[\w.-]+)?\])\.?(?:[/:?#\\]|$)"#, options: .regularExpression) == nil,
              !singleToken || prefix.range(of: #"^[\w-]+:\d{1,5}(?:[/?#\\]|$)"#, options: .regularExpression) == nil
        else { return .unchanged }
        if shift { return .normal(query) }
        if option { return .ai(query) }
        let normal: Self = legacy ? .normal(query) : .unchanged
        let lower = query.lowercased()
        if lower.contains("?") || starter.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil ||
            lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).contains(where: { keywords.contains(String($0)) }) {
            return .ai(query)
        }
        return normal
    }

    static func usesLocalRouter(_ data: Data?) -> Bool {
        guard let data, let preferences = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let selected = preferences["engine"] as? String,
              let engines = preferences["customEngines"] as? [[String: Any]],
              let engine = engines.first(where: { $0["id"] as? String == selected }),
              engine["name"] as? String == "Local Router", let address = engine["address"] as? String
        else { return false }
        return address.range(of: #"^http://(127\.0\.0\.1|localhost):[0-9]+/\?q=%s$"#, options: .regularExpression) != nil
    }

    static func google(_ query: String) -> String {
        "https://www.google.com/search?q=" + encoded(query)
    }

    static func perplexity(_ prompt: String) -> String {
        "https://www.perplexity.ai/search?q=" + encoded(prompt)
    }

    private static func encoded(_ prompt: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return prompt.addingPercentEncoding(withAllowedCharacters: safe)!
    }
}
