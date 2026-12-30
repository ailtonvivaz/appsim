#import <Foundation/Foundation.h>

// One instance per state file. The owner serializes access across the
// read, validation and commit of an operation. No file is created on read.
@interface AppsimStateFile : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithName:(NSString *)name maxBytes:(NSUInteger)limit NS_DESIGNATED_INITIALIZER;
// Empty only for a missing file. Invalid or unreadable data fails initialization.
@property(nonatomic, readonly) NSData *image;
- (BOOL)unchanged;
- (BOOL)publish:(NSData *)data;
@end
