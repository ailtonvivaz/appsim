// UIKit resolves menu actions before asking the host to present them. Retain
// the resolved configuration and build the presentation in the phone scene.
#import "presentation_method.h"

@protocol AppsimMenuPresentation
- (id)initWithPresentingViewController:(id)presenter configuration:(id)configuration
                                 style:(id)style outgoingPresentation:(id)previous;
@end

@interface AppsimMenuRequest : NSObject
@property(nonatomic, weak) id interaction;
@property(nonatomic, strong) id configuration;
@property(nonatomic, strong) id style;
@property(nonatomic, strong) id context;
@property(nonatomic) BOOL requested;
@end
@implementation AppsimMenuRequest
@end

// Accessed only during the synchronous UIKit call on the main thread. Nested
// interactions install their own request and restore their caller in finally.
static AppsimMenuRequest *active;

static void resolveLayout(id interaction, id configuration, id style) {
    SEL prepare = sel_registerName("_rootMenuPreparedForDisplayWithMenu:firstResponder:");
    if (presentationMethod(object_getClass(interaction), prepare, "@@@")) {
        id menu = presentationObject(configuration, "menu");
        id target = presentationObject(configuration, "firstResponderTarget");
        id root = menu ? ((id (*)(id, SEL, id, id))objc_msgSend)(interaction, prepare, menu, target) : nil;
        if (root) presentationSet(configuration, "setMenu:", root);
    }
    SEL read = sel_registerName("preferredLayout");
    SEL resolve = sel_registerName("_actualLayoutForPreferredLayout:withConfiguration:");
    SEL write = sel_registerName("setPreferredLayout:");
    if (!presentationMethod(object_getClass(style), read, "q") ||
        !presentationMethod(object_getClass(interaction), resolve, "qq@") ||
        !presentationMethod(object_getClass(style), write, "vq")) return;
    NSUInteger preferred = ((NSUInteger (*)(id, SEL))objc_msgSend)(style, read);
    NSUInteger layout = ((NSUInteger (*)(id, SEL, NSUInteger, id))objc_msgSend)(
        interaction, resolve, preferred, configuration);
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(style, write, layout);
}

static id createMenu(Class cls, id owner, id presenter, AppsimMenuRequest *request) {
    id configuration = request.configuration;
    resolveLayout(owner, configuration, request.style);
    id<AppsimMenuPresentation> allocated = [cls alloc];
    id result = [allocated initWithPresentingViewController:presenter configuration:configuration
                   style:request.style outgoingPresentation:presentationObject(owner, "outgoingPresentation")];
    if (!result || !presentationSet(result, "setDelegate:", owner)) return nil;
    id key = presentationObject(configuration, "identifier");
    if (key) {
        NSMutableDictionary *presentations = presentationObject(owner, "presentationsByIdentifier");
        if (!presentations) {
            presentations = [NSMutableDictionary dictionary];
            presentationSet(owner, "setPresentationsByIdentifier:", presentations);
        }
        if ([presentations isKindOfClass:NSMutableDictionary.class]) presentations[key] = result;
    }
    return result;
}

__attribute__((constructor)) static void installPhoneMenu(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    Class interaction = UIContextMenuInteraction.class;
    Class presentation = objc_getClass("_UIContextMenuPresentation");
    Class bar = objc_getClass("_UIMenuBarController");
    SEL initialize = @selector(initWithPresentingViewController:configuration:style:outgoingPresentation:);
    SEL fulfill = sel_registerName("_fulfilledConfigurationForConfiguration:atLocation:");
    SEL context = sel_registerName("_menuBarContextForFirstResponder:style:");
    SEL show = sel_registerName("buildAndShowContextMenu:inView:locationInOwningView:context:didCloseBlock:");
    SEL make = sel_registerName("clickPresentationInteraction:presentationForPresentingViewController:");
    if (!presentationMethod(presentation, initialize, "@@@@@") ||
        !presentationMethod(presentation, sel_registerName("setDelegate:"), "v@") ||
        !presentationMethod(interaction, fulfill, "@@P") ||
        !presentationMethod(interaction, context, "@@@") ||
        !presentationMethod(bar, show, "v@@P@@") ||
        !presentationMethod(interaction, make, "@@@")) return;

    static id (*resolve)(id, SEL, id, CGPoint);
    resolve = (void *)presentationHook(interaction, fulfill, "@@P", ^id(id self, id config, CGPoint point) {
        id result = resolve(self, fulfill, config, point);
        if (NSThread.isMainThread && active.interaction == self) active.configuration = result;
        return result;
    });
    static id (*menuContext)(id, SEL, id, id);
    menuContext = (void *)presentationHook(interaction, context, "@@@", ^id(id self, id target, id style) {
        id result = menuContext(self, context, target, style);
        if (NSThread.isMainThread && active.interaction == self) {
            active.style = style;
            active.context = result;
        }
        return result;
    });
    static void (*showMenu)(id, SEL, id, id, CGPoint, id, id);
    showMenu = (void *)presentationHook(bar, show, "v@@P@@",
        ^(id self, id menu, id view, CGPoint point, id ctx, id completion) {
            if (NSThread.isMainThread && active.configuration && active.style && active.context == ctx) {
                active.requested = YES;
                return;
            }
            showMenu(self, show, menu, view, point, ctx, completion);
        });

    // A long press can lack a lifted source view on this host. Use the
    // configuration's resolved preview only for UIKit context menus.
    SEL preview = sel_registerName("primaryEffectPreview");
    static id (*primary)(id, SEL);
    primary = (void *)presentationHook(objc_getClass("_UIClickPresentationInteraction"), preview, "@",
        ^id(id self) {
            id result = primary(self, preview);
            if (result) return result;
            id pending = presentationObject(self, "pendingPresentation");
            if (![pending isKindOfClass:presentation]) return nil;
            return presentationObject(presentationObject(pending, "menuConfiguration"), "resolvedSourcePreview");
        });

    static id (*build)(id, SEL, id, id);
    build = (void *)presentationHook(interaction, make, "@@@", ^id(id self, id click, id from) {
        if (!NSThread.isMainThread || !from) return build(self, make, click, from);
        AppsimMenuRequest *outer = active;
        AppsimMenuRequest *request = [AppsimMenuRequest new];
        request.interaction = self;
        active = request;
        id result;
        @try {
            result = build(self, make, click, from);
        } @finally {
            active = outer;
        }
        if (result || !request.requested) return result;
        return createMenu(presentation, self, from, request);
    });
}
