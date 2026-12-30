#pragma once

#import <UIKit/UIKit.h>
@class AppsimPhoneKey;

// One main-thread keyboard owner. A gesture cannot span editor changes.
@interface AppsimKeyHold : NSObject
@property(nonatomic, readonly) BOOL active;
- (instancetype)initWithField:(UIResponder<UIKeyInput> *)field;
- (void)attach:(AppsimPhoneKey *)key;
- (void)cancel;
@end
