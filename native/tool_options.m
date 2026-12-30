#import "tool_options.h"
#import "biometrics.h"
#import "regional_clock.h"
#import "motion.h"
#import "bluetooth.h"
#import "user_notifications.h"
#import "sample_libraries.h"
#import "diagnostics.h"
#import "network_flows.h"
#import "audio_output.h"
#import "metro.h"

static NSDictionary *installed;

BOOL appsim_tools_install(uint16_t port) {
    const char *raw = getenv("APPSIM_TOOL_OPTIONS");
    if (!raw) return YES;
    size_t length = strnlen(raw, 1024);
    if (!length || length == 1024) return NO;
    NSData *data = [NSData dataWithBytes:raw length:length];
    if (unsetenv("APPSIM_TOOL_OPTIONS")) return NO;
    NSDictionary *flags = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![flags isKindOfClass:NSDictionary.class] || !flags.count) return NO;
    NSArray *known = @[
        @"synthetic_biometrics",
        @"simulated_clock",
        @"synthetic_motion",
        @"synthetic_bluetooth",
        @"synthetic_notifications",
        @"sample_libraries",
        @"diagnostics",
        @"capture_network",
        @"capture_audio",
        @"loopback_proxy",
    ];
    for (NSString *key in flags) {
        id value = flags[key];
        if ([key isEqual:@"metro_port"]) {
            if (!port || flags[@"loopback_proxy"] || ![value isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() ||
                CFNumberIsFloatType((__bridge CFNumberRef)value) || ![value isEqual:@(port)]) return NO;
        } else if (![known containsObject:key] || value != (__bridge id)kCFBooleanTrue) {
            return NO;
        }
    }
    BOOL capture = flags[@"capture_network"] != nil;
    BOOL proxy = flags[@"loopback_proxy"] != nil;
    if ((capture || proxy) && !appsim_network_install(port, capture, proxy)) return NO;
    if (flags[@"metro_port"] && !appsim_metro_install(port)) return NO;
    if (flags[@"synthetic_biometrics"] && !appsim_biometrics_install()) return NO;
    if (flags[@"simulated_clock"] && !appsim_regional_clock_install()) return NO;
    if (flags[@"synthetic_motion"] && !appsim_motion_install()) return NO;
    if (flags[@"synthetic_bluetooth"] && !appsim_bluetooth_install()) return NO;
    if (flags[@"synthetic_notifications"] && !appsim_user_notifications_install()) return NO;
    if (flags[@"sample_libraries"] && !appsim_sample_libraries_install()) return NO;
    if (flags[@"diagnostics"] && !appsim_diagnostics_install()) return NO;
    if (flags[@"capture_audio"] && !appsim_audio_output_install()) return NO;
    installed = [flags copy];
    return YES;
}

NSDictionary *appsim_tools_installed(void) {
    return installed;
}

NSDictionary *appsim_tools_ui(NSDictionary *request) {
    if (!installed) return nil;
    NSDictionary *reply;
    if (installed[@"synthetic_biometrics"] && (reply = appsim_biometrics_command(request))) return reply;
    if (installed[@"simulated_clock"] && (reply = appsim_regional_clock_command(request))) return reply;
    if (installed[@"synthetic_motion"] && (reply = appsim_motion_command(request))) return reply;
    if (installed[@"synthetic_bluetooth"] && (reply = appsim_bluetooth_command(request))) return reply;
    if (installed[@"synthetic_notifications"] && (reply = appsim_user_notifications_command(request))) return reply;
    if (installed[@"sample_libraries"] && (reply = appsim_sample_libraries_command(request))) return reply;
    if (installed[@"metro_port"] && (reply = appsim_metro_command(request))) return reply;
    return nil;
}

NSDictionary *appsim_tools_worker(NSDictionary *request) {
    if (!installed) return nil;
    NSDictionary *reply;
    if (installed[@"diagnostics"] && (reply = appsim_diagnostics_command(request))) return reply;
    if (installed[@"capture_network"] && (reply = appsim_network_command(request))) return reply;
    if (installed[@"capture_audio"] && (reply = appsim_audio_output_command(request))) return reply;
    return nil;
}
