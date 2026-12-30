// Keep UIKit presentations inside the same captured scene as their presenter.
#import "presentation_method.h"

typedef struct { CGFloat topLeft, bottomLeft, bottomRight, topRight; } SheetCorners;

static void keepPresentationsInScene(void) {
    // Different UIKit versions place these overrides on different classes.
    // Scan owned methods once, without sending messages to app-defined classes.
    SEL separate = sel_registerName("_canPresentInSeparateScene");
    SEL same = sel_registerName("_forcePresentationInPresenterScene");
    SEL bridge = sel_registerName("_bridgeAlertToHostIfPossibleOnWindow:");
    SEL defer = sel_registerName("_createBridgedAlertOrDefer");
    IMP yes = imp_implementationWithBlock(^BOOL(id self) { return YES; });
    IMP no = imp_implementationWithBlock(^BOOL(id self) { return NO; });
    IMP noWindow = imp_implementationWithBlock(^BOOL(id self, id window) { return NO; });
    unsigned count = 0;
    Class *classes = objc_copyClassList(&count);
    for (unsigned i = 0; i < count; ++i) {
        const char *image = class_getImageName(classes[i]);
        if (!image || (!strstr(image, "/UIKitCore.framework/") && !strstr(image, "/UIKit.framework/")))
            continue;
        unsigned size = 0;
        Method *methods = class_copyMethodList(classes[i], &size);
        for (unsigned j = 0; j < size; ++j) {
            Method m = methods[j];
            SEL sel = method_getName(m);
            if (sel == bridge && presentationMatches(m, "B@")) method_setImplementation(m, noWindow);
            if ((sel == same || sel == separate || sel == defer) && presentationMatches(m, "B"))
                method_setImplementation(m, sel == same ? yes : no);
        }
        free(methods);
    }
    free(classes);
}

static void compactDatePicker(void) {
    Class phone = objc_getClass("_UIDatePickerIOSCompactView");
    Class desktop = objc_getClass("_UIDatePickerMacCompactView");
    if (!phone || !desktop || [phone isSubclassOfClass:desktop] ||
        ![phone isSubclassOfClass:UIView.class]) return;
    Class meta = object_getClass(desktop);
    SEL alloc = @selector(allocWithZone:);
    static void *(*original)(id, SEL, void *);
    original = (void *)presentationHook(meta, alloc, "@^", ^void *(Class cls, void *zone) {
        if (cls != desktop) return original(cls, alloc, zone);
        return (__bridge_retained void *)[phone alloc];
    });
}

__attribute__((constructor)) static void installPresentations(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    @autoreleasepool {
        keepPresentationsInScene();
        compactDatePicker();
        Class sheet = objc_getClass("_UISheetPresentationMetrics");
        for (NSString *name in @[@"minimumEdgeAttachedCornerRadii", @"minimumFloatingCornerRadii"]) {
            presentationHook(sheet, NSSelectorFromString(name), "R", ^SheetCorners(id self) {
                return (SheetCorners){38, 55.5, 55.5, 38};
            });
        }
        presentationHook(sheet, sel_registerName("wantsDimming"), "B", ^BOOL(id self) { return YES; });
        presentationHook(objc_getClass("UIDropShadowView"), sel_registerName("_updateRimTreatment"),
                         "v", ^(id self) {});
        Class chrome = objc_getClass("_UIPopoverShapeLayerChromeView");
        if (chrome) {
            presentationHook(object_getClass(objc_getClass("_UIPopoverStandardChromeView")),
                             sel_registerName("standardChromeViewClass"), "#", ^Class(id self) {
                return chrome;
            });
        }
    }
}
