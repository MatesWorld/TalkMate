#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <stdatomic.h>

extern size_t tm_shortcuts_limit(void);
extern int tm_shortcuts_match(const char *, const char *, void *,
                               void (*)(void *, const char *, const char *, const char *, const char *));

// Only the matched trigger and its replacement survive the synchronous match.
// AX ranges and NSString lengths both count UTF-16 code units.
@interface TMShortcut : NSObject
@property pid_t pid;
@property (strong) id element;
@property NSInteger start;
@property CGRect anchor;
@property (copy) NSString *typed, *replacement, *spaceLabel, *closeLabel;
@property (copy) NSString *inserted; // Set only while waiting for the next Backspace.
- (void)insertClick:(NSNumber *)ticket;
@end

static void matched(void *context, const char *typed, const char *replacement,
                    const char *spaceLabel, const char *closeLabel) {
    if (!typed || !replacement || !closeLabel) return;
    TMShortcut *item = (__bridge TMShortcut *)context;
    item.typed = @(typed);
    item.replacement = @(replacement);
    item.spaceLabel = spaceLabel ? @(spaceLabel) : nil;
    item.closeLabel = @(closeLabel);
}

static AXUIElementRef ax(id element) {
    return (__bridge AXUIElementRef)element;
}

static id attribute(id element, CFStringRef key) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(ax(element), key, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

// Missing optional attributes are common in native controls. A timeout or
// other failure must never be treated as a negative security check.
static BOOL optionalAttribute(id element, CFStringRef key, id *out) {
    CFTypeRef value = NULL;
    AXError error = AXUIElementCopyAttributeValue(ax(element), key, &value);
    *out = CFBridgingRelease(value);
    return error == kAXErrorSuccess || error == kAXErrorAttributeUnsupported || error == kAXErrorNoValue;
}

static BOOL writable(id element, CFStringRef key) {
    Boolean answer = false;
    return AXUIElementIsAttributeSettable(ax(element), key, &answer) == kAXErrorSuccess && answer;
}

static BOOL unpack(id value, AXValueType type, void *out) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == AXValueGetTypeID() &&
           AXValueGetValue((__bridge AXValueRef)value, type, out);
}

static BOOL selection(id element, CFRange *range) {
    return unpack(attribute(element, kAXSelectedTextRangeAttribute), kAXValueCFRangeType, range) &&
           range->location >= 0 && range->length >= 0;
}

static BOOL safeField(id element, BOOL draft) {
    id role = attribute(element, kAXRoleAttribute);
    if (![@[@"AXTextField", @"AXTextArea", @"AXComboBox"] containsObject:role]) return NO;
    id subrole, protected, secure, editable, marked, enabled;
    if (!optionalAttribute(element, kAXSubroleAttribute, &subrole) ||
        (subrole && (![subrole isKindOfClass:NSString.class] ||
                     [subrole localizedCaseInsensitiveContainsString:@"secure"] ||
                     [subrole localizedCaseInsensitiveContainsString:@"password"])) ||
        !optionalAttribute(element, (__bridge CFStringRef)NSAccessibilityContainsProtectedContentAttribute,
                           &protected) ||
        (protected && ![protected isEqual:@NO]) ||
        !optionalAttribute(element, CFSTR("AXSecure"), &secure) ||
        (secure && ![secure isEqual:@NO]) ||
        !optionalAttribute(element, CFSTR("AXEditable"), &editable) ||
        (editable && ![editable isEqual:@YES]) ||
        !optionalAttribute(element, kAXEnabledAttribute, &enabled) ||
        (enabled && ![enabled isEqual:@YES]) ||
        !optionalAttribute(element, CFSTR("AXTextInputMarkedTextMarkerRange"), &marked) || marked)
        return NO;
    if (draft && ([role isEqual:@"AXComboBox"] || [subrole isEqual:@"AXSearchField"] ||
                  [subrole isEqual:@"AXURLField"])) return NO;
    return !IsSecureEventInputEnabled();
}

