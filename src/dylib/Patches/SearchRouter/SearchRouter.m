#import "StdPatch/StdPatch.h"
#import "RadianTweaks-Swift.h"

static RTPatch *sRouter;
static BOOL (*sCommand)(id, SEL, NSControl *, NSTextView *, SEL);

RT_PATCH(AutomaticRouting) {
    .key = @"automaticRouting", .order = 90, .title = @"Route Questions Automatically",
    .section = @"Search", .partOf = @"searchRouter",
    .detail = @"A local English classifier can send searches to AI by mistake. Shift-Return keeps a search with Radian.",
};

static BOOL IsReturn(SEL action) {
    return action == @selector(insertNewline:) || action == @selector(insertLineBreak:) ||
           action == @selector(insertNewlineIgnoringFieldEditor:);
}

static BOOL Command(id self, SEL cmd, NSControl *field, NSTextView *editor, SEL action) {
    if (!sRouter->on || !IsReturn(action) || editor.hasMarkedText)
        return sCommand(self, cmd, field, editor, action);

    NSEvent *event = NSApp.currentEvent;
    NSEventModifierFlags flags = event.modifierFlags;
    if (event.type != NSEventTypeKeyDown || event.isARepeat || (event.keyCode != 36 && event.keyCode != 76) ||
        (flags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)))
        return sCommand(self, cmd, field, editor, action);

    if (!editor.textStorage || field.currentEditor != editor || editor.window != field.window)
        return sCommand(self, cmd, field, editor, action);
    NSString *query = [RTOmnibox query:self editorText:editor.string];
    if (!query.length || !field.window || ![[RTSpaces alloc] initWithWindow:field.window])
        return sCommand(self, cmd, field, editor, action);

    NSString *replacement = [RTOmnibox replacement:query shift:(flags & NSEventModifierFlagShift) != 0
        option:(flags & NSEventModifierFlagOption) != 0 automatic:AutomaticRouting.on defaults:RTDefaults()];
    if (!replacement) return sCommand(self, cmd, field, editor, action);
    if (![replacement isEqualToString:query]) {
        // Let the normal edit and submit paths update selection, tab and history together.
        NSRange range = NSMakeRange(0, editor.string.length);
        if (!replacement.length || ![editor shouldChangeTextInRange:range replacementString:replacement]) {
            NSBeep();
            return YES;
        }
        [editor.textStorage replaceCharactersInRange:range withString:replacement];
        editor.selectedRange = NSMakeRange(replacement.length, 0);
        [editor didChangeText];
    }
    // Shift and Option can arrive as line breaks. Radian submits on insertNewline: only.
    return sCommand(self, cmd, field, editor, @selector(insertNewline:));
}

static BOOL Available(void) {
    return [RTClass(RTRadianFieldCoordinator) instancesRespondToSelector:@selector(control:textView:doCommandBySelector:)];
}

static void Install(RTPatch *patch) {
    sRouter = patch;
    sCommand = (void *)RTHook(RTRadianFieldCoordinator, @selector(control:textView:doCommandBySelector:), (IMP)Command);
}

RT_PATCH(SearchRouter) {
    .key = @"searchRouter", .order = 89, .title = @"Search Router", .section = @"Search",
    .detail = @"Use !ai or Option-Return to ask AI. Questions may appear in browser history.",
    .color = RTColorPink,
    .glyph = @"<circle cx='17' cy='17' r='10'/><path d='M24 24L36 36'/><path opacity='0.55' d='M34 7V19M28 13H40'/>",
    .classes = RTClasses(RTRadianFieldCoordinator), .available = Available, .install = Install,
};
