#import "phone_key.h"

// Each row begins with the ordinary key. The choices face the middle
// of the keyboard so the first one stays over the contact at either edge.
static NSString *variants(NSString *token) {
    static NSDictionary<NSString *, NSString *> *rows;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rows = @{@"a":@"aáàãâäåæ", @"e":@"eéêèë", @"i":@"iíîìï", @"o":@"oóôõòöøœ",
                 @"u":@"uúüûù", @"c":@"cç", @"n":@"nñ", @"+":@"+*#"};
    });
    return rows[token];
}

// The enlarged face shifts inward at either end of the row. Its base
// stays aligned with the key, including when the two sides are asymmetric.
static UIView *characterPreview(AppsimPhoneKey *key, NSString *letter) {
    UIView *panel = key.superview;
    CGRect source = key.frame;
    CGFloat width = MIN(76, CGRectGetWidth(source) + 22);
    CGFloat rise = MIN(62, CGRectGetHeight(source) + 12);
    CGFloat first = CGRectGetMinX(panel.bounds) + panel.safeAreaInsets.left + 4;
    CGFloat last = CGRectGetMaxX(panel.bounds) - panel.safeAreaInsets.right - 4 - width;
    if (first > last || rise < 40 || width < CGRectGetWidth(source)) return nil;
    CGFloat x = MAX(first, MIN(last, round(CGRectGetMidX(source) - width / 2)));
    CGFloat left = CGRectGetMinX(source) - x, right = CGRectGetMaxX(source) - x;
    CGFloat height = rise + CGRectGetHeight(source);
    if (left < 0 || right > width) return nil;

    UIBezierPath *shape = [UIBezierPath bezierPath];
    [shape moveToPoint:CGPointMake(12, 0)];
    [shape addLineToPoint:CGPointMake(width - 12, 0)];
    [shape addQuadCurveToPoint:CGPointMake(width, 12) controlPoint:CGPointMake(width, 0)];
    [shape addLineToPoint:CGPointMake(width, rise - 17)];
    [shape addCurveToPoint:CGPointMake(right, rise + 2)
             controlPoint1:CGPointMake(width, rise - 5) controlPoint2:CGPointMake(right, rise - 9)];
    [shape addLineToPoint:CGPointMake(right, height - 8)];
    [shape addQuadCurveToPoint:CGPointMake(right - 8, height) controlPoint:CGPointMake(right, height)];
    [shape addLineToPoint:CGPointMake(left + 8, height)];
    [shape addQuadCurveToPoint:CGPointMake(left, height - 8) controlPoint:CGPointMake(left, height)];
    [shape addLineToPoint:CGPointMake(left, rise + 2)];
    [shape addCurveToPoint:CGPointMake(0, rise - 17)
             controlPoint1:CGPointMake(left, rise - 9) controlPoint2:CGPointMake(0, rise - 5)];
    [shape addLineToPoint:CGPointMake(0, 12)];
    [shape addQuadCurveToPoint:CGPointMake(12, 0) controlPoint:CGPointZero];
    [shape closePath];

    UIView *preview = [[UIView alloc] initWithFrame:CGRectMake(x, CGRectGetMinY(source) - rise, width, height)];
    preview.userInteractionEnabled = NO;
    preview.accessibilityElementsHidden = YES;
    preview.layer.shadowPath = shape.CGPath;
    preview.layer.shadowRadius = 3;
    preview.layer.shadowOpacity = .26;
    preview.layer.shadowOffset = CGSizeMake(0, 2);
    UIView *face = [[UIView alloc] initWithFrame:preview.bounds];
    face.backgroundColor = key.backgroundColor;
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.frame = face.bounds;
    mask.path = shape.CGPath;
    face.layer.mask = mask;
    [preview addSubview:face];
    UILabel *glyph = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, width, rise - 7)];
    glyph.text = letter;
    glyph.textAlignment = NSTextAlignmentCenter;
    glyph.font = [UIFont systemFontOfSize:MIN(39, rise - 17)];
    glyph.textColor = UIColor.labelColor;
    glyph.isAccessibilityElement = NO;
    [face addSubview:glyph];
    return preview;
}

@implementation AppsimPhoneKey {
    NSString *_choices;
    BOOL _secure;
    UIView *_strip;
    CGRect _source;
    UILabel *_highlight;
    UILabel *_dialLetters;
    __weak UIResponder<UITextInputTraits> *_previewField;
    UIView *_preview;
}