static id focusedForInput(pid_t pid, BOOL draft) {
    const float timeout = draft ? 0.2 : 0.025;
    if (pid <= 0 || pid == getpid() || IsSecureEventInputEnabled() ||
        NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) return nil;
    id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
    // Limit only our own AX objects. A system-wide timeout affects dictation too.
    if (!app || AXUIElementSetMessagingTimeout(ax(app), timeout) != kAXErrorSuccess ||
        ![attribute(app, kAXFrontmostAttribute) isEqual:@YES]) return nil;
    id field = attribute(app, kAXFocusedUIElementAttribute);
    pid_t owner = 0;
    if (!field || CFGetTypeID((__bridge CFTypeRef)field) != AXUIElementGetTypeID() ||
        AXUIElementGetPid(ax(field), &owner) != kAXErrorSuccess || owner != pid ||
        AXUIElementSetMessagingTimeout(ax(field), timeout) != kAXErrorSuccess ||
        !safeField(field, draft)) return nil;
    return field;
}

static id focused(pid_t pid) { return focusedForInput(pid, NO); }

static id rangeValue(CFRange range) {
    return CFBridgingRelease(AXValueCreate(kAXValueCFRangeType, &range));
}

static id forRange(id field, CFStringRef key, CFRange range) {
    if (IsSecureEventInputEnabled()) return nil;
    CFTypeRef value = NULL;
    if (AXUIElementCopyParameterizedAttributeValue(ax(field), key,
            (__bridge CFTypeRef)rangeValue(range), &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static NSString *textAt(id field, CFRange range) {
    if (!range.length) return @"";
    NSString *text = forRange(field, kAXStringForRangeParameterizedAttribute, range);
    if (![text isKindOfClass:NSString.class] || text.length != (NSUInteger)range.length ||
        [text rangeOfString:@"\0"].location != NSNotFound) return nil;
    return text;
}

static BOOL anchorAt(id field, NSInteger start, CGRect *rect) {
    // Prefer the insertion point at the start. Some providers require a glyph.
    for (NSInteger length = 0; length <= 1; length++) {
        id value = forRange(field, kAXBoundsForRangeParameterizedAttribute, CFRangeMake(start, length));
        if (unpack(value, kAXValueCGRectType, rect) && isfinite(rect->origin.x) &&
            isfinite(rect->origin.y) && isfinite(rect->size.height) && rect->size.height > 0)
            return YES;
    }
    return NO;
}

static BOOL atSelection(TMShortcut *item, CFRange expected) {
    id field = focused(item.pid);
    CFRange actual;
    return field && CFEqual((__bridge CFTypeRef)field, (__bridge CFTypeRef)item.element) &&
           selection(field, &actual) && actual.location == expected.location &&
           actual.length == expected.length && !IsSecureEventInputEnabled();
}

static BOOL atCaret(TMShortcut *item) {
    NSInteger length = (item.inserted ?: item.typed).length;
    return atSelection(item, CFRangeMake(item.start + length, 0));
}

// The tap, AX reader and main thread invalidate pending work on every change.
// No AX calls, Rust calls or AppKit work run under the state lock.
static atomic_uint_fast64_t revision;
static dispatch_queue_t reader;
static TMShortcut *current;
static CGRect panelBounds;

static BOOL valid(uint64_t ticket) {
    return ticket == atomic_load(&revision) && !IsSecureEventInputEnabled();
}

static TMShortcut *matchAtCaret(id field, pid_t pid, CFRange caret, uint64_t ticket) {
    size_t limit = tm_shortcuts_limit();
    if (!limit || limit > LONG_MAX - 2 || !valid(ticket)) return nil;
    NSNumber *count = attribute(field, kAXNumberOfCharactersAttribute);
    if (![count isKindOfClass:NSNumber.class] || count.integerValue < caret.location ||
        !valid(ticket)) return nil;

    NSInteger left = MIN(caret.location, (NSInteger)limit + 2);
    NSInteger right = MIN(count.integerValue - caret.location, 2);
    NSString *before = textAt(field, CFRangeMake(caret.location - left, left));
    NSString *after = textAt(field, CFRangeMake(caret.location, right));
    if (!before || !after || !valid(ticket)) return nil;
    // A bounded range may split a surrogate pair at its outer edge.
    if (CFStringIsSurrogateLowCharacter([before characterAtIndex:0])) before = [before substringFromIndex:1];
    if (right && CFStringIsSurrogateHighCharacter([after characterAtIndex:right - 1]))
        after = [after substringToIndex:right - 1];
    if (!before.UTF8String || !after.UTF8String || (right && !after.length)) return nil;

    TMShortcut *item = [TMShortcut new];
    int mode = tm_shortcuts_match(before.UTF8String, after.UTF8String, (__bridge void *)item, matched);
    if ((mode != 1 && mode != 2) || !item.typed.length || !item.replacement.length ||
        item.typed.length > before.length ||
        ![[before substringFromIndex:before.length - item.typed.length] isEqualToString:item.typed] ||
        !valid(ticket)) return nil;
    if (mode == 1) item.spaceLabel = nil;
    item.pid = pid;
    item.element = field;
    item.start = caret.location - (NSInteger)item.typed.length;
    return item;
}

static TMShortcut *suggestion(pid_t pid, uint64_t ticket) {
    id field = focused(pid);
    CFRange caret;
    if (!field || !selection(field, &caret) || caret.length || !caret.location ||
        !writable(field, kAXSelectedTextRangeAttribute) || !writable(field, kAXSelectedTextAttribute))
        return nil;
    TMShortcut *item = matchAtCaret(field, pid, caret, ticket);
    CGRect anchor;
    if (!item || !anchorAt(field, item.start, &anchor) || !atCaret(item)) return nil;
    item.anchor = anchor;
    return item;
}

static BOOL selectRange(id field, CFRange range) {
    return !IsSecureEventInputEnabled() &&
           AXUIElementSetAttributeValue(ax(field), kAXSelectedTextRangeAttribute,
                                        (__bridge CFTypeRef)rangeValue(range)) == kAXErrorSuccess;
}

static BOOL replace(TMShortcut *item, BOOL space, uint64_t ticket) {
    NSString *old = item.inserted ?: item.typed;
    NSString *text = item.inserted ? item.typed :
        (space ? [item.replacement stringByAppendingString:@" "] : item.replacement);
    CFRange range = CFRangeMake(item.start, old.length);
    if (!valid(ticket) || !atCaret(item) || !valid(ticket)) return NO;
    if (item.inserted) {
        if (![textAt(item.element, range) isEqualToString:old]) return NO;
    } else {
        // An edit on either side can change the word boundary without moving the caret.
        CFRange caret = CFRangeMake(range.location + range.length, 0);
        TMShortcut *fresh = matchAtCaret(item.element, item.pid, caret, ticket);
        if (![fresh.typed isEqualToString:item.typed] ||
            ![fresh.replacement isEqualToString:item.replacement] || (space && !fresh.spaceLabel)) return NO;
    }
    NSNumber *beforeCount = attribute(item.element, kAXNumberOfCharactersAttribute);
    if (![beforeCount isKindOfClass:NSNumber.class] ||
        beforeCount.integerValue < range.location + range.length ||
        !valid(ticket) || !selectRange(item.element, range)) return NO;
    NSInteger expectedCount = beforeCount.integerValue - range.length + (NSInteger)text.length;

    // A provider can silently clamp or reject the selection. Never paste over
    // a different range, even when setting AXSelectedTextRange succeeded.
    if (valid(ticket) && atSelection(item, range) && valid(ticket) &&
        [textAt(item.element, range) isEqualToString:old] &&
        valid(ticket) && AXUIElementSetAttributeValue(ax(item.element), kAXSelectedTextAttribute,
            (__bridge CFTypeRef)text) == kAXErrorSuccess) {
        // Some editors leave the replacement selected instead of collapsing
        // the selection. Only collapse a verified selection of our own edit.
        CFRange result = CFRangeMake(item.start, text.length);
        if (!valid(ticket)) return YES;
        // A shorter replacement might already be a prefix of the selected text.
        NSNumber *afterCount = attribute(item.element, kAXNumberOfCharactersAttribute);
        if (![afterCount isKindOfClass:NSNumber.class] || afterCount.integerValue != expectedCount ||
            ![textAt(item.element, result) isEqualToString:text]) {
            // Some providers report success for an ignored write. Let the
            // key through only if the old selection and text are intact.
            if (valid(ticket) && atSelection(item, range) &&
                [textAt(item.element, range) isEqualToString:old] && valid(ticket) &&
                selectRange(item.element, CFRangeMake(range.location + range.length, 0))) return NO;
            // An unverified edit may have succeeded. Don't repeat it or arm undo.
            return YES;
        }
        if (valid(ticket) && atSelection(item, result) && valid(ticket))
            selectRange(item.element, CFRangeMake(result.location + result.length, 0));
        if (!item.inserted && valid(ticket)) {
            TMShortcut *undo = [TMShortcut new];
            undo.pid = item.pid;
            undo.element = item.element;
            undo.start = item.start;
            undo.typed = item.typed;
            undo.inserted = text;
            @synchronized (TMShortcut.class) {
                if (ticket == atomic_load(&revision)) current = undo;
            }
        }
        return YES;
    }
    if (valid(ticket) && atSelection(item, range) && [textAt(item.element, range) isEqualToString:old])
        selectRange(item.element, CFRangeMake(range.location + range.length, 0));
    return NO;
}

@implementation TMShortcut
- (void)insertClick:(NSNumber *)ticket {
    replace(self, NO, ticket.unsignedLongLongValue);
}
@end

@interface TMShortcutPanel : NSPanel
@property (strong) TMShortcut *item;
@end
static TMShortcutPanel *panel;
static NSThread *tapThread;

// Return the previous item to exactly one action. A delayed dismissal must
// never close a newer panel or cancel the undo created by its own click.
static uint64_t take(TMShortcut **previous, TMShortcut *expected) {
    uint64_t ticket;
    TMShortcut *item;
    @synchronized (TMShortcut.class) {
        item = current;
        if (expected && item != expected) return 0;
        ticket = atomic_fetch_add(&revision, 1) + 1;
        current = nil;
        panelBounds = CGRectZero;
    }
    if (previous) *previous = item;
    if (item && !item.inserted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (panel.item == item) {
                [panel orderOut:nil];
                panel = nil;
            }
        });
    }
    return ticket;
}

@implementation TMShortcutPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (void)dismissShortcut:(id)sender { take(NULL, self.item); }
- (void)acceptShortcut:(id)sender {
    uint64_t ticket = take(NULL, self.item);
    // Serialize the selection and edit with subsequent keystrokes. A key
    // arriving before this action runs invalidates the click instead.
    if (ticket && tapThread.executing)
        [self.item performSelector:@selector(insertClick:) onThread:tapThread
                        withObject:@(ticket) waitUntilDone:NO];
}
@end

static NSButton *addButton(NSView *view, NSString *title, SEL action, CGFloat size) {
    NSButton *button = [NSButton buttonWithTitle:title target:panel action:action];
    button.bordered = NO;
    button.focusRingType = NSFocusRingTypeNone;
    button.font = [NSFont fontWithName:@"Inter-Medium" size:size] ?:
                  [NSFont systemFontOfSize:size weight:NSFontWeightMedium];
    button.cell.lineBreakMode = NSLineBreakByTruncatingTail;
    button.cell.usesSingleLineMode = YES;
    [view addSubview:button];
    return button;
}

static void present(TMShortcut *item, uint64_t ticket) {
    if (!valid(ticket) || NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != item.pid)
        return;
    for (NSString *key in NSSpellChecker.sharedSpellChecker.userReplacementsDictionary) {
        if ([key caseInsensitiveCompare:item.typed] == NSOrderedSame) return;
    }
    CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
    NSPoint start = NSMakePoint(item.anchor.origin.x, top - item.anchor.origin.y);
    NSScreen *screen = nil;
    for (NSScreen *candidate in NSScreen.screens) {
        if (NSPointInRect(NSMakePoint(start.x, start.y - 1), candidate.frame)) {
            screen = candidate;
            break;
        }
    }
    if (!screen) return;
    NSRect available = NSInsetRect(screen.visibleFrame, 4, 4);
    CGFloat height = 34;
    if (NSWidth(available) < 140 || NSHeight(available) < height) return;
    [panel orderOut:nil];
    panel = [[TMShortcutPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, height)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    panel.item = item;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = YES;
    panel.hidesOnDeactivate = NO;
    panel.level = NSPopUpMenuWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
    NSVisualEffectView *view = [NSVisualEffectView new];
    view.material = NSVisualEffectMaterialMenu;
    view.state = NSVisualEffectStateActive;
    view.wantsLayer = YES;
    view.layer.cornerRadius = 8;
    view.layer.masksToBounds = YES;
    view.layer.borderWidth = 0.5;
    view.layer.borderColor = [NSColor.labelColor colorWithAlphaComponent:0.12].CGColor;
    panel.contentView = view;

    NSString *line = [[item.replacement componentsSeparatedByCharactersInSet:
        NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
    NSButton *accept = addButton(view, line, @selector(acceptShortcut:), 14);
    NSButton *close = addButton(view, @"×", @selector(dismissShortcut:), 17);
    close.accessibilityLabel = item.closeLabel;
    close.toolTip = item.closeLabel;
    close.contentTintColor = NSColor.secondaryLabelColor;
    CGFloat capWidth = 0;
    NSButton *cap = nil;
    if (item.spaceLabel) {
        cap = addButton(view, item.spaceLabel, @selector(acceptShortcut:), 12);
        cap.wantsLayer = YES;
        cap.layer.cornerRadius = 4;
        cap.layer.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:0.09].CGColor;
        cap.contentTintColor = NSColor.secondaryLabelColor;
        capWidth = MIN(ceil(cap.intrinsicContentSize.width) + 10, NSWidth(available) / 3);
    }
    CGFloat trailing = capWidth + 30;
    CGFloat width = MIN(MIN(NSWidth(available), 400),
                        ceil(accept.intrinsicContentSize.width) + 24 + trailing);
    CGFloat x = MIN(MAX(start.x, NSMinX(available)), NSMaxX(available) - width);
    CGFloat y = start.y - item.anchor.size.height - 4 - height;
    if (y < NSMinY(available)) y = start.y + 4;
    y = MIN(MAX(y, NSMinY(available)), NSMaxY(available) - height);
    [panel setFrame:NSMakeRect(x, y, width, height) display:NO];
    accept.frame = NSMakeRect(0, 0, width - trailing, height);
    cap.frame = NSMakeRect(width - trailing, 7, capWidth, 20);
    close.frame = NSMakeRect(width - 30, 0, 30, height);
    if (!valid(ticket)) { panel = nil; return; }
    [panel orderFrontRegardless];
    @synchronized (TMShortcut.class) {
        if (ticket == atomic_load(&revision)) {
            current = item;
            panelBounds = CGRectMake(x, top - y - height, width, height);
        }
    }
    if (!valid(ticket)) {
        take(NULL, item);
        [panel orderOut:nil];
        panel = nil;
        return;
    }
    NSString *announcement = cap ? [NSString stringWithFormat:@"%@, %@", line, item.spaceLabel] : line;
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification,
        @{NSAccessibilityAnnouncementKey: announcement,
          NSAccessibilityPriorityKey: @(NSAccessibilityPriorityMedium)});
}

// Identify text-producing keys by hardware position only. Never obtain or
// retain the characters from a keyboard event.
static BOOL typingKey(CGKeyCode key) {
    return (key <= kVK_ANSI_Period && key != kVK_Return) ||
           key == kVK_ANSI_Grave || key == kVK_JIS_Yen || key == kVK_JIS_Underscore ||
           key == kVK_ANSI_KeypadDecimal || key == kVK_ANSI_KeypadMultiply ||
           key == kVK_ANSI_KeypadPlus || key == kVK_ANSI_KeypadDivide ||
           key == kVK_ANSI_KeypadMinus || key == kVK_ANSI_KeypadEquals ||
           (key >= kVK_ANSI_Keypad0 && key <= kVK_ANSI_Keypad7) ||
           key == kVK_ANSI_Keypad8 || key == kVK_ANSI_Keypad9;
}

static CGEventRef handleEvent(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info) {
    (void)proxy;
    (void)info;
    @autoreleasepool {
        if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
            take(NULL, nil);
            return event;
        }
        if (type == kCGEventLeftMouseDown) {
            CGPoint point = CGEventGetLocation(event);
            @synchronized (TMShortcut.class) {
                if (CGRectContainsPoint(panelBounds, point)) return event;
            }
        }
        TMShortcut *item = nil;
        uint64_t ticket = take(&item, nil);
        if (type != kCGEventKeyDown || !valid(ticket) ||
            CGEventGetIntegerValueField(event, kCGEventSourceStateID) == kCGEventSourceStatePrivate ||
            CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID) == getpid())
            return event;

        CGEventFlags flags = CGEventGetFlags(event);
        if (flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl |
                     kCGEventFlagMaskAlternate | kCGEventFlagMaskSecondaryFn)) return event;
        pid_t pid = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
        pid_t target = (pid_t)CGEventGetIntegerValueField(event, kCGEventTargetUnixProcessID);
        if (pid <= 0 || (target > 0 && target != pid)) return event;
        CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (item && item.pid == pid && !(flags & kCGEventFlagMaskShift) &&
            !CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
            if (!item.inserted && key == kVK_Escape && atCaret(item)) return NULL;
            if ((key == kVK_Space && !item.inserted && item.spaceLabel) ||
                (key == kVK_Delete && item.inserted))
                return replace(item, key == kVK_Space, ticket) ? NULL : event;
        }
        if (typingKey(key)) {
            // The host has not handled this event yet. Coalesce fast typing
            // and keep all ordinary AX reads off the input and UI threads.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 18 * NSEC_PER_MSEC), reader, ^{
                if (!valid(ticket)) return;
                TMShortcut *match = suggestion(pid, ticket);
                if (match && valid(ticket))
                    dispatch_async(dispatch_get_main_queue(), ^{ present(match, ticket); });
            });
        }
        return event;
    }
}

