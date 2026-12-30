#pragma once

#import "permission_requests.h"
#import "permission_store.h"
#import "location.h"
#import <objc/runtime.h>
#include <unistd.h>

// Private adapters for the platform selectors compiled into the agent.
// The driver and app callbacks share the same checked state store.
#define LATER dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
static NSMutableSet<NSString *> *done;

static NSString *P(NSString *key) {
    return appsim_permissions_current()[key] ?: @"undetermined";
}

static BOOL yes(NSString *key) {
    NSString *choice = P(key);
    return ![choice isEqual:@"undetermined"] && ![choice isEqual:@"denied"];
}

static NSInteger st(NSString *key, NSInteger granted) {
    NSString *choice = P(key);
    if ([choice isEqual:@"undetermined"]) return 0;
    if ([choice isEqual:@"denied"]) return 2;
    if ([choice isEqual:@"limited"]) return 4;
    if ([choice isEqual:@"always"]) return 3;
    return granted;
}

static void keep(NSString *key, NSString *choice) {
    if (!appsim_permissions_change(key, choice)) _exit(77);
}

static void ask(NSString *key, NSString *kind, void (^completion)(void)) {
    appsim_request_permission(key, kind, completion);
}

static void put(NSString *type, NSString *selector, BOOL classMethod, id block) {
    NSString *key = [NSString stringWithFormat:@"%@%d%@", type, classMethod, selector];
    Class target = NSClassFromString(type);
    if (!target || [done containsObject:key]) return;
    if (classMethod) target = object_getClass(target);
    SEL name = NSSelectorFromString(selector);
    Method method = class_getInstanceMethod(target, name);
    if (!method) return;
    [done addObject:key];
    class_replaceMethod(target, name, imp_implementationWithBlock(block), method_getTypeEncoding(method));
}
