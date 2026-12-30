#import "network_flows.h"
#import <objc/runtime.h>
#import <os/lock.h>
#include <errno.h>
#include <time.h>

// Keep summaries small. The private detail ring shares their lifetime,
// eviction order and lock. Never retain an NSURLRequest, task or NSError.
enum { BodyLimit = 65536, HeaderLimit = 16384, URLLimit = 8192 };
enum { Capacity = 64, PageSize = 16, RetentionMS = 60000, PreviewLimit = 512 };
typedef NS_ENUM(uint8_t, ContentType) { Missing, JSON, Plain, Binary, Other };
typedef NS_ENUM(uint8_t, Encoding) { Identity, Gzip, Brotli, Encoded };
typedef struct {
    ContentType type;
    Encoding encoding;
    uint8_t state;
} Part;
typedef struct {
    uint64_t identifier, elapsed, duration, sent, received;
    uint16_t status;
    uint8_t method;
    BOOL failed;
    Part request, response;
} Flow;
_Static_assert(sizeof(Flow) * Capacity <= 4096, "network history storage budget");

static NSString *const methods[] = {
    @"OTHER", @"GET", @"HEAD", @"POST", @"PUT", @"PATCH", @"DELETE", @"OPTIONS"
};
static NSString *const states[] = {
    @"", @"ready", @"pending", @"approved", @"declined", @"expired", @"ok", @"error"
};
static NSString *const types[] = {
    @"none", @"application/json", @"text/plain", @"application/octet-stream", @"other"
};
static NSString *const encodings[] = {@"identity", @"gzip", @"br", @"other"};

static uint16_t selectedPort;
static BOOL captureActive, proxyActive;
static uint64_t installedAt, newest, overwritten, expired;
static Flow history[Capacity];
static NSDictionary *details[Capacity];
static size_t count;
static os_unfair_lock historyLock = OS_UNFAIR_LOCK_INIT;
static dispatch_source_t expiry;
static char tokenKey;

static uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

// Under historyLock. Recheck on every read/write, including after sleep.
static void expire(uint64_t elapsed) {
    while (count) {
        Flow *first = &history[(newest - count) % Capacity];
        uint64_t age = elapsed - first->elapsed;
        if (age < RetentionMS) {
            dispatch_time_t when = dispatch_time(DISPATCH_TIME_NOW,
                MIN(RetentionMS - age, 1000) * NSEC_PER_MSEC);
            dispatch_source_set_timer(expiry, when, DISPATCH_TIME_FOREVER, 0);
            break;
        }
        details[(newest - count) % Capacity] = nil;
        *first = (Flow){0};
        --count;
        ++expired;
    }
}

static void record(Flow flow, uint64_t start, NSDictionary *detail) {
    os_unfair_lock_lock(&historyLock);
    uint64_t now = now_ns();
    flow.elapsed = (now - installedAt) / NSEC_PER_MSEC;
    flow.duration = (now - start) / NSEC_PER_MSEC;
    expire(flow.elapsed);
    if (count == Capacity) ++overwritten;
    else ++count;
    flow.identifier = ++newest;
    history[(newest - 1) % Capacity] = flow;
    details[(newest - 1) % Capacity] = detail;
    if (count == 1) expire(flow.elapsed);
    os_unfair_lock_unlock(&historyLock);
}

static BOOL allowed(NSURL *url) {
    if (!selectedPort) return [url.scheme.lowercaseString isEqual:@"http"] ||
                              [url.scheme.lowercaseString isEqual:@"https"];
    if (![url.scheme.lowercaseString isEqual:@"http"] || url.user || url.password ||
        url.port.integerValue != selectedPort) return NO;
    NSString *host = url.host.lowercaseString;
    return [host isEqual:@"127.0.0.1"] || [host isEqual:@"::1"] ||
           [host isEqual:@"[::1]"] || [host isEqual:@"localhost"];
}

