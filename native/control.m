// Private channel. The public protocol and all authorization live in the Rust engine.
#import "window_access.h"
#import "media_capture.h"
#import "camera_source.h"
#import "camera_session.h"
#import "microphone_session.h"
#import "microphone_wave.h"
#import "permission_store.h"
#import "console.h"
#import "announcements.h"
#import "tool_options.h"
#import "regional_clock.h"
#include <sys/socket.h>
#include <sys/uio.h>
#import "phone_fidelity.h"
#import "phone_keyboard.h"
#import "interaction.h"
#import "simulation.h"
#import "web_snapshot.h"
#import "web_policy.h"
#import "accessibility.h"
#import "lifecycle.h"
#import "home.h"
#import "launch_options.h"
#import "initial_url.h"
#import "network_observer.h"
#import "parent_guard.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

extern void appsim_set_app_rate(int fps);

static BOOL cameraInstalled;
static BOOL microphoneInstalled;
static NSString *consoleLevel;
static BOOL announcementsInstalled;

static int take_fd(const char *key) {
    const char *value = getenv(key);
    int fd = value ? atoi(value) : -1;
    unsetenv(key);
    if (fd < 3 || fcntl(fd, F_SETFD, FD_CLOEXEC)) _exit(75);
    return fd;
}

// This watcher is independent of UIKit and the command reader. Only the
// direct parent holds the other end, including during image replacement.
static AppsimPulse parent_pulse;

static void *watch_parent(void *context) {
    int fd = (int)(intptr_t)context;
    appsim_parent_present(fd, &parent_pulse, 1);
    _exit(76);
}

static uint64_t now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000;
}

static NSDictionary *surface(void) {
    // A partially connected scene cannot establish initial URL delivery.
    if (!appsim_initial_url_ready()) return nil;
    static uint64_t revision;
    static __weak UIWindow *previous;
    static CGSize size;
    static UIInterfaceOrientation orientation;
    UIWindow *window = windows().firstObject;
    if (!window || !window.rootViewController || window.bounds.size.height <= 0 ||
        window.bounds.size.width <= 0) {
        previous = nil;
        return nil;
    }
    if (previous != window || !CGSizeEqualToSize(window.bounds.size, size)
            || orientation != window.windowScene.interfaceOrientation) {
        // A client can request a tree before the next layout turn. Do not
        // publish the resized surface with keys from the previous orientation.
        appsim_keyboard_sync_window(window);
        revision++;
        previous = window;
        size = window.bounds.size;
        orientation = window.windowScene.interfaceOrientation;
    }
    static BOOL previousHome;
    BOOL home = appsim_background();
    if (home != previousHome) {
        previousHome = home;
        revision++;
    }
    if (home) {
        appsim_home_sync(window);
        NSMutableDictionary *visual = [appsim_phone_visual(window) mutableCopy];
        visual[@"statusBarVisible"] = @NO;
        visual[@"statusBarHeight"] = @0;
        [visual removeObjectForKey:@"statusBarStyle"];
        return @{@"width": @(size.width), @"height": @(size.height), @"revision": @(revision),
                 @"scale": @(window.traitCollection.displayScale), @"orientation": @(orientation),
                 @"screen": @"home", @"visual": visual};
    }
    return @{@"width": @(size.width), @"height": @(size.height), @"revision": @(revision),
             @"scale": @(window.traitCollection.displayScale), @"orientation": @(orientation),
             @"visual": appsim_phone_visual(window)};
}

