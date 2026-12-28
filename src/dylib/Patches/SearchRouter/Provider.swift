import Foundation

enum SearchProvider: String, CaseIterable {
    case chatGPT = "ChatGPT"
    case gemini = "Gemini"
    case claude = "Claude"
    case perplexity = "Perplexity"

    var home: String {
        switch self {
        case .chatGPT: return "https://chatgpt.com/"
        case .gemini: return "https://gemini.google.com/app"
        case .claude: return "https://claude.ai/new"
        case .perplexity: return "https://www.perplexity.ai/"
        }
    }

    static func selected(in defaults: UserDefaults) -> Self {
        if let name = defaults.string(forKey: "searchProvider"), let provider = Self(rawValue: name) { return provider }
        return defaults.bool(forKey: "searchPerplexity") ? .perplexity : .chatGPT
    }
}
