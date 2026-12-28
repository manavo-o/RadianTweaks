import AppKit

@objc(RTOmnibox) final class Omnibox: NSObject {
    // Only Radian's search fields have an autocomplete model. Leave an explicitly
    // selected result, a site-search chip and iCloud tabs to their own handlers.
    private static func searchFields(_ coordinator: NSObject) -> Mirror? {
        guard let parent = Mirror(reflecting: coordinator).descendant("parent"),
              let autocomplete = Mirror(reflecting: parent).descendant("autocomplete"),
              let model = Mirror(reflecting: autocomplete).children.first?.value else { return nil }
        let fields = Mirror(reflecting: model)
        guard fields.descendant("_hasExplicitSelection") as? Bool == false,
              let mode = fields.descendant("_mode"), String(describing: mode) == "search",
              let site = fields.descendant("_siteSearch"), Mirror(reflecting: site).children.isEmpty
        else { return nil }
        return fields
    }

    @objc static func canPrepare(_ coordinator: NSObject) -> Bool {
        searchFields(coordinator) != nil
    }

    // Radian can highlight row zero without an explicit selection. Its model
    // retains the typed prefix even when the editor shows a completed address.
    @objc static func query(_ coordinator: NSObject, editorText: String) -> String? {
        guard let fields = searchFields(coordinator),
              let text = fields.descendant("_text") as? String, text == editorText,
              let presentation = fields.descendant("_presentation"), String(describing: presentation) == "suggestions",
              let index = fields.descendant("_selection") as? Int, index == 0,
              let cache = fields.descendant("suggestionCache"),
              let snapshot = Mirror(reflecting: cache).children.first?.value else { return nil }
        let rows = Mirror(reflecting: snapshot)
        guard rows.descendant("inputs", "text") as? String == text,
              let row = rows.descendant("value", index),
              let kind = Mirror(reflecting: row).descendant("kind"), String(describing: kind) == "search"
        else { return nil }
        return text
    }

    @objc static func home(_ defaults: UserDefaults) -> String { SearchProvider.selected(in: defaults).home }

    @objc static func replacement(_ query: String, shift: Bool, option: Bool, defaults: UserDefaults,
                                  route: (String, String) -> String) -> String? {
        let legacy = SearchRoute.usesLocalRouter(UserDefaults.standard.data(forKey: "searchPreferences"))
        switch SearchRoute.decide(query, shift: shift, option: option, legacy: legacy) {
        case .unchanged: return nil
        case .normal(let text): return legacy ? SearchRoute.google(text) : text
        case .ai(let text):
            let provider = SearchProvider.selected(in: defaults)
            return provider == .perplexity ? SearchRoute.perplexity(text) : route(provider.home, text)
        }
    }
}