static NSDictionary *ui_command(NSDictionary *request) {
    if (now_ms() >= [request[@"deadline"] unsignedLongLongValue]) return @{@"error": @"deadline"};
    if ([request[@"cmd"] isEqual:@"app_rate"]) {
        // The supervisor validates the integer before it reaches UIKit.
        int fps = [request[@"fps"] intValue];
        if (fps && (fps < 30 || fps > 60)) return @{@"error": @"invalid_request"};
        appsim_set_app_rate(fps);
        return @{@"fps": @(fps)};
    }
    NSDictionary *geometry = surface();
    if (!geometry) return @{@"error": @"no_surface"};
    NSString *command = request[@"cmd"];
    NSDictionary *tool = appsim_tools_ui(request);
    if (tool) return tool;
    if ([command isEqual:@"rotate"] || [command isEqual:@"app_state"]) appsim_pointer_cancel();
    if ([command isEqual:@"microphone"]) {
        if (!microphoneInstalled) return @{@"error": @"unsupported"};
        return appsim_microphone_session_status();
    }
    if ([command isEqual:@"microphone_source"]) {
        if (!microphoneInstalled) return @{@"error": @"unsupported"};
        if (!appsim_microphone_session_source(request[@"source"], request[@"media"],
                                               [request[@"repeat"] boolValue]))
            return @{@"error": @"invalid_request"};
        return @{@"dispatched": @YES};
    }
    if ([command isEqual:@"camera"]) {
        NSMutableDictionary *report = [appsim_camera_session_status() mutableCopy];
        report[@"source"] = @(appsim_camera_source_version());
        report[@"qr_enabled"] = appsim_camera_source_qr() ? @YES : @NO;
        return report;
    }
    if ([command isEqual:@"camera_source"]) {
        if (!cameraInstalled) return @{@"error": @"unsupported"};
        AppsimCameraCommit commit = request[@"commit"];
        if (commit) return commit() ? @{@"dispatched": @YES} : @{@"error": @"invalid_request"};
        NSNumber *source = request[@"source"];
        NSString *qr = request[@"qr"];
        if (![source isKindOfClass:NSNumber.class] || (qr && ![qr isKindOfClass:NSString.class]) ||
            !appsim_camera_source_set(source.integerValue, qr)) return @{@"error": @"invalid_request"};
        return @{@"dispatched": @YES};
    }
    NSDictionary *observed = [command isEqual:@"traffic"] ? appsim_traffic() : appsim_lifecycle(request);
    if (observed) {
        NSMutableDictionary *reply = [observed mutableCopy];
        if (!reply[@"error"] && !reply[@"dispatched"]) reply[@"geometry"] = geometry;
        return reply;
    }
    NSDictionary *simulation = appsim_simulation(request, geometry);
    if (simulation) return simulation;
    if ([command isEqual:@"geometry"]) {
        // Only the dedicated geometry query carries the viewer clock. Time
        // alone must never churn conditional trees or stable-capture hashes.
        if ([geometry[@"visual"][@"statusBarVisible"] boolValue]) {
            NSString *clock = appsim_regional_clock_status_time();
            if (clock) {
                NSMutableDictionary *visual = [geometry[@"visual"] mutableCopy];
                visual[@"statusBarTime"] = clock;
                NSMutableDictionary *decorated = [geometry mutableCopy];
                decorated[@"visual"] = visual;
                return @{@"geometry": decorated};
            }
        }
        return @{@"geometry": geometry};
    }
    if ([command isEqual:@"shot"]) {
        NSInteger scale = request[@"scale"] ? [request[@"scale"] integerValue] : 1;
        if (scale < 1 || scale > 3) return @{@"error": @"invalid_request"};
        UIImage *image = appsim_background() ?
            appsim_home_image(scale, appsim_home_version()) : shot_image(scale);
        NSData *png = image ? UIImagePNGRepresentation(image) : nil;
        if (!png.length || png.length > 16 * 1024 * 1024) return @{@"error": @"capture_failed"};
        return @{@"geometry": geometry, @"scale": @(scale), @"length": @(png.length), @"data": png};
    }
    if ([command isEqual:@"rotate"]) {
        NSString *error = look_set(@"orientation", request[@"orientation"]);
        return error ? @{@"error": @"unsupported"} : @{@"dispatched": @YES};
    }
    return @{@"error": @"unknown_command"};
}

