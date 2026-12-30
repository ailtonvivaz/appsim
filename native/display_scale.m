#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The host should map one UIKit point to one window point. The phone's
// display scale and the output pixel density are selected separately.
static CGFloat pointScale(__unused id target, __unused SEL selector) {
    return 1;
}

static void installPointScale(Class target, const char *className, const char *name) {
    Method method = target ? class_getClassMethod(target, sel_registerName(name)) : NULL;
    char result[16] = {0};
    if (method) method_getReturnType(method, result, sizeof(result));
    if (!method || method_getNumberOfArguments(method) != 2 || strcmp(result, @encode(CGFloat))) {
        fprintf(stderr, "appsim: window scale unavailable for +[%s %s]\n", className, name);
        return;
    }
    method_setImplementation(method, (IMP)pointScale);
}

// Called from the window hooks. The desktop controller can first appear
// after UIApplicationMain, so leave installation pending until it exists.
void scale_hook(void) {
    static BOOL installed;
    if (installed || !getenv("APPSIM_PHONE")) return;
    const char *name = "UINSSceneViewController";
    Class controller = objc_getClass(name);
    if (!controller) return;
    // Window hooks run on main and may re-enter during class setup.
    installed = YES;
    installPointScale(controller, name, "defaultUIScaleFactorForIdiom");
    installPointScale(controller, name, "defaultUIScaleFactorForWindows");
}

// UIKit caches the scale on first use. Install the idiom defaults before
// the other constructors create views or request font metrics.
__attribute__((constructor(101))) static void installDisplayScale(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    const char *name = "_UIiOSMacIdiomManager";
    Class manager = objc_getClass(name);
    installPointScale(manager, name, "padScaleFactor");
    installPointScale(manager, name, "sceneScaleFactor");

    // The phone profile uses semibold for UIKit's bold system font.
    if (getenv("APPSIM_IPAD")) return;
    Method bold = class_getClassMethod(UIFont.class, @selector(boldSystemFontOfSize:));
    if (!bold) return;
    IMP replacement = imp_implementationWithBlock(^UIFont *(__unused id target, CGFloat size) {
        return [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    });
    method_setImplementation(bold, replacement);
}
