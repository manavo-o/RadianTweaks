import Foundation

enum SearchProvider: String, CaseIterable {
    case chatGPT = "ChatGPT"
    case google = "Google AI Mode"
    case claude = "Claude"
    case perplexity = "Perplexity"

    func address(_ prompt: String, chatGPTRequest: (String) -> String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let query = prompt.addingPercentEncoding(withAllowedCharacters: safe)!
        switch self {
        case .chatGPT: return chatGPTRequest(prompt)
        case .google: return "https://www.google.com/search?udm=50&q=\(query)"
        case .claude: return "https://claude.ai/new?q=\(query)"
        case .perplexity: return "https://www.perplexity.ai/search?q=\(query)"
        }
    }

    static func selected(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: "searchProvider") ?? "") ?? .chatGPT
    }
}