static BOOL coordinate_number(id value) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID();
}

// Foundation may represent large JSON integers as NSDecimalNumber. Keep
// every cursor through UINT64_MAX without passing through a double.
static BOOL announcement_cursor(NSNumber *number, uint64_t *cursor) {
    if (!coordinate_number(number)) return NO;
    if ([number isKindOfClass:NSDecimalNumber.class]) {
        const char *digits = number.stringValue.UTF8String;
        if (!digits || *digits < '0' || *digits > '9') return NO;
        char *end;
        errno = 0;
        *cursor = strtoull(digits, &end, 10);
        return !errno && !*end;
    }
    if (CFNumberIsFloatType((__bridge CFNumberRef)number) ||
        [number compare:@0] == NSOrderedAscending) return NO;
    *cursor = number.unsignedLongLongValue;
    return YES;
}

// Observe the target in the same UI turn and the same filtered tree as
// the point. A UI callback may itself present a new window during a read.
static void read_tree(NSDictionary *request, uint64_t deadline, BOOL inspect,
                      void (^complete)(NSDictionary *)) {
    NSDictionary *geometry = surface();
    if (!geometry) {
        complete(@{@"error": @"no_surface"});
        return;
    }
    CGPoint point = CGPointZero;
    if (inspect) {
        NSNumber *revision = request[@"revision"];
        if (!coordinate_number(revision) || CFNumberIsFloatType((__bridge CFNumberRef)revision) ||
            [revision compare:@0] == NSOrderedAscending ||
            !coordinate_number(request[@"x"]) || !coordinate_number(request[@"y"])) {
            complete(@{@"error": @"invalid_request"});
            return;
        }
        if (![geometry[@"revision"] isEqual:revision]) {
            complete(@{@"error": @"stale_geometry"});
            return;
        }
        point = CGPointMake([request[@"x"] doubleValue], [request[@"y"] doubleValue]);
        if (!(point.x >= 0 && point.x < [geometry[@"width"] doubleValue] &&
              point.y >= 0 && point.y < [geometry[@"height"] doubleValue])) {
            complete(@{@"error": @"outside_surface"});
            return;
        }
    }
    if (appsim_background()) {
        complete(appsim_home_tree(geometry, inspect, point));
        return;
    }
    BOOL containers = [request[@"containers"] boolValue];
    AppsimAccessibility *snapshot = inspect
        ? [AppsimAccessibility readWindows:windows() containers:containers deadline:deadline point:point]
        : [AppsimAccessibility readWindows:windows() containers:containers deadline:deadline];
    NSDictionary *hit = snapshot.hit;
    if (inspect && ![geometry[@"revision"] isEqual:surface()[@"revision"]]) {
        complete(@{@"error": @"stale_geometry"});
        return;
    }
    if ([request[@"cmd"] isEqual:@"adjust"]) {
        NSString *target = request[@"target"], *direction = request[@"direction"];
        BOOL increment = [direction isEqual:@"increment"];
        if (![target isKindOfClass:NSString.class] || target.length != 64 ||
            (!increment && ![direction isEqual:@"decrement"])) {
            complete(@{@"error": @"invalid_request"});
            return;
        }
        NSObject *element = [snapshot adjustableTarget:target inWindows:windows()];
        if (![geometry[@"revision"] isEqual:surface()[@"revision"]]) {
            complete(@{@"error": @"stale_geometry"});
        } else if (now_ms() >= deadline) {
            complete(@{@"error": @"deadline"});
        } else if (!element) {
            complete(@{@"error": @"stale_target"});
        } else {
            if (increment) [element accessibilityIncrement];
            else [element accessibilityDecrement];
            complete(@{@"dispatched": @YES});
        }
        return;
    }
    if (snapshot.webViews.count) {
        // The web reader checks the revision again when it completes. Never
        // guess which native node received a hit through a partial web tree.
        appsim_web_snapshot(snapshot.webViews, snapshot.nodes, geometry, deadline, surface,
                            ^(NSDictionary *reply) {
            if ((inspect || snapshot.scrolling || snapshot.transitioning) && !reply[@"error"]) {
                NSMutableDictionary *result = reply.mutableCopy;
                if (inspect) result[@"hit"] = @{@"kind": @"partial"};
                if (snapshot.scrolling) result[@"scrolling"] = @YES;
                if (snapshot.transitioning) result[@"transitioning"] = @YES;
                complete(result);
            } else {
                complete(reply);
            }
        });
        return;
    }
    NSMutableDictionary *reply = [@{@"geometry": geometry, @"nodes": snapshot.nodes,
                                    @"partial": @(snapshot.partial)} mutableCopy];
    if (snapshot.scrolling) reply[@"scrolling"] = @YES;
    if (snapshot.transitioning) reply[@"transitioning"] = @YES;
    if (inspect) reply[@"hit"] = hit;
    complete(reply);
}