static Part headers(NSString *mime, NSString *coding) {
    Part part = {0};
    if (mime.length) {
        part.type = Other;
        if (mime.length <= 96) {
            NSString *type = [[mime componentsSeparatedByString:@";"].firstObject.lowercaseString
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            for (uint8_t i = JSON; i <= Binary; ++i) {
                if ([types[i] isEqual:type]) part.type = i;
            }
        }
    }
    if (coding.length) {
        part.encoding = Encoded;
        if (coding.length <= 8) {
            NSString *encoding = coding.lowercaseString;
            for (uint8_t i = Identity; i <= Brotli; ++i) {
                if ([encodings[i] isEqual:encoding]) part.encoding = i;
            }
        }
    }
    return part;
}

// Synthetic JSON projects to one fixed vocabulary. Never truncate a raw
// prefix, include arbitrary text or pass through unknown keys or numbers.
static uint8_t preview(Part part, NSData *data) {
    if (part.type != JSON || part.encoding != Identity ||
        !data.length || data.length > PreviewLimit) return 0;
    // JSONSerialization also accepts UTF-16/32. Limit previews to UTF-8.
    if (memchr(data.bytes, 0, data.length) ||
        ![[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]) return 0;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![object isKindOfClass:NSDictionary.class]) return 0;
    id state = object[@"state"];
    for (uint8_t i = 1; i < sizeof states / sizeof *states; ++i) {
        if ([states[i] isEqual:state]) return i;
    }
    return 0;
}

// Snapshot strings and encode only the bounded prefix. A null body
// distinguishes an unavailable stream from a captured empty payload.
static NSDictionary *message(NSDictionary *fields, NSData *data, BOOL available) {
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    NSUInteger left = HeaderLimit;
    BOOL clipped = NO;
    for (id key in fields) {
        id value = fields[key];
        if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) {
            clipped = YES;
            continue;
        }
        NSUInteger bytes = [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] +
                           [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (bytes > left || headers.count >= 128) {
            clipped = YES;
            break;
        }
        left -= bytes;
        headers[key] = [value copy];
    }
    NSData *prefix = data.length > BodyLimit ? [data subdataWithRange:NSMakeRange(0, BodyLimit)] : data;
    id encoded = available ? ([prefix base64EncodedStringWithOptions:0] ?: @"") : NSNull.null;
    return @{@"headers": headers, @"headers_truncated": @(clipped),
             @"body_base64": encoded, @"body_truncated": data.length > BodyLimit ? @YES : @NO};
}

@interface AppsimFlowToken : NSObject {
@public
    Flow flow;
    BOOL wrapped, fixture;
    NSDictionary *requestInfo;
    NSString *url, *method;
    BOOL urlTruncated;
}
@property (atomic) uint64_t start;
@end
@implementation AppsimFlowToken
@end

static AppsimFlowToken *prepare(NSURLRequest *request, BOOL wrap) {
    if (!allowed(request.URL)) return nil;
    BOOL fixture = wrap && [[request valueForHTTPHeaderField:@"X-Appsim-Preview"] isEqual:@"fixture-v1"] &&
        ![request valueForHTTPHeaderField:@"Authorization"] &&
        ![request valueForHTTPHeaderField:@"Proxy-Authorization"] &&
        ![request valueForHTTPHeaderField:@"Cookie"] &&
        ![request valueForHTTPHeaderField:@"X-API-Key"];
    AppsimFlowToken *token = [AppsimFlowToken new];
    token->wrapped = wrap;
    token->fixture = fixture;
    NSString *absolute = request.URL.absoluteString;
    token->urlTruncated = absolute.length > URLLimit;
    token->url = token->urlTruncated ? [absolute substringToIndex:URLLimit] : [absolute copy];
    token->method = request.HTTPMethod.length <= 64 ? [request.HTTPMethod copy] : @"OTHER";
    token->flow.request = headers([request valueForHTTPHeaderField:@"Content-Type"],
                                  [request valueForHTTPHeaderField:@"Content-Encoding"]);
    for (uint8_t i = 1; i < sizeof methods / sizeof *methods; ++i) {
        if ([methods[i] isEqual:request.HTTPMethod]) token->flow.method = i;
    }
    NSData *body = request.HTTPBody;
    token->flow.sent = body.length;
    token->requestInfo = message(request.allHTTPHeaderFields, body, !request.HTTPBodyStream);
    if (fixture) token->flow.request.state = preview(token->flow.request, body);
    return token;
}

static void finish(AppsimFlowToken *token, NSURLResponse *response, NSError *error,
                   uint64_t sent, uint64_t received, NSData *body) {
    uint64_t start = token.start;
    if (!start || (response && !allowed(response.URL))) return;
    Flow flow = token->flow;
    flow.sent = MAX(flow.sent, sent);
    flow.received = received;
    flow.failed = error != nil;
    NSDictionary *fields = nil;
    if ([response isKindOfClass:NSHTTPURLResponse.class]) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        if (http.statusCode >= 100 && http.statusCode <= 599) flow.status = (uint16_t)http.statusCode;
        flow.response = headers([http valueForHTTPHeaderField:@"Content-Type"],
                                [http valueForHTTPHeaderField:@"Content-Encoding"]);
        fields = http.allHeaderFields;
        if (token->fixture && flow.status && !error &&
            [[http valueForHTTPHeaderField:@"X-Appsim-Preview"] isEqual:@"fixture-v1"] &&
            ![http valueForHTTPHeaderField:@"Set-Cookie"] &&
            ![http valueForHTTPHeaderField:@"WWW-Authenticate"] &&
            ![http valueForHTTPHeaderField:@"Proxy-Authenticate"]) {
            flow.response.state = preview(flow.response, body);
        }
    }
    NSDictionary *detail = @{
        @"url": token->url ?: @"", @"url_truncated": @(token->urlTruncated),
        @"method": token->method ?: @"GET", @"error_code": @(error.code),
        @"request": token->requestInfo,
        @"response": message(fields, body, token->wrapped && (body != nil || !error))
    };
    record(flow, start, detail);
    token->requestInfo = nil;
    token->url = nil;
}