- (void)enableCharacterPreviewForField:(UIResponder<UITextInputTraits> *)field {
    _previewField = field;
}

- (void)hidePreview {
    if (!_preview) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center removeObserver:self name:UITextFieldTextDidEndEditingNotification object:_previewField];
    [center removeObserver:self name:UITextViewTextDidEndEditingNotification object:_previewField];
    [_preview removeFromSuperview];
    _preview = nil;
}

- (void)previewEditingEnded:(NSNotification *)note {
    [self hidePreview];
}

- (void)trackPreview:(UITouch *)touch event:(UIEvent *)event {
    UIResponder<UITextInputTraits> *field = _previewField;
    if (!field || _strip || _secure || !field.isFirstResponder || field.isSecureTextEntry ||
        !self.window || [(UIView *)field window] != self.window ||
        ![self pointInside:[touch locationInView:self] withEvent:event]) {
        [self hidePreview];
        return;
    }
    if (_preview || self.accessibilityLabel.length != 1) return;
    _preview = characterPreview(self, self.accessibilityLabel);
    if (!_preview) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UITextFieldTextDidEndEditingNotification, UITextViewTextDidEndEditingNotification])
        [center addObserver:self selector:@selector(previewEditingEnded:) name:name object:field];
    [self.superview addSubview:_preview];
}

// UIControl retains ownership of tracking, cancellation and activation.
// In particular, a preview never sends an action or recognizes a gesture.
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    BOOL tracking = [super beginTrackingWithTouch:touch withEvent:event];
    if (tracking) [self trackPreview:touch event:event];
    return tracking;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    BOOL tracking = [super continueTrackingWithTouch:touch withEvent:event];
    if (tracking) [self trackPreview:touch event:event];
    else [self hidePreview];
    return tracking;
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    [self hidePreview];
    [super endTrackingWithTouch:touch withEvent:event];
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    [self hidePreview];
    [super cancelTrackingWithEvent:event];
}

- (void)setFrame:(CGRect)frame {
    if (_preview && !CGRectEqualToRect(frame, self.frame)) [self hidePreview];
    [super setFrame:frame];
}

- (void)enableAlternatesForUppercase:(BOOL)uppercase secure:(BOOL)secure {
    NSString *row = variants(self.token);
    if (!row) return;
    _choices = uppercase ? row.uppercaseString : row;
    _secure = secure;
    UILongPressGestureRecognizer *press =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(selectVariant:)];
    press.minimumPressDuration = .42;
    press.cancelsTouchesInView = YES;
    [self addGestureRecognizer:press];
}

- (void)hideChoices {
    [_strip removeFromSuperview];
    _strip = nil;
    _highlight = nil;
}

- (void)showChoices {
    [self hidePreview];
    [self hideChoices];
    UIView *panel = self.superview;
    if (!panel.window || !_choices.length) return;
    _source = self.frame;
    CGFloat width = CGRectGetWidth(panel.bounds);
    CGFloat anchor = CGRectGetMidX(_source);
    BOOL left = anchor > width / 2;
    CGFloat available = (left ? anchor : width - anchor) - 9;
    CGFloat pitch = MIN(44, MIN(CGRectGetWidth(_source) + 6, floor(available / (_choices.length - .5))));
    if (pitch < 24) return;
    CGFloat x = left ? anchor - pitch * (_choices.length - .5) : anchor - pitch / 2;
    CGFloat height = MIN(56, CGRectGetHeight(_source) + 10);
    _strip = [[UIView alloc] initWithFrame:CGRectMake(round(x) - 4, CGRectGetMinY(_source) - height - 6,
                                                     pitch * _choices.length + 8, height)];
    _strip.userInteractionEnabled = NO;
    _strip.accessibilityElementsHidden = YES;
    _strip.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    _strip.layer.cornerCurve = kCACornerCurveContinuous;
    _strip.layer.cornerRadius = 13;
    _strip.layer.shadowRadius = 7;
    _strip.layer.shadowOpacity = .23;
    _strip.layer.shadowOffset = CGSizeMake(0, 2);
    for (NSUInteger i = 0; i < _choices.length; ++i) {
        NSUInteger index = left ? _choices.length - 1 - i : i;
        UILabel *option = [[UILabel alloc] initWithFrame:CGRectMake(4 + pitch * i, 4, pitch, height - 8)];
        // The curated rows above contain only single UTF-16 code units.
        option.text = [_choices substringWithRange:NSMakeRange(index, 1)];
        option.opaque = NO;
        option.backgroundColor = UIColor.clearColor;
        option.textColor = UIColor.labelColor;
        option.font = [UIFont systemFontOfSize:24];
        option.textAlignment = NSTextAlignmentCenter;
        option.layer.cornerCurve = kCACornerCurveContinuous;
        option.layer.cornerRadius = 9;
        option.clipsToBounds = YES;
        [_strip addSubview:option];
    }
    [panel addSubview:_strip];
}

