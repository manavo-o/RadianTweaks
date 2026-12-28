#import "StdPatch/StdPatch.h"

/// The web page a message came from. If its tab has moved on or closed, nothing here does anything.
@interface RTWebPage : NSObject
/// The site the page is on, like https://example.com. It's checked with the browser and not only the page.
/// Nil for a page people aren't typing or clicking in.
- (void)findOrigin:(void (^)(NSString *origin))done;
- (void)run:(NSString *)script then:(void (^)(id value))done;
/// Fires a CustomEvent in the page.
- (void)send:(NSString *)event detail:(NSDictionary *)detail;
@end

BOOL RTHasWebPages(void);

/// Runs a script in every page of every tab, before the page's own, but not in frames inside a page. It's a
/// function that's given another function, for sending text to received. Only one tweak can use this.
/// received gets nil instead when the page is gone. failed is called if Radian's browser engine turns out to be different.
void RTInstallPageScript(NSString *function, void (^received)(RTWebPage *page, NSString *text), void (^failed)(void));

/// Pages that are already open keep the script when it's turned off, so received still has to answer them.
void RTSetPageScriptOn(BOOL on);

/// Observe top-level navigations independently of the persistent page script.
/// Pass nil when no navigation is pending.
BOOL RTWatchNavigation(void (^watch)(RTWebPage *page, NSString *url));

/// Check an already committed main frame when the browser missed its navigation event.
void RTCheckNavigation(NSView *container, NSString *expectedURL);
