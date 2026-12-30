#pragma once

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>

// Only replace a UIKit method if its complete arm64 calling convention is
// known. Use q for 64-bit ordinals, P for CGPoint, Z for CGSize, F for
// CGRect and R for four corner radii.
static inline BOOL presentationType(const char *actual, char expected) {
    if (!actual || !*actual) return NO;
    while (*actual && strchr("rnNoORV", *actual)) ++actual;
    switch (expected) {
        case 'q': return *actual == 'q' || *actual == 'Q';
        case 'B': return *actual == 'B' || *actual == 'c';
        case 'P': return strcmp(actual, @encode(CGPoint)) == 0;
        case 'Z': return strcmp(actual, @encode(CGSize)) == 0;
        case 'F': return strcmp(actual, @encode(CGRect)) == 0;
        case 'R': {
            const char *fields = strchr(actual, '=');
            return *actual == '{' && fields && strcmp(fields, "=dddd}") == 0;
        }
        default: return *actual == expected;
    }
}

static inline BOOL presentationMatches(Method method, const char *signature) {
    if (!method || method_getNumberOfArguments(method) != strlen(signature) + 1) return NO;
    char type[256] = {};
    method_getReturnType(method, type, sizeof type - 1);
    if (!presentationType(type, signature[0])) return NO;
    for (unsigned i = 1; signature[i]; ++i) {
        method_getArgumentType(method, i + 1, type, sizeof type - 1);
        if (!presentationType(type, signature[i])) return NO;
    }
    return YES;
}

static inline Method presentationMethod(Class cls, SEL sel, const char *signature) {
    Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
    return presentationMatches(method, signature) ? method : NULL;
}

static inline IMP presentationHook(Class cls, SEL sel, const char *signature, id block) {
    Method method = presentationMethod(cls, sel, signature);
    if (!method) return NULL;
    IMP original = method_getImplementation(method);
    class_replaceMethod(cls, sel, imp_implementationWithBlock(block), method_getTypeEncoding(method));
    return original;
}

static inline id presentationObject(id receiver, const char *name) {
    SEL sel = sel_registerName(name);
    if (!presentationMethod(object_getClass(receiver), sel, "@")) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(receiver, sel);
}

static inline BOOL presentationSet(id receiver, const char *name, id value) {
    SEL sel = sel_registerName(name);
    if (!presentationMethod(object_getClass(receiver), sel, "v@")) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(receiver, sel, value);
    return YES;
}
