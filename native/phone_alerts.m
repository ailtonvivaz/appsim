// Keep the app's UIAlertController and actions. Select the phone style and
// layout metrics even when the framework would bridge to a desktop panel.
#import "presentation_method.h"
#import "phone_keyboard.h"

extern double phW;

static void retainActionSheetStyle(void) {
    Class cls = UIAlertController.class;
    Ivar ivar = class_getInstanceVariable(cls, "_resolvedStyle");
    if (!ivar || !presentationType(ivar_getTypeEncoding(ivar), 'q')) return;
    ptrdiff_t offset = ivar_getOffset(ivar);
    if (offset < (ptrdiff_t)sizeof(Class) || (size_t)offset + sizeof(NSInteger) > class_getInstanceSize(cls)
        || offset % _Alignof(NSInteger)) return;
    SEL update = sel_registerName("_updateModalPresentationStyle");
    SEL change = sel_registerName("_resolvedStyleChanged");
    if (!presentationMethod(cls, update, "v") || !presentationMethod(cls, change, "v")) return;
    SEL resolve = sel_registerName("_reevaluateResolvedStyle");
    static void (*original)(id, SEL);
    original = (void *)presentationHook(cls, resolve, "v", ^(UIAlertController *alert) {
        original(alert, resolve);
        if (alert.preferredStyle != UIAlertControllerStyleActionSheet) return;
        NSInteger *resolved = (NSInteger *)((char *)(__bridge void *)alert + offset);
        if (*resolved != UIAlertControllerStyleAlert) return;
        *resolved = UIAlertControllerStyleActionSheet;
        ((void (*)(id, SEL))objc_msgSend)(alert, update);
        ((void (*)(id, SEL))objc_msgSend)(alert, change);
    });
}

static void adaptActionSheet(void) {
    // Even with compact width and a phone idiom, the desktop runtime can
    // retain the anchored popover and omit its cancel action. Request the
    // existing compact controller for the phone scene, including when the
    // app supplied a source rect for compatibility with larger devices.
    Class regular = objc_getClass("_UIAlertControllerActionSheetRegularPresentationController");
    SEL compact = sel_registerName("_shouldUseCompactPresentationForTraitCollection:");
    SEL alert = sel_registerName("_shouldUseAlertPresentationForTraitCollection:");
    if (!objc_getClass("_UIAlertControllerActionSheetCompactPresentationController") ||
        !presentationMethod(regular, compact, "B@") || !presentationMethod(regular, alert, "B@") ||
        !presentationMethod(regular, sel_registerName("_compactPresentationController"), "@")) return;
    // Choosing a compact presentation alone restores the cancel row but
    // leaves the alert style centered. Pair it with the sheet's constraints
    // and visual provider. UIKit still owns actions, focus and transitions.
    Class sheet = objc_getClass("UIAlertControllerVisualStyleActionSheet");
    SEL style = sel_registerName("visualStyleForAlertControllerStyle:traitCollection:descriptor:");
    if (!presentationMethod(sheet, sel_registerName("setDescriptor:"), "v@") ||
        !presentationMethod(sheet, sel_registerName("setTraitCollection:"), "v@") ||
        !presentationMethod(UIAlertController.class, style, "@q@@")) return;
    presentationHook(sheet, sel_registerName("hideCancelAction:inAlertController:"), "B@@",
                     ^BOOL(id self, id action, id controller) { return NO; });
    presentationHook(sheet, sel_registerName("maximumWidth"), "d",
                     ^CGFloat(id self) { return phW - 32; });
    presentationHook(sheet, sel_registerName("placementAvoidsKeyboard"), "B",
                     ^BOOL(id self) { return !CGRectIsEmpty(keyboard_frame()); });
    static id (*choose)(UIAlertController *, SEL, NSInteger, UITraitCollection *, id);
    choose = (void *)presentationHook(UIAlertController.class, style, "@q@@",
        ^id(UIAlertController *self, NSInteger requested, UITraitCollection *traits, id descriptor) {
            id original = choose(self, style, requested, traits, descriptor);
            if (self.preferredStyle != UIAlertControllerStyleActionSheet ||
                (traits && traits.userInterfaceIdiom != UIUserInterfaceIdiomPhone) ||
                ![original isMemberOfClass:objc_getClass("UIAlertControllerVisualStyleAlert")]) return original;
            id phone = [sheet new];
            if (!phone) return original;
            presentationSet(phone, "setTraitCollection:", traits ?: presentationObject(original, "traitCollection"));
            presentationSet(phone, "setDescriptor:", descriptor ?: presentationObject(original, "descriptor"));
            return phone;
        });
    static BOOL (*useCompact)(id, SEL, UITraitCollection *);
    static BOOL (*useAlert)(id, SEL, UITraitCollection *);
    useCompact = (void *)presentationHook(regular, compact, "B@", ^BOOL(id self, UITraitCollection *traits) {
        return traits && traits.userInterfaceIdiom == UIUserInterfaceIdiomPhone ? YES :
            useCompact(self, compact, traits);
    });
    useAlert = (void *)presentationHook(regular, alert, "B@", ^BOOL(id self, UITraitCollection *traits) {
        return traits && traits.userInterfaceIdiom == UIUserInterfaceIdiomPhone ? NO :
            useAlert(self, alert, traits);
    });
}

