// Stand in for CEF so the missed-navigation case is deterministic.
#import "StdPatch/CEF.h"
#import "StdPatch/Web.h"
#import <assert.h>

static RTObserver *observer;
static NSView *view;
static int request;
const RTCounted RTObserverBase = {0};
void RTRelease(void *value) {}
Class RTClass(const char *name) { return Nil; }
IMP RTHook(const char *name, SEL action, IMP replacement) { return replacement; }
NSIndexSet *RTBrowsers(void) { return [NSIndexSet indexSetWithIndex:1]; }
int RTBrowserNumber(RTCounted *browser) { return 1; }
NSView *RTBrowserView(int number) { return view; }
RTCounted *RTBrowserObserve(int number, RTObserver *value) { observer = value; return NULL; }
BOOL RTBrowserSend(int number, NSData *json) {
    NSDictionary *message = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
    if ([message[@"method"] isEqual:@"Page.getFrameTree"]) request = [message[@"id"] intValue];
    return YES;
}

static void Reply(NSString *url) {
    assert(request);
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"frameTree":@{@"frame":@{@"url":url}}} options:0 error:nil];
    observer->result(observer, NULL, request, 1, json.bytes, json.length);
    request = 0;
}

int main(void) {
    @autoreleasepool {
        NSView *container = [NSView new];
        view = [NSView new];
        [container addSubview:view];
        NSString *url = @"https://chatgpt.com/?rt=one";
        __block int deliveries = 0;
        void (^watch)(RTWebPage *, NSString *) = ^(RTWebPage *page, NSString *address) {
            if (![address isEqual:url]) return;
            assert(page);
            deliveries++;
            RTWatchNavigation(nil);
        };
        assert(RTWatchNavigation(watch));
        RTCheckNavigation([NSView new], url);
        assert(!request);
        RTCheckNavigation(container, url);
        Reply(@"https://chatgpt.com/?rt=another");
        assert(!deliveries);
        // No frame event ever arrives. The committed URL still reaches the router.
        RTCheckNavigation(container, url);
        Reply(url);
        assert(deliveries == 1);
        RTCheckNavigation(container, url);
        assert(!request);

        assert(RTWatchNavigation(watch));
        RTCheckNavigation(container, url);
        RTWatchNavigation(nil);
        Reply(url);
        assert(deliveries == 1);

        // A later navigation makes an outstanding frame reply stale.
        assert(RTWatchNavigation(watch));
        RTCheckNavigation(container, url);
        RTChar16 name[] = u"Page.frameNavigated";
        RTCEFString event = {name, sizeof(name)/sizeof(*name)-1, NULL};
        const char frame[] = "{\"frame\":{\"url\":\"https://example.org/\"}}";
        observer->event(observer, NULL, &event, frame, sizeof(frame)-1);
        Reply(url);
        assert(deliveries == 1);
        puts("✓ Missed navigation, URL matching, cancellation and stale frame replies");
    }
}