void appsim_network_start(NSURLSessionTask *task, uint64_t start) {
    if (!captureActive) return;
    @try {
        AppsimFlowToken *token = objc_getAssociatedObject(task, &tokenKey);
        if (!token) {
            token = prepare(task.originalRequest, NO);
            if (!token) return;
            objc_setAssociatedObject(task, &tokenKey, token, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        token.start = start;
    } @catch (...) {
        // Traffic accounting and the original resume must still run.
    }
}

void appsim_network_finish(NSURLSessionTask *task, uint64_t start) {
    if (!captureActive) return;
    AppsimFlowToken *token = objc_getAssociatedObject(task, &tokenKey);
    if (token) objc_setAssociatedObject(task, &tokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (token && !token->wrapped && token.start == start)
        finish(token, task.response, task.error, MAX(0, task.countOfBytesSent),
               MAX(0, task.countOfBytesReceived), nil);
}

typedef void (^DataReply)(NSData *, NSURLResponse *, NSError *);
typedef NSURLSessionDataTask *(*MakeTask)(id, SEL, id, DataReply);

// Wrap both public completion APIs. If one calls the other only the
// outer token is attached at resume, so the inner callback has no start.
static BOOL installCapture(SEL selector, BOOL urlOnly) {
    Method method = class_getInstanceMethod(NSURLSession.class, selector);
    if (!method) return NO;
    MakeTask original = (MakeTask)method_getImplementation(method);
    if (!original) return NO;
    IMP replacement = imp_implementationWithBlock(^(NSURLSession *session, id input,
                                                    DataReply completion) {
        AppsimFlowToken *token = nil;
        @try {
            if (completion && !session.configuration.identifier)
                token = prepare(urlOnly ? [NSURLRequest requestWithURL:input] : input, YES);
        } @catch (...) {}
        if (!token) return original(session, selector, input, completion);
        NSURLSessionDataTask *task = original(session, selector, input,
            ^(NSData *data, NSURLResponse *response, NSError *error) {
                @try {
                    finish(token, response, error, 0, data.length, data);
                } @catch (...) {}
                completion(data, response, error);
            });
        if (task) objc_setAssociatedObject(task, &tokenKey, token, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return task;
    });
    if (!replacement) return NO;
    method_setImplementation(method, replacement);
    return YES;
}

// Opted-in foreground test sessions only. Configure a copy so the app can
// reuse its configuration. Never read ambient credentials or host settings.
static NSURLSessionConfiguration *proxied(NSURLSessionConfiguration *config) {
    if (config.identifier || ![config.HTTPAdditionalHeaders[@"X-Appsim-Proxy"] isEqual:@"fixture-v1"])
        return config;
    NSURLSessionConfiguration *copy = config.copy;
    NSMutableDictionary *additional = copy.HTTPAdditionalHeaders.mutableCopy;
    [additional removeObjectForKey:@"X-Appsim-Proxy"];
    copy.HTTPAdditionalHeaders = additional;
    copy.HTTPShouldSetCookies = NO;
    copy.HTTPCookieStorage = nil;
    copy.URLCredentialStorage = nil;
    copy.connectionProxyDictionary = @{
        @"HTTPEnable": @YES, @"HTTPProxy": @"127.0.0.1", @"HTTPPort": @(selectedPort),
        @"HTTPSEnable": @NO, @"SOCKSEnable": @NO, @"ProxyAutoConfigEnable": @NO,
        @"ProxyAutoDiscoveryEnable": @NO
    };
    return copy;
}

static BOOL installProxy(void) {
    SEL simple = @selector(sessionWithConfiguration:);
    SEL full = @selector(sessionWithConfiguration:delegate:delegateQueue:);
    Method a = class_getClassMethod(NSURLSession.class, simple);
    Method b = class_getClassMethod(NSURLSession.class, full);
    if (!a || !b) return NO;
    IMP first = method_getImplementation(a), second = method_getImplementation(b);
    if (!first || !second) return NO;
    IMP wrappedA = imp_implementationWithBlock(^(id cls, NSURLSessionConfiguration *config) {
        return ((id (*)(id, SEL, id))first)(cls, simple, proxied(config));
    });
    IMP wrappedB = imp_implementationWithBlock(^(id cls, NSURLSessionConfiguration *config,
                                                 id delegate, NSOperationQueue *queue) {
        return ((id (*)(id, SEL, id, id, id))second)(cls, full, proxied(config), delegate, queue);
    });
    if (!wrappedA || !wrappedB) return NO;
    method_setImplementation(a, wrappedA);
    method_setImplementation(b, wrappedB);
    return YES;
}

BOOL appsim_network_install(uint16_t port, BOOL capture, BOOL proxy) {
    if ((proxy && !port) || (!capture && !proxy)) return NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        selectedPort = port;
        if (proxy && !installProxy()) return;
        if (capture) {
            expiry = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                             dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
            if (!expiry || !installCapture(@selector(dataTaskWithRequest:completionHandler:), NO) ||
                !installCapture(@selector(dataTaskWithURL:completionHandler:), YES)) return;
            installedAt = now_ns();
            dispatch_source_set_event_handler(expiry, ^{
                os_unfair_lock_lock(&historyLock);
                expire((now_ns() - installedAt) / NSEC_PER_MSEC);
                os_unfair_lock_unlock(&historyLock);
            });
            dispatch_activate(expiry);
        }
        captureActive = capture;
        proxyActive = proxy;
    });
    return selectedPort == port && captureActive == capture && proxyActive == proxy;
}

static NSDictionary *summary(Flow flow) {
    return @{@"id": @(flow.identifier), @"elapsed_ms": @(flow.elapsed),
             @"duration_ms": @(flow.duration), @"method": methods[flow.method],
             @"status": @(flow.status), @"failed": @(flow.failed),
             @"request_bytes": @(flow.sent), @"response_bytes": @(flow.received)};
}

static NSDictionary *partValue(Part part) {
    id body = NSNull.null;
    if (part.state) body = @{@"state": states[part.state]};
    return @{@"headers": @{@"content_type": types[part.type],
                           @"content_encoding": encodings[part.encoding]},
             @"preview": body};
}

static BOOL cursor(NSNumber *value, uint64_t *result) {
    if (![value isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    if ([value isKindOfClass:NSDecimalNumber.class]) {
        const char *digits = value.stringValue.UTF8String;
        if (!digits || *digits < '0' || *digits > '9') return NO;
        char *end;
        errno = 0;
        *result = strtoull(digits, &end, 10);
        return !errno && !*end;
    }
    if (CFNumberIsFloatType((__bridge CFNumberRef)value) ||
        [value compare:@0] == NSOrderedAscending) return NO;
    *result = value.unsignedLongLongValue;
    return YES;
}

NSDictionary *appsim_network_command(NSDictionary *request) {
    BOOL detail = [request[@"cmd"] isEqual:@"network_flow"];
    if (!detail && ![request[@"cmd"] isEqual:@"network_flows"]) return nil;
    if (!captureActive) return @{@"error": @"unsupported"};
    NSArray *fields = detail ? @[@"cmd", @"sequence", @"deadline", @"readOnly", @"id"] :
        @[@"cmd", @"sequence", @"deadline", @"readOnly", @"after", @"limit"];
    for (id field in request) {
        if (![fields containsObject:field]) return @{@"error": @"invalid_request"};
    }
    uint64_t after = 0, limit = PageSize, identifier = 0;
    if (detail) {
        if (!cursor(request[@"id"], &identifier) || !identifier)
            return @{@"error": @"invalid_request"};
    } else if (!cursor(request[@"after"] ?: @0, &after) ||
               !cursor(request[@"limit"] ?: @(PageSize), &limit) || !limit || limit > PageSize) {
        return @{@"error": @"invalid_request"};
    }

    // Copy only fixed-size records under lock. All JSON construction is off
    // the task callback path and never needs the app's main thread.
    Flow page[PageSize];
    NSDictionary *http = nil;
    size_t size = 0;
    os_unfair_lock_lock(&historyLock);
    expire((now_ns() - installedAt) / NSEC_PER_MSEC);
    uint64_t oldest = count ? newest - count + 1 : 0;
    uint64_t evicted = overwritten, aged = expired, last = newest;
    if (detail) {
        if (count && identifier >= oldest && identifier <= newest) {
            page[size++] = history[(identifier - 1) % Capacity];
            http = details[(identifier - 1) % Capacity];
        }
    } else if (count && after < newest) {
        uint64_t first = MAX(oldest, after + 1);
        size = MIN(limit, newest - first + 1);
        for (size_t i = 0; i < size; ++i)
            page[i] = history[(first + i - 1) % Capacity];
    }
    os_unfair_lock_unlock(&historyLock);

    if (detail) {
        id value = NSNull.null;
        if (size) value = @{@"http": http, @"summary": summary(page[0]), @"request": partValue(page[0].request),
                            @"response": partValue(page[0].response)};
        return @{@"partial": @YES, @"flow": value};
    }
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:size];
    for (size_t i = 0; i < size; ++i) [entries addObject:summary(page[i])];
    uint64_t next = size ? page[size - 1].identifier : after;
    return @{@"partial": @YES, @"oldest": @(oldest), @"next": @(next),
             @"more": size && next < last ? @YES : @NO, @"overwritten": @(evicted),
             @"expired": @(aged), @"entries": entries};
}
