import AppKit

@objc(RTOmnibox) final class Omnibox: NSObject {
    // Only Radian's search fields have an autocomplete model. Leave an explicitly
    // selected result, a site-search chip and iCloud tabs to their own handlers.
    @objc static func query(_ coordinator: NSObject) -> String? {
        guard let parent = Mirror(reflecting: coordinator).descendant("parent"),
              let autocomplete = Mirror(reflecting: parent).descendant("autocomplete"),
              let model = Mirror(reflecting: autocomplete).children.first?.value else { return nil }
        let fields = Mirror(reflecting: model)
        guard fields.descendant("_hasExplicitSelection") as? Bool == false,
              let mode = fields.descendant("_mode"), String(describing: mode) == "search",
              let site = fields.descendant("_siteSearch"), Mirror(reflecting: site).children.isEmpty
        else { return nil }
        return fields.descendant("_text") as? String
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
