import Foundation

private enum Mode { case search, iCloudTabs }
private class Model {
    var _mode = Mode.search
    var _siteSearch: String?
    var _text = "why?"
    var _hasExplicitSelection = false
}
private struct Field { var autocomplete: Model? }
private class Coordinator: NSObject { var parent = Field() }

@main struct Tests {
    static func main() {
        let suite = "com.radiantweaks.test.\(UUID().uuidString)"
        let settingsStore = UserDefaults(suiteName: suite)!
        defer { settingsStore.removePersistentDomain(forName: suite) }
        precondition(SearchProvider.selected(in: settingsStore) == .chatGPT)
        settingsStore.set(true, forKey: "searchPerplexity")
        precondition(SearchProvider.selected(in: settingsStore) == .perplexity)
        for provider in SearchProvider.allCases {
            settingsStore.set(provider.rawValue, forKey: "searchProvider")
            let target = Omnibox.replacement("why?", shift: false, option: false, defaults: settingsStore) { home, prompt in
                precondition(prompt == "why?")
                return home
            }
            precondition(target == (provider == .perplexity ? SearchRoute.perplexity("why?") : provider.home))
        }
        let coordinator = Coordinator(), model = Model()
        precondition(Omnibox.query(coordinator) == nil)
        coordinator.parent.autocomplete = model
        precondition(Omnibox.query(coordinator) == "why?")
        model._hasExplicitSelection = true
        precondition(Omnibox.query(coordinator) == nil)
        model._hasExplicitSelection = false
        model._siteSearch = "example"
        precondition(Omnibox.query(coordinator) == nil)
        model._siteSearch = nil
        model._mode = .iCloudTabs
        precondition(Omnibox.query(coordinator) == nil)

        for q in ["what is rust", "HOW fast", "weather?", "rust vs swift", "deOs this work", "what—now",
                  "Who’s there", "whyY me", "can’t I", "“Is 日本 open”", "tea vresus coffee", "howw fast"] {
            precondition(SearchRoute.decide(q) == .ai(q), q)
            precondition(SearchRoute.decide(q, shift: true) == .unchanged)
        }
        for q in ["the who", "docs", "can-opener", "what日本", "love is blind", "whatsapp", "why_not", "is ...",
                  "https://example.org/?why", "why.com/test?q=1", "localhost:3000/?x", "file:///why", "who@example.org?",
                  "can", "dose calculator", "why.test", "show", "", "!ai", "!g", "!w what is this"] {
            precondition(SearchRoute.decide(q) == .unchanged, q)
        }
        precondition(SearchRoute.decide(" !G\twhy? ") == .normal("why?"))
        precondition(SearchRoute.decide("!ai docs") == .ai("docs"))
        precondition(SearchRoute.decide("!ai docs", shift: true) == .normal("docs"))
        precondition(SearchRoute.decide("docs", option: true) == .ai("docs"))
        precondition(SearchRoute.decide("why?", shift: true, option: true) == .unchanged)
        precondition(SearchRoute.perplexity("a+b & #🦀") == "https://www.perplexity.ai/search?q=a%2Bb%20%26%20%23%F0%9F%A6%80")
        let settings = #"{"engine":"local","customEngines":[{"id":"local","name":"Local Router","address":"http://127.0.0.1:18765/?q=%s"}]}"#
        precondition(SearchRoute.usesLocalRouter(Data(settings.utf8)))
        precondition(!SearchRoute.usesLocalRouter(Data(settings.replacingOccurrences(of: "127.0.0.1", with: "example.org").utf8)))
        precondition(SearchRoute.decide("why?", shift: true, legacy: true) == .normal("why?"))
        precondition(SearchRoute.decide("rust docs", legacy: true) == .normal("rust docs"))
        precondition(SearchRoute.decide("example.org/?why", legacy: true) == .unchanged)
        precondition(SearchRoute.google("why?") == "https://www.google.com/search?q=why%3F")
        print("✓ Search routing and omnibox exclusions")
    }
}