// Main-thread lifetime. Permission checks never request a prompt. An enabled
// installation recovers if permission is granted later in System Settings.
static id port;
static NSTimer *maintenance;
static id activationObserver;

static void stopTap(void) {
    if (port) CFMachPortInvalidate((__bridge CFMachPortRef)port);
    port = nil;
    tapThread = nil;
    take(NULL, nil);
}

static void ensureTap(void) {
    if (!AXIsProcessTrusted()) {
        if (port) stopTap();
        return;
    }
    if (port && CFMachPortIsValid((__bridge CFMachPortRef)port)) {
        if (!CGEventTapIsEnabled((__bridge CFMachPortRef)port))
            CGEventTapEnable((__bridge CFMachPortRef)port, true);
        return;
    }
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventLeftMouseDown) |
        CGEventMaskBit(kCGEventRightMouseDown) | CGEventMaskBit(kCGEventOtherMouseDown) |
        CGEventMaskBit(kCGEventScrollWheel);
    id created = CFBridgingRelease(CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap,
        kCGEventTapOptionDefault, mask, handleEvent, NULL));
    if (!created) return;
    port = created;
    tapThread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            NSThread.currentThread.name = @"TalkMate typed shortcuts";
            CFMachPortRef tap = (__bridge CFMachPortRef)created;
            CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, tap, 0);
            if (!source) { CFMachPortInvalidate(tap); return; }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode);
            CFRelease(source);
            while (CFMachPortIsValid(tap)) {
                @autoreleasepool {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 2, true);
                }
            }
        }
    }];
    [tapThread start];
}