static void preferPhoneActions(void) {
    Class factory = object_getClass(objc_getClass("UIInterfaceActionConcreteVisualStyleFactory_iOS"));
    SEL select = sel_registerName("styleForTraitCollection:presentationStyle:");
    static id (*original)(id, SEL, id, NSInteger);
    original = (void *)presentationHook(factory, select, "@@q", ^id(id self, id traits, NSInteger style) {
        id result = original(self, select, traits, style);
        NSString *name = NSStringFromClass([result class]);
        if (![name hasSuffix:@"_iOSMacAlert"] && ![name hasSuffix:@"_iOSMacSheet"]) return result;
        NSString *phone = [name stringByReplacingOccurrencesOfString:@"_iOSMac" withString:@"_iOS"];
        return [NSClassFromString(phone) new] ?: result;
    });

    Class view = objc_getClass("_UIAlertControllerPhoneTVMacView");
    SEL horizontal = sel_registerName("_canLayOutActionsHorizontally");
    static BOOL (*canFit)(id, SEL);
    canFit = (void *)presentationHook(view, horizontal, "B", ^BOOL(id self) {
        UIAlertController *alert = presentationObject(self, "alertController");
        if ([alert isKindOfClass:UIAlertController.class] && alert.actions.count > 2) return NO;
        return canFit(self, horizontal);
    });
}

static void dimBehindAlert(Class style) {
    SEL animate = sel_registerName("animateAlertControllerView:ofAlertController:forPresentation:"
        "inContainerView:descendantOfContainerView:duration:completionBlock:");
    static void (*original)(id, SEL, id, id, BOOL, id, id, double, id);
    original = (void *)presentationHook(style, animate, "v@@B@@d@",
        ^(id self, id view, id alert, BOOL presenting, id container, id child, double duration, id done) {
            original(self, animate, view, alert, presenting, container, child, duration, done);
            UIView *backdrop = presentationObject(alert, "_dimmingView");
            if (![backdrop isKindOfClass:UIView.class]) return;
            backdrop.hidden = NO;
            backdrop.alpha = presenting ? 0 : 1;
            [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionAllowUserInteraction
                              animations:^{ backdrop.alpha = presenting ? 1 : 0; } completion:nil];
        });
}

__attribute__((constructor)) static void installPhoneAlerts(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    Class style = objc_getClass("UIAlertControllerVisualStyleAlert");
    presentationHook(style, sel_registerName("permittedActionLayoutDirection"), "q",
                     ^NSInteger(id self) { return 3; });
    presentationHook(style, sel_registerName("_marginAroundActionGroup"), "d",
                     ^CGFloat(id self) { return 16; });
    presentationHook(style, sel_registerName("contentBackdropView"), "@", ^id(id self) { return nil; });
    presentationHook(style, sel_registerName("marginAboveTitleLabelFirstBaseline"), "d",
                     ^CGFloat(id self) { return 38; });
    SEL above = sel_registerName("marginAboveMessageLabelFirstBaseline");
    static CGFloat (*top)(id, SEL);
    top = (void *)presentationHook(style, above, "d", ^CGFloat(id self) {
        CGFloat margin = top(self, above);
        return margin == 25 ? 26 : margin;
    });
    SEL below = sel_registerName("marginBelowMessageLabelLastBaseline");
    static CGFloat (*bottom)(id, SEL);
    bottom = (void *)presentationHook(style, below, "d", ^CGFloat(id self) {
        id descriptor = presentationObject(self, "descriptor");
        SEL hasFields = sel_registerName("hasTextfields");
        if (!presentationMethod(object_getClass(descriptor), hasFields, "B")) return bottom(self, below);
        return ((BOOL (*)(id, SEL))objc_msgSend)(descriptor, hasFields) ? 20 : 8;
    });
    presentationHook(objc_getClass("_UIAlertControllerInterfaceActionGroupView"),
                     sel_registerName("_topLevelItemsMargin"), "d", ^CGFloat(id self) { return 0; });
    presentationHook(objc_getClass("UIInterfaceActionConcreteVisualStyle_iOSAlert"),
                     sel_registerName("contentCornerRadius"), "d", ^CGFloat(id self) { return 34; });
    // Tablet action sheets use a regular-width, anchored presentation.
    if (!getenv("APPSIM_IPAD")) {
        retainActionSheetStyle();
        adaptActionSheet();
    }
    preferPhoneActions();
    dimBehindAlert(style);
}
