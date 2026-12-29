import Foundation

enum SearchIntent {
    // Same binary features at build time and on Return. Distinguish "vs code" from "a vs b".
    static func features(_ query: String) -> [String] {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard let first = words.first, let last = words.last else { return [] }
        var keys = ["@", "^" + first, "$" + last, "length=\(min(words.count, 9))"]
        keys.append(contentsOf: words.map(String.init))
        if words.count > 1 {
            keys.append("^" + first + " " + words[1])
            for (left, right) in zip(words, words.dropFirst()) {
                keys.append("\(left) \(right)")
            }
        }
        // Numbers and query length help distinguish product lookups from requests.
        if query.contains(where: \.isNumber) { keys.append("#") }
        if words.count >= 8 { keys.append("8+") }
        if words.count >= 12 { keys.append("12+") }
        if query.hasSuffix("?") { keys.append(words.count == 1 ? "^?" : "?") }
        return Set(keys).sorted()
    }

    #if !TRAINING
    static func predict(_ query: String) -> Bool {
        // Weights are in hundredths of a logit. Favor web search near the boundary.
        guard query.utf8.count <= 2048 else { return false }
        return features(query).reduce(0) { $0 + weights[$1, default: 0] } >= 20
    }
    #endif
}
