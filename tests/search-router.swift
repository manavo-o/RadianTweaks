import Foundation

private enum Mode { case search, iCloudTabs }
private enum Kind { case search, url, bookmark, history, openTab, savedTab, completion }
private struct Row { let kind: Kind }
private struct Inputs { let text: String }
private class Model {
    var _presentation = "suggestions"
    var _selection = 0
    var suggestionCache: (inputs: Inputs, value: [Row])? = (Inputs(text: "why?"), [Row(kind: .search)])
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
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        coordinator.parent.autocomplete = model
        precondition(Omnibox.query(coordinator, editorText: "why?") == "why?")
        for (prefix, address) in [("comm", "commonapp.org/"), ("what", "whatsapp.com/"), ("how", "howtogeek.com/")] {
            model._text = prefix
            model.suggestionCache = (Inputs(text: prefix), [Row(kind: .search)])
            precondition(Omnibox.query(coordinator, editorText: address) == nil)
            precondition(Omnibox.query(coordinator, editorText: prefix) == prefix)
        }
        model._text = "why?"
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil) // stale cache
        for kind in [Kind.url, .bookmark, .history, .openTab, .savedTab, .completion] {
            model.suggestionCache = (Inputs(text: "why?"), [Row(kind: kind)])
            precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        }
        model.suggestionCache = nil
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        model.suggestionCache = (Inputs(text: "why?"), [])
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        model.suggestionCache = (Inputs(text: "why?"), [Row(kind: .search)])
        model._presentation = "shortcuts"
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        model._presentation = "suggestions"
        model._selection = 1
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        model._selection = 0
        model._hasExplicitSelection = true
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        model._hasExplicitSelection = false
        model._siteSearch = "example"
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)
        model._siteSearch = nil
        model._mode = .iCloudTabs
        precondition(Omnibox.query(coordinator, editorText: "why?") == nil)

        for q in ["what is rust", "HOW fast", "weather?", "rust vs swift", "deOs this work", "what—now",
                  "Who’s there", "whyY me", "can’t I", "“Is 日本 open”", "tea vresus coffee", "howw fast",
                  "12:30 what is open", "e.g. what is rust", "2024?", "1/2?", "what is ci/cd"] {
            precondition(SearchRoute.decide(q) == .ai(q), q)
            precondition(SearchRoute.decide(q, shift: true) == .normal(q))
        }
        for q in ["the who", "docs", "can-opener", "what日本", "love is blind", "whatsapp", "why_not", "is ...",
                  "https://example.org/?why", "why.com/test?q=1", "localhost:3000/?x", "file:///why", "who@example.org?",
                  "can", "dose calculator", "why.test", "show", "", "!ai", "!g", "!w what is this"] {
            precondition(SearchRoute.decide(q) == .unchanged, q)
        }
        for address in ["example.com./?why", "localhost.", "my_service:3000", "[::ffff:127.0.0.1]/?q",
                        "[fe80::1%en0]/?why", "3d-printer:80/?x", "javascript: alert('why?')", "../what",
                        "./why", "~alice/how", "example.org\\what", "\u{FEFF}example.org/?why", "!w why"] {
            for legacy in [false, true] {
                precondition(SearchRoute.decide(address, legacy: legacy) == .unchanged, address)
                precondition(SearchRoute.decide(address, option: true, legacy: legacy) == .unchanged, address)
                precondition(SearchRoute.decide(address, shift: true, legacy: legacy) == .unchanged, address)
            }
        }
        precondition(SearchRoute.decide(" !G\twhy? ") == .normal("why?"))
        precondition(SearchRoute.decide("!ai docs") == .ai("docs"))
        precondition(SearchRoute.decide("!ai docs", shift: true) == .normal("docs"))
        precondition(SearchRoute.decide("docs", option: true) == .ai("docs"))
        precondition(SearchRoute.decide("why?", shift: true, option: true) == .normal("why?"))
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