static NSDictionary *perform(NSDictionary *request) {
    static dispatch_once_t once;
    static dispatch_semaphore_t available;
    dispatch_once(&once, ^{ available = dispatch_semaphore_create(1); });
    uint64_t deadline = [request[@"deadline"] unsignedLongLongValue];
    uint64_t start = now_ms();
    if (start >= deadline || deadline - start > 5000) return @{@"error": @"deadline"};
    // These bounded snapshots do not wait for a potentially stalled UI.
    if ([request[@"cmd"] isEqual:@"stream_status"]) return stream_status();
    if ([request[@"cmd"] isEqual:@"stream_rate"]) {
        NSNumber *fps = request[@"fps"];
        if (!coordinate_number(fps) || CFNumberIsFloatType((__bridge CFNumberRef)fps) ||
            [fps compare:@0] == NSOrderedAscending || [fps compare:@60] == NSOrderedDescending)
            return @{@"error": @"invalid_request"};
        stream_rate(fps.intValue);
        return @{@"fps": fps};
    }
    @try {
        if ([request[@"cmd"] isEqual:@"camera_source"] &&
            [request[@"source"] isKindOfClass:NSString.class]) {
            if (!cameraInstalled) return @{@"error": @"unsupported"};
            BOOL off = [request[@"source"] isEqual:@"off"];
            if (!off && (![request[@"source"] isEqual:@"png"] || !request[@"media"]))
                return @{@"error": @"invalid_request"};
            AppsimCameraCommit commit = appsim_camera_prepare(off ? nil : request[@"media"]);
            if (!commit) return @{@"error": @"invalid_request"};
            request = @{@"cmd": @"camera_source", @"commit": commit, @"deadline": @(deadline)};
        }
        NSDictionary *tool = appsim_tools_worker(request);
        if (tool) return tool;
    } @catch (NSException *exception) {
        return @{@"error": @"agent_exception"};
    }
    if ([request[@"cmd"] isEqual:@"console"]) {
        if (!consoleLevel) return @{@"error": @"unsupported"};
        return appsim_console_read([request[@"after"] unsignedLongLongValue],
                                   [request[@"limit"] unsignedIntegerValue]);
    }
    if ([request[@"cmd"] isEqual:@"announcements"]) {
        if (!announcementsInstalled) return @{@"error": @"unsupported"};
        uint64_t after;
        NSNumber *limit = request[@"limit"] ?: @16;
        if (!announcement_cursor(request[@"after"] ?: @0, &after) ||
            !coordinate_number(limit) || CFNumberIsFloatType((__bridge CFNumberRef)limit) ||
            [limit compare:@1] == NSOrderedAscending || [limit compare:@16] == NSOrderedDescending)
            return @{@"error": @"invalid_request"};
        return appsim_announcements_read(after, limit.unsignedIntegerValue);
    }
    // A timed-out operation can still own the main queue. Keep at most one
    // block outstanding. The serial control reader may spend a new read's
    // own budget waiting for the old block, without scheduling a replay.
    // New writes never wait behind a dispatch of uncertain outcome.
    start = now_ms();
    if (start >= deadline) return @{@"error": @"deadline"};
    dispatch_time_t limit = dispatch_time(DISPATCH_TIME_NOW, (deadline - start) * NSEC_PER_MSEC);
    dispatch_time_t admission = [request[@"readOnly"] boolValue] ? limit : DISPATCH_TIME_NOW;
    if (dispatch_semaphore_wait(available, admission)) return @{@"error": @"ui_stalled"};
    if (now_ms() >= deadline) {
        dispatch_semaphore_signal(available);
        return @{@"error": @"deadline"};
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSDictionary *result;
    void (^complete)(NSDictionary *) = ^(NSDictionary *reply) {
        if (result) return; // A late completion must not release a second slot.
        result = reply ?: @{@"error": @"agent_exception"};
        dispatch_semaphore_signal(available);
        dispatch_semaphore_signal(done);
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (now_ms() >= deadline) {
                complete(@{@"error": @"deadline"});
                return;
            }
            if (appsim_interact(request, surface, complete)) return;
            BOOL inspect = [request[@"cmd"] isEqual:@"hit_test"] ||
                           [request[@"cmd"] isEqual:@"adjust"];
            if (inspect || [request[@"cmd"] isEqual:@"tree"]) {
                read_tree(request, deadline, inspect, complete);
                return;
            }
            NSDictionary *reply = ui_command(request);
            if (appsim_background() && ([request[@"cmd"] isEqual:@"rotate"] ||
                                        [request[@"cmd"] isEqual:@"appearance"])) {
                appsim_home_sync(windows().firstObject);
            }
            complete(reply);
        } @catch (NSException *exception) {
            complete(@{@"error": @"agent_exception"});
        }
    });
    if (dispatch_semaphore_wait(done, limit))
        return @{@"error": @"ui_stalled"};
    return result;
}

