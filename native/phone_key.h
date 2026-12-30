#pragma once

#import <UIKit/UIKit.h>

@interface AppsimPhoneKey : UIControl
@property(nonatomic, copy) NSString *token;
@property(nonatomic) CGFloat weight;
@property(nonatomic, readonly) NSString *alternate;
- (void)addDialLetters;
- (void)enableCharacterPreviewForField:(UIResponder<UITextInputTraits> *)field;
- (void)enableAlternatesForUppercase:(BOOL)uppercase secure:(BOOL)secure;
@end
