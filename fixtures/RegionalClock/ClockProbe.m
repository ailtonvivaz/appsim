#import "ClockProbe.h"

static NSNumber *millis(NSTimeInterval seconds) {
    return @(llround(seconds * 1000.0));
}

NSDictionary<NSString *, NSNumber *> *clockProbe(void) {
    NSDate *date = NSDate.date;
    NSDate *future = [NSDate dateWithTimeIntervalSinceNow:90];
    return @{
        @"objc_date": millis(date.timeIntervalSince1970),
        @"objc_now": millis(NSDate.now.timeIntervalSince1970),
        @"objc_new": millis([NSDate new].timeIntervalSince1970),
        @"objc_init": millis([[NSDate alloc] init].timeIntervalSince1970),
        @"objc_init_future": millis([[NSDate alloc] initWithTimeIntervalSinceNow:90].timeIntervalSince1970),
        @"objc_reference": millis(NSDate.timeIntervalSinceReferenceDate + kCFAbsoluteTimeIntervalSince1970),
        @"objc_future": millis(future.timeIntervalSince1970),
        @"objc_interval": millis(future.timeIntervalSinceNow),
        @"objc_offset": @([NSTimeZone.systemTimeZone secondsFromGMTForDate:date]),
        @"realtime": @(clock_gettime_nsec_np(CLOCK_REALTIME) / NSEC_PER_MSEC),
    };
}
