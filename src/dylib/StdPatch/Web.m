#import "StdPatch/Web.h"
#import "StdPatch/CEF.h"
#import <dlfcn.h>

// Radian's pages are drawn by CEF. Radian calls sessionDidCreate for each new tab, before it loads a page. Right
// then, this adds its script through CEF's DevTools messages.
//
// Runtime.enable is left out on purpose, and Radian doesn't send it either: sites can tell, and some captchas
// then turn people away. Without it Runtime.addBinding is lost when a tab goes to another site. So each page is
// asked for its next message, and answers when it has one.

#pragma mark Tabs

@interface RTTab : NSObject {
@public
    int number;
    RTCounted *registration;
    NSString *script;  // DevTools' name for ours
    RTWebPage *page;   // the one it's on now
    int asked;         // the message that's waiting for the page's next one
}
@end
@implementation RTTab
@end

@interface RTWebPage () {
@public
    int tab;
}
@end

static NSMutableDictionary<NSNumber *, RTTab *> *sTabs;
static NSMutableDictionary<NSNumber *, void (^)(NSDictionary *)> *sWaiting;
static NSString *sSource, *sAsk;
static void (^sReceived)(RTWebPage *, NSString *);
static void (^sFailed)(void);
static IMP sDidCreate;
static BOOL sOn, sBroken;

/// done gets nil if it didn't work. If the tab closes first, it isn't called.
static int Send(int tab, NSString *method, NSDictionary *parameters, void (^done)(NSDictionary *result)) {
    static int last = 1 << 30;  // far from the numbers Radian and CEF use
    int number = ++last;
    if (done) sWaiting[@(number)] = done;
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{ @"id" : @(number), @"method" : method, @"params" : parameters } options:0 error:nil];
    if (RTBrowserSend(tab, json)) return number;
    [sWaiting removeObjectForKey:@(number)];
    return 0;
}

static NSDictionary *Parse(const void *json, size_t length) {
    id value = json ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:(void *)json length:length freeWhenDone:NO] options:0 error:nil] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static void Result(RTObserver *observer, RTCounted *browser, int message, int success, const void *json, size_t length) {
    void (^done)(NSDictionary *) = sWaiting[@(message)];
    if (done) {
        [sWaiting removeObjectForKey:@(message)];
        done(success ? Parse(json, length) : nil);
    }
    RTRelease(browser);
}

/// Waits for the page's next message.
static void Ask(RTTab *tab) {
    RTWebPage *page = tab->page;
    tab->asked = Send(tab->number, @"Runtime.evaluate", @{ @"expression" : sAsk, @"awaitPromise" : @YES, @"returnByValue" : @YES }, ^(NSDictionary *result) {
        NSString *text = result[@"exceptionDetails"] ? nil : result[@"result"][@"value"];
        if (tab->page != page || ![text isKindOfClass:NSString.class]) return;
        Ask(tab);
        sReceived(page, text);
    });
}

static void LosePage(RTTab *tab) {
    RTWebPage *page = tab->page;
    [sWaiting removeObjectForKey:@(tab->asked)];
    tab->page = nil;
    if (page) sReceived(page, nil);
}

static void ShowsNewPage(RTTab *tab) {
    LosePage(tab);
    tab->page = [RTWebPage new];
    tab->page->tab = tab->number;
    if (sOn) Ask(tab);
}

static void Event(RTObserver *observer, RTCounted *browser, const RTCEFString *name, const void *json, size_t length) {
    static const RTChar16 kNavigated[] = u"Page.frameNavigated";
    static const size_t kLength = sizeof(kNavigated) / sizeof(*kNavigated) - 1;
    if (name && name->length == kLength && !memcmp(name->text, kNavigated, kLength * sizeof(*kNavigated))) {
        RTTab *tab = sTabs[@(RTBrowserNumber(browser))];
        NSDictionary *frame = Parse(json, length)[@"frame"];
        if (tab && frame && !frame[@"parentId"]) ShowsNewPage(tab);
    }
    RTRelease(browser);
}

static void Closed(RTObserver *observer, RTCounted *browser) {
    RTTab *tab = sTabs[@(RTBrowserNumber(browser))];
    if (tab) LosePage(tab);
    RTRelease(browser);
}

// One observer, which is never freed, listens to every tab.
static RTObserver sObserver = { .result = Result, .event = Event, .detached = Closed };