static void checkPosition(void) {
    TMShortcut *item;
    uint64_t ticket;
    @synchronized (TMShortcut.class) {
        item = current;
        ticket = atomic_load(&revision);
    }
    if (!item) return;
    if (!valid(ticket)) { take(NULL, item); return; }
    // Also catch programmatic focus/caret changes. This never reads text.
    dispatch_async(reader, ^{
        if (!valid(ticket)) return;
        CGRect rect;
        if (!atCaret(item) || (!item.inserted &&
                (!anchorAt(item.element, item.start, &rect) || !CGRectEqualToRect(rect, item.anchor))))
            take(NULL, item);
    });
}

void tm_shortcuts_refresh(void) {
    take(NULL, nil);
    NSNotificationCenter *notifications = NSWorkspace.sharedWorkspace.notificationCenter;
    if (!tm_shortcuts_limit()) {
        [maintenance invalidate];
        maintenance = nil;
        if (activationObserver) [notifications removeObserver:activationObserver];
        activationObserver = nil;
        stopTap();
        return;
    }
    if (!maintenance) {
        activationObserver = [notifications addObserverForName:NSWorkspaceDidActivateApplicationNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
                take(NULL, nil);
            }];
        __block unsigned ticks = 0;
        maintenance = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(__unused NSTimer *timer) {
            if (++ticks % 20 == 0) ensureTap();
            checkPosition();
        }];
    }
    ensureTap();
}

void tm_shortcuts_start(void) {
    reader = dispatch_queue_create("com.talkmate.typed-shortcuts", DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL);
    tm_shortcuts_refresh();
}

// Dictation and typed Shortcuts use the same secure-input and composition
// checks. The caller owns the returned reference.
AXUIElementRef tm_copy_draft_field(pid_t pid) {
    @autoreleasepool {
        id field = focusedForInput(pid, YES);
        if (!field || !writable(field, kAXSelectedTextRangeAttribute) ||
            !writable(field, kAXSelectedTextAttribute)) return NULL;
        return (AXUIElementRef)CFBridgingRetain(field);
    }
}