static void serve_control(int fd) {
    FILE *input = fdopen(fd, "r");
    FILE *output = fdopen(dup(fd), "w");
    if (!input || !output) _exit(75);
    @autoreleasepool {
        NSMutableDictionary *hello = [@{@"version": @2, @"pid": @(getpid()),
                                        @"synthetic_camera": @(cameraInstalled)} mutableCopy];
        if (microphoneInstalled) hello[@"synthetic_microphone"] = @YES;
        if (consoleLevel) hello[@"console_level"] = consoleLevel;
        if (announcementsInstalled) hello[@"capture_announcements"] = @YES;
        if (appsim_tools_installed()) hello[@"tools"] = appsim_tools_installed();
        NSData *bytes = [NSJSONSerialization dataWithJSONObject:hello options:0 error:nil];
        if (!bytes.length || fwrite(bytes.bytes, 1, bytes.length, output) != bytes.length ||
            fputc('\n', output) == EOF || fflush(output)) _exit(75);
    }
    // Preserve the public 64 KiB request bound after adding sequence and deadline.
    const size_t capacity = 65536 + 1024;
    char *line = malloc(capacity);
    if (!line) _exit(75);
    while (fgets(line, (int)capacity, input)) @autoreleasepool {
        if (!strchr(line, '\n')) break;
        NSData *raw = [NSData dataWithBytes:line length:strlen(line)];
        NSDictionary *request = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
        if (![request isKindOfClass:NSDictionary.class]) break;
        if (request[@"media_bytes"]) {
            NSUInteger size = [request[@"media_bytes"] unsignedIntegerValue];
            if (!size || size > 8 * 1024 * 1024) break;
            NSMutableData *bytes = [NSMutableData dataWithLength:size];
            if (!bytes || fread(bytes.mutableBytes, 1, size, input) != size) break;
            NSMutableDictionary *payload = [request mutableCopy];
            payload[@"media"] = bytes;
            request = payload;
        }
        NSMutableDictionary *result = [perform(request) mutableCopy];
        NSData *bytes = result[@"data"];
        [result removeObjectForKey:@"data"];
        result[@"sequence"] = request[@"sequence"];
        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        if (!json || json.length > 4 * 1024 * 1024) {
            json = [NSJSONSerialization dataWithJSONObject:@{@"error": @"oversize",
                @"sequence": request[@"sequence"]} options:0 error:nil];
        }
        if (fwrite(json.bytes, 1, json.length, output) != json.length || fputc('\n', output) == EOF) break;
        if (bytes && fwrite(bytes.bytes, 1, bytes.length, output) != bytes.length) break;
        if (fflush(output)) break;
        // Includes automatic health probes among the reads that must
        // leave the idle capture schedule alone.
        if (![request[@"readOnly"] boolValue]) stream_wake();
    }
    free(line);
    fclose(input);
    fclose(output);
}