static void Update(RTTab *tab) {
    if (sOn && !tab->script) {
        tab->script = @"";
        Send(tab->number, @"Page.addScriptToEvaluateOnNewDocument", @{ @"source" : sSource, @"runImmediately" : @YES }, ^(NSDictionary *result) {
            tab->script = result[@"identifier"];
            if (!sOn) return Update(tab);
            // It runs in the page that's already there too.
            if (tab->page) Ask(tab);
            else ShowsNewPage(tab);
        });
    } else if (!sOn && tab->script.length) {
        Send(tab->number, @"Page.removeScriptToEvaluateOnNewDocument", @{ @"identifier" : tab->script }, nil);
        tab->script = nil;
    }
}

static void FindTabs(void) {
    if (sBroken) return;
    NSIndexSet *open = RTBrowsers();
    if (!open) {
        sBroken = YES;
        return sFailed();
    }
    for (NSNumber *number in sTabs.allKeys) {
        if ([open containsIndex:number.intValue]) continue;
        RTTab *tab = sTabs[number];
        RTRelease(tab->registration);
        [sTabs removeObjectForKey:number];
        LosePage(tab);
    }
    [open enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
        int number = (int)index;
        if (sTabs[@(number)]) return;
        RTTab *tab = [RTTab new];
        tab->number = number;
        sObserver.base = RTObserverBase;
        tab->registration = RTBrowserObserve(number, &sObserver);
        sTabs[@(number)] = tab;
        Send(number, @"Page.enable", @{}, nil);  // scripts for new pages only run with this on
    }];
}

static void DidCreate(id session, SEL selector) {
    // Before Radian's own, which can start loading the page.
    FindTabs();
    for (RTTab *tab in sTabs.allValues) Update(tab);
    ((void (*)(id, SEL))sDidCreate)(session, selector);
}

#pragma mark Pages

@implementation RTWebPage

- (void)run:(NSString *)script then:(void (^)(id value))done {
    RTTab *current = sTabs[@(tab)];
    if (!current || current->page != self) return done ? done(nil) : (void)0;
    Send(tab, @"Runtime.evaluate", @{ @"expression" : script, @"returnByValue" : @YES },
         done ? ^(NSDictionary *result) { done(result[@"exceptionDetails"] ? nil : result[@"result"][@"value"]); } : nil);
}

- (void)findOrigin:(void (^)(NSString *))done {
    [self run:@"document.hasFocus() ? location.origin : ''" then:^(NSString *origin) {
        if (![origin isKindOfClass:NSString.class] || !origin.length) return done(nil);
        // The page's own process said that, so ask the browser too.
        Send(self->tab, @"Page.getNavigationHistory", @{}, ^(NSDictionary *history) {
            NSArray<NSDictionary *> *entries = history[@"entries"];
            NSUInteger current = [history[@"currentIndex"] unsignedIntegerValue];
            NSString *address = current < entries.count ? entries[current][@"url"] : nil;
            done([address hasPrefix:[origin stringByAppendingString:@"/"]] ? origin : nil);
        });
    }];
}

- (void)send:(NSString *)event detail:(NSDictionary *)detail {
    NSData *json = [NSJSONSerialization dataWithJSONObject:@[ event, @{ @"detail" : detail } ] options:0 error:nil];
    [self run:[NSString stringWithFormat:@"dispatchEvent(new CustomEvent(...%@))", [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]] then:nil];
}

@end

BOOL RTHasWebPages(void) { return dlsym(RTLD_DEFAULT, "cef_browser_host_get_browser_by_identifier") && [RTClass("CEFSession") instancesRespondToSelector:@selector(sessionDidCreate)]; }

void RTInstallPageScript(NSString *function, void (^received)(RTWebPage *, NSString *), void (^failed)(void)) {
    sTabs = [NSMutableDictionary dictionary];
    sWaiting = [NSMutableDictionary dictionary];
    // Ask fires an event only the script knows the name of, with a function that takes one message.
    NSString *event = NSUUID.UUID.UUIDString;
    sAsk = [NSString stringWithFormat:@"new Promise(take => dispatchEvent(new CustomEvent('%@', { detail: take })))", event];
    sSource = [NSString stringWithFormat:
        @"if (top === window) (() => {"
         "  const messages = []; let take;"
         "  const next = () => { if (take && messages.length) { take(messages.shift()); take = null; } };"
         "  addEventListener('%@', (event) => { event.stopImmediatePropagation(); take = event.detail; next(); });"
         "  (%@)((text) => { messages.push(text); next(); });"
         "})()", event, function];
    sReceived = received;
    sFailed = failed;
    sDidCreate = RTHook("CEFSession", @selector(sessionDidCreate), (IMP)DidCreate);
}

void RTSetPageScriptOn(BOOL on) {
    sOn = on;
    FindTabs();
    for (RTTab *tab in sTabs.allValues) Update(tab);
}