- (void)selectVariant:(UILongPressGestureRecognizer *)press {
    if (press.state == UIGestureRecognizerStateBegan) [self showChoices];
    if (!_strip) return;
    if (press.state == UIGestureRecognizerStateCancelled || press.state == UIGestureRecognizerStateFailed ||
        !_strip.window || self.superview != _strip.superview || !CGRectEqualToRect(_source, self.frame)) {
        [self hideChoices];
        return;
    }

    CGPoint finger = [press locationInView:self.superview];
    CGRect band = CGRectUnion(_strip.frame, _source);
    UILabel *candidate = nil;
    if (CGRectContainsPoint(CGRectInset(band, -10, -12), finger)) {
        CGFloat x = finger.x - CGRectGetMinX(_strip.frame);
        for (UILabel *option in _strip.subviews) {
            if (!candidate || fabs(option.center.x - x) < fabs(candidate.center.x - x)) candidate = option;
        }
    }
    if (_highlight != candidate) {
        _highlight.textColor = UIColor.labelColor;
        _highlight.backgroundColor = UIColor.clearColor;
        _highlight = candidate;
        _highlight.textColor = UIColor.whiteColor;
        _highlight.backgroundColor = UIColor.systemBlueColor;
    }
    if (press.state == UIGestureRecognizerStateEnded) {
        // Recognition cancelled the ordinary button action. Deliver exactly
        // one replacement through that same editor and delegate path.
        _alternate = _highlight.text;
        [self hideChoices];
        if (_alternate) [self sendActionsForControlEvents:UIControlEventTouchUpInside];
        _alternate = nil;
    }
}

- (NSString *)accessibilityValue {
    if (!_secure && _highlight) return _highlight.text;
    return super.accessibilityValue;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        [self hidePreview];
        [self hideChoices];
    }
}

- (void)addDialLetters {
    static NSString *const letters[] = {
        nil, nil, @"ABC", @"DEF", @"GHI", @"JKL", @"MNO", @"PQRS", @"TUV", @"WXYZ"
    };
    NSInteger digit = self.token.integerValue;
    if (digit < 2 || digit > 9) return;
    // The legend is part of the keycap. It is neither an extra tap target
    // nor a separate value in the accessibility tree.
    _dialLetters = [UILabel new];
    _dialLetters.isAccessibilityElement = NO;
    _dialLetters.userInteractionEnabled = NO;
    _dialLetters.textAlignment = NSTextAlignmentCenter;
    _dialLetters.attributedText = [[NSAttributedString alloc] initWithString:letters[digit]
        attributes:@{NSKernAttributeName:@1.5}];
    [self addSubview:_dialLetters];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (!_dialLetters) {
        self.subviews.firstObject.frame = self.bounds;
        return;
    }
    UILabel *digit = self.subviews.firstObject;
    CGFloat width = CGRectGetWidth(self.bounds), height = CGRectGetHeight(self.bounds);
    BOOL compact = height < 44;
    digit.font = [UIFont systemFontOfSize:compact ? 23 : 28];
    _dialLetters.font = [UIFont systemFontOfSize:compact ? 8 : 10 weight:UIFontWeightSemibold];
    CGFloat main = ceil(digit.font.lineHeight), small = ceil(_dialLetters.font.lineHeight);
    CGFloat top = round((height - main - small + 2) / 2);
    digit.frame = CGRectMake(0, top, width, main);
    _dialLetters.frame = CGRectMake(0, top + main - 2, width, small);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? .58 : 1;
}

- (BOOL)accessibilityActivate {
    [self sendActionsForControlEvents:UIControlEventTouchUpInside];
    return YES;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -3, -4), point);
}
@end