static void serve_video(int channel) {
    // A viewer receives a fresh socket and encoder for each subscription.
    static atomic_uint subscriptions;
    dispatch_queue_t encoder = dispatch_queue_create("appsim.encoder", NULL);
    for (;;) @autoreleasepool {
        uint8_t options;
        struct iovec data = {&options, 1};
        union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control;
        struct msghdr message = {.msg_iov = &data, .msg_iovlen = 1,
            .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
        if (recvmsg(channel, &message, 0) != 1) break;
        struct cmsghdr *header = CMSG_FIRSTHDR(&message);
        if (!header || header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS ||
            header->cmsg_len != CMSG_LEN(sizeof(int))) break;
        int fps = options & 63;
        int scale = 1 + (options >> 6);
        int fd;
        memcpy(&fd, CMSG_DATA(header), sizeof fd);
        if (fps < 1 || fps > 60 || scale > 3) { close(fd); continue; }
        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
        struct timeval timeout = {.tv_sec = 2};
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        // One active encoder and one pending reconnect. Refuse further
        // viewers instead of keeping unbounded descriptors in a socket.
        if (atomic_fetch_add(&subscriptions, 1) >= 2) {
            atomic_fetch_sub(&subscriptions, 1);
            const char busy[] = "{\"error\":\"busy\"}\n";
            send(fd,busy,sizeof(busy)-1,MSG_DONTWAIT);
            close(fd);
            continue;
        }
        uint64_t limit = now_ms() + 5000;
        dispatch_async(encoder, ^{
            @autoreleasepool {
                if (now_ms() < limit) stream_serve(fd, fps, 0, scale);
                close(fd);
                atomic_fetch_sub(&subscriptions, 1);
            }
        });
    }
    close(channel);
}

__attribute__((constructor)) static void start_private_agent(void) {
    if (!getenv("APPSIM_GUARD")) _exit(75);
    int guard = take_fd("APPSIM_GUARD");
    const char *deadlines = getenv("APPSIM_PULSE");
    char extra;
    if (!deadlines || sscanf(deadlines, "%llu:%llu%c", &parent_pulse.awake_until,
                             &parent_pulse.owner_until, &extra) != 2 ||
        !parent_pulse.awake_until || !parent_pulse.owner_until) _exit(75);
    unsetenv("APPSIM_PULSE");
    appsim_handoff_pause("after-exec");
    if (!appsim_parent_present(guard, &parent_pulse, 0) ||
        !appsim_launch_open(getenv("APPSIM_LAUNCH_UNTIL"))) _exit(76);
    unsetenv("APPSIM_LAUNCH_UNTIL");
    pthread_t watcher;
    if (pthread_create(&watcher, NULL, watch_parent, (void *)(intptr_t)guard)) _exit(75);
    pthread_detach(watcher);
    appsim_phone_install();
    const char *rate = getenv("APPSIM_APP_RATE");
    if (rate) {
        int fps = atoi(rate);
        if (fps < 30 || fps > 60) _exit(75);
        unsetenv("APPSIM_APP_RATE");
        appsim_set_app_rate(fps);
    }
    appsim_traffic_install();
    uint16_t loopbackPort = 0;
    @autoreleasepool {
        const char *port = getenv("APPSIM_LOOPBACK_PORT");
        if (port && *port) loopbackPort = (uint16_t)strtoul(port, NULL, 10);
        if (!port || (*port && !appsim_web_limit(port)) || unsetenv("APPSIM_LOOPBACK_PORT"))
            _exit(75);
    }
    // The engine clears inherited environment variables and authorizes this
    // flag only for an explicitly opted-in generation.
    const char *synthetic = getenv("APPSIM_SYNTHETIC_CAMERA");
    if (synthetic) @autoreleasepool {
        if (strcmp(synthetic, "1") != 0) _exit(75);
        unsetenv("APPSIM_SYNTHETIC_CAMERA");
        if (!appsim_camera_source_set(1, nil) || !appsim_camera_session_install()) _exit(75);
        cameraInstalled = YES;
    }
    const char *microphone = getenv("APPSIM_SYNTHETIC_MICROPHONE");
    if (microphone) @autoreleasepool {
        if (strcmp(microphone, "1") != 0 || unsetenv("APPSIM_SYNTHETIC_MICROPHONE") ||
            !appsim_microphone_wave_install() || !appsim_microphone_session_install()) _exit(75);
        appsim_microphone_on_revoke(appsim_microphone_permission_changed);
        microphoneInstalled = YES;
    }
    int control = take_fd("APPSIM_CONTROL");
    int video = take_fd("APPSIM_VIDEO");
    const char *level = getenv("APPSIM_CONSOLE_LEVEL");
    if (level) @autoreleasepool {
        consoleLevel = [NSString stringWithUTF8String:level];
        unsetenv("APPSIM_CONSOLE_LEVEL");
        if (!consoleLevel || !appsim_console_install(consoleLevel)) _exit(75);
    }
    const char *capture = getenv("APPSIM_CAPTURE_ANNOUNCEMENTS");
    if (capture) @autoreleasepool {
        BOOL requested = strcmp(capture, "1") == 0;
        if (unsetenv("APPSIM_CAPTURE_ANNOUNCEMENTS") || !requested ||
            !appsim_announcements_install()) _exit(75);
        announcementsInstalled = YES;
    }
    @autoreleasepool {
        if (!appsim_tools_install(loopbackPort)) _exit(75);
    }
    int yes = 1;
    setsockopt(control, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
    unsetenv("DYLD_INSERT_LIBRARIES");
    uint8_t startup[APPSIM_MAX_INITIAL_URL];
    int length = appsim_read_launch_options(control, startup);
    if (length < 0) _exit(78);
    if (length > 0) @autoreleasepool {
        NSData *url = [NSData dataWithBytes:startup length:(NSUInteger)length];
        memset_s(startup, sizeof(startup), 0, sizeof(startup));
        if (!appsim_initial_url_install(url)) _exit(78);
    }
    if (![NSUserDefaults instancesRespondToSelector:@selector(_setContainer:)] ||
        ![NSUserDefaults instancesRespondToSelector:@selector(_initWithSuiteName:container:)]) _exit(77);
    dispatch_async(dispatch_get_main_queue(), ^{ hookWindow(); });
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { hookWindow(); }];
    [center addObserverForName:UISceneDidActivateNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { phoneSize(); }];
    [center addObserverForName:UISceneWillConnectNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { hookWindow(); phoneSize(); }];
    dispatch_async(dispatch_queue_create("appsim.control", NULL), ^{ serve_control(control); });
    dispatch_async(dispatch_queue_create("appsim.video", NULL), ^{ serve_video(video); });
}
