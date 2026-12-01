#import "RainbowEffectView.h"
#import "RKKeyboardGeometry.h"
#import "RKNeonPress.h"
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import "RKPreferences.h"
#import "RKThemeEngine.h"
#import "RKAdaptivePerformance.h"
static NSDictionary *RKReadPreferences(void) {
    return RKThemeMergedPreferences(RKReadEffectivePreferences());
}

@class RainbowEffectView;
static void RKEffectPreferencesChanged(CFNotificationCenterRef center, void *observer,
                                       CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    RainbowEffectView *view = (__bridge RainbowEffectView *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (view) [view reloadConfiguration];
    });
}
// P1-3: 每个键位的波纹几何（frame/路径）只依赖键位矩形与 rimWidth 两档，
// 预构建后每次按键直接复用，避免逐键重建 path 与坐标变换。
@interface RKKeyWaveGeometry : NSObject
@property(nonatomic) CGRect edgeFrame;
@property(nonatomic, strong) UIBezierPath *outline; // 已平移到 edgeFrame 坐标系
@property(nonatomic, strong) UIBezierPath *outer;   // 圆角外框 ∪ outline（EvenOdd 环带）
@end
@implementation RKKeyWaveGeometry
@end
@interface RainbowEffectView ()
@property(nonatomic,strong) NSDictionary *config;
@property(nonatomic,strong) UIImage *underlightMaskImage;
@property(nonatomic) CGRect underlightMaskBounds;
@property(nonatomic) BOOL underlightMaskIncludesNativeFaces;
@property(nonatomic) CGFloat hue;
@property(nonatomic) CGFloat pressHue;
@property(nonatomic,strong) CALayer *fastFeedback;
@property(nonatomic) NSInteger lastStyle;
@property(nonatomic,strong) UIBezierPath *cachedGutterPath;
@property(nonatomic,strong) NSArray<UIBezierPath *> *cachedFacePaths;
@property(nonatomic,strong) NSArray<NSValue *> *cachedCenters;
@property(nonatomic,strong) NSArray<RKKeyWaveGeometry *> *cachedWaveGeometries;
@property(nonatomic) CGRect cachedGeometryBounds;
@end
@implementation RainbowEffectView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadConfiguration) name:UIApplicationDidBecomeActiveNotification object:nil];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self),
            RKEffectPreferencesChanged, CFSTR("com.minis.rainbowkeyboard.changed"), NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        [self reloadConfiguration];
    }
    return self;
}
- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self),
        CFSTR("com.minis.rainbowkeyboard.changed"), NULL);
}
- (BOOL)prefersDarkAppearance {
    UIUserInterfaceStyle style = self.traitCollection.userInterfaceStyle;
    if (style == UIUserInterfaceStyleUnspecified) style = self.window.traitCollection.userInterfaceStyle;
    if (style == UIUserInterfaceStyleUnspecified) style = UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    return style == UIUserInterfaceStyleDark;
}
- (NSDictionary *)appearanceConfiguredPreferences:(NSDictionary *)preferences {
    if (![preferences[@"AppearanceModes"] boolValue]) return preferences ?: @{};
    BOOL dark = [self prefersDarkAppearance];
    NSString *side = dark ? @"Dark" : @"Light";
    NSMutableDictionary *result = [preferences mutableCopy] ?: [NSMutableDictionary dictionary];
    id style = preferences[[side stringByAppendingString:@"EffectStyle"]];
    id color = preferences[[side stringByAppendingString:@"ColorMode"]];
    id pressMode = preferences[[side stringByAppendingString:@"PressColorMode"]];
    id hue = preferences[[side stringByAppendingString:@"Hue"]];
    id press = preferences[[side stringByAppendingString:@"PressColor"]];
    if (!style) style = dark ? @1 : @2;
    if (!color) color = @0;
    result[@"EffectStyle"] = style;
    result[@"ColorMode"] = color;
    result[@"PressColorMode"] = pressMode ?: @([color integerValue] == 1 ? 1 : 0);
    if (hue) result[@"Hue"] = hue;
    if ([press isKindOfClass:NSArray.class] && [press count] == 3) result[@"PressColor"] = press;
    return result;
}
- (void)reloadConfiguration {
    NSDictionary *newConfig = [self appearanceConfiguredPreferences:RKReadPreferences()];
    if (!newConfig) newConfig = @{};
    self.config = newConfig;
    RKAdaptiveSetEnabled(!newConfig[@"SmartPerformance"] || [newConfig[@"SmartPerformance"] boolValue]);
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection &&
        previousTraitCollection.userInterfaceStyle == self.traitCollection.userInterfaceStyle) return;
    [self reloadConfiguration];
    for (CALayer *pulse in self.layer.sublayers.copy) [pulse removeFromSuperlayer];
}
- (CGFloat)number:(NSString *)key fallback:(CGFloat)fallback low:(CGFloat)low high:(CGFloat)high {
    id x = self.config[key];
    CGFloat v = [x respondsToSelector:@selector(doubleValue)] ? [x doubleValue] : fallback;
    CGFloat result = isfinite(v) ? MIN(high,MAX(low,v)) : fallback;
    NSInteger level = RKAdaptiveLevel();
    if (level) {
        if ([key isEqualToString:@"MaxEffects"]) result = MIN(result, level == 1 ? 2 : 1);
        if ([key isEqualToString:@"Duration"] || [key isEqualToString:@"BackgroundDuration"])
            result = MIN(result, level == 1 ? 0.35 : 0.22);
        if ([key isEqualToString:@"BackgroundRadius"]) result = MIN(result, 110);
    }
    return result;
}
- (BOOL)flag:(NSString *)key {
    if (RKAdaptiveLevel() && ([key isEqualToString:@"AmbientGlow"] || [key isEqualToString:@"BackgroundFeedback"])) return NO;
    return !self.config[key] || [self.config[key] boolValue];
}
- (CGFloat)neonSaturation:(CGFloat)base {
    return base * [self number:@"NeonSaturation" fallback:.72 low:0 high:1];
}
- (BOOL)preservesBlackFaces {
    return [self flag:@"PureBlackKeyboard"];
}
- (CAShapeLayer *)keyGutterMask {
    if (!self.cachedGutterPath || !CGRectEqualToRect(self.cachedGeometryBounds, self.bounds)) {
        UIBezierPath *gaps = [UIBezierPath bezierPathWithRect:self.bounds];
        for (UIBezierPath *face in self.cachedFacePaths) [gaps appendPath:face];
        self.cachedGutterPath = gaps;
        self.cachedGeometryBounds = self.bounds;
    }
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.frame = self.bounds;
    mask.path = self.cachedGutterPath.CGPath;
    mask.fillRule = kCAFillRuleEvenOdd;
    return mask;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (!CGRectEqualToRect(self.cachedGeometryBounds, self.bounds)) {
        self.cachedGutterPath = nil;
        self.cachedGeometryBounds = CGRectNull;
    }
    // Old animations must not float over a new keyboard after rotation/resizing.
    for (CALayer *pulse in self.layer.sublayers.copy) {
        if (!CGRectEqualToRect(pulse.frame, self.bounds)) [pulse removeFromSuperlayer];
    }
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) for (CALayer *pulse in self.layer.sublayers.copy) [pulse removeFromSuperlayer];
}
- (void)setKeyFrames:(NSArray<NSValue *> *)keyFrames {
    if ([_keyFrames isEqualToArray:keyFrames]) return;
    _keyFrames = [keyFrames copy];
    self.underlightMaskImage = nil;
    NSMutableArray *faces = [NSMutableArray arrayWithCapacity:_keyFrames.count];
    NSMutableArray *centers = [NSMutableArray arrayWithCapacity:_keyFrames.count];
    NSMutableArray *geometries = [NSMutableArray arrayWithCapacity:_keyFrames.count * 2];
    for (NSValue *value in _keyFrames) {
        CGRect rect = value.CGRectValue;
        [faces addObject:RKKeyboardKeyFacePath(rect)];
        [centers addObject:[NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect))]];
        UIBezierPath *facePath = RKKeyboardKeyFacePath(rect);
        CGRect face = facePath.bounds;
        // 两档 rimWidth：普通 2.6（偶数下标）、按压 3.0（奇数下标）。
        for (NSUInteger i = 0; i < 2; i++) {
            CGFloat rim = i == 1 ? 3.0 : 2.6;
            RKKeyWaveGeometry *geometry = [RKKeyWaveGeometry new];
            CGRect edgeFrame = CGRectInset(face, -rim, -rim);
            UIBezierPath *outline = [facePath copy];
            [outline applyTransform:CGAffineTransformMakeTranslation(-edgeFrame.origin.x, -edgeFrame.origin.y)];
            CGFloat corner = MIN(5, MIN(face.size.width, face.size.height) * .16);
            UIBezierPath *outer = [UIBezierPath bezierPathWithRoundedRect:edgeFrame cornerRadius:corner + rim];
            [outer appendPath:outline];
            geometry.edgeFrame = edgeFrame;
            geometry.outline = outline;
            geometry.outer = outer;
            [geometries addObject:geometry];
        }
    }
    self.cachedFacePaths = faces;
    self.cachedCenters = centers;
    self.cachedWaveGeometries = geometries;
    self.cachedGutterPath = nil;
    self.cachedGeometryBounds = CGRectNull;
    for (CALayer *pulse in self.layer.sublayers.copy) [pulse removeFromSuperlayer];
}
- (void)addAmbientGlowToPulse:(CALayer *)pulse origin:(CGPoint)origin radius:(CGFloat)radius
                         hue:(CGFloat)hue mode:(NSInteger)mode duration:(CGFloat)duration {
    if (![self flag:@"AmbientGlow"] || ![self flag:@"BackgroundFeedback"]) return;
    CGFloat strength = [self number:@"AmbientStrength" fallback:.85 low:0 high:1];
    CGFloat alpha = [self number:@"Opacity" fallback:.65 low:0 high:1] * strength;
    if (alpha <= 0) return;
    CGFloat brightness = [self number:@"Brightness" fallback:.95 low:0 high:1];
    CALayer *ambient = [CALayer layer];
    ambient.name = @"keyboardAmbientGlow";
    ambient.frame = self.bounds;
    [pulse addSublayer:ambient];

    // Solid black mode has backlighting only; the optional wash belongs to other themes.
    for (NSUInteger pass = [self preservesBlackFaces] ? 1 : 0; pass < 2; pass++) {
        CALayer *field = [CALayer layer];
        field.name = pass ? @"gutterLight" : @"keyFaceWash";
        field.frame = self.bounds;
        [ambient addSublayer:field];
        if (pass) field.mask = [self keyGutterMask];
        CAGradientLayer *bloom = [CAGradientLayer layer];
        bloom.type = kCAGradientLayerRadial;
        bloom.frame = CGRectMake(origin.x - radius, origin.y - radius, radius * 2, radius * 2);
        bloom.startPoint = CGPointMake(.5, .5);
        bloom.endPoint = CGPointMake(1, 1);
        CGFloat level = alpha * (pass ? 1 : .24);
        UIColor *inner = [UIColor colorWithHue:hue saturation:[self neonSaturation:.82] brightness:brightness alpha:1];
        UIColor *middle = [UIColor colorWithHue:mode == 1 ? hue : fmod(hue + .13, 1)
                                    saturation:[self neonSaturation:.75] brightness:brightness alpha:1];
        UIColor *outer = [UIColor colorWithHue:mode == 1 ? hue : fmod(hue + .25, 1)
                                   saturation:[self neonSaturation:.9] brightness:brightness alpha:1];
        bloom.colors = @[(id)[inner colorWithAlphaComponent:level * .22].CGColor,
            (id)[inner colorWithAlphaComponent:level * .6].CGColor,
            (id)[middle colorWithAlphaComponent:level].CGColor,
            (id)[outer colorWithAlphaComponent:level * .5].CGColor,
            (id)[outer colorWithAlphaComponent:0].CGColor];
        bloom.locations = @[@0, @.22, @.52, @.78, @1];
        bloom.opacity = 0;
        [field addSublayer:bloom];
        CAKeyframeAnimation *spread = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
        spread.values = @[@.04, @.64, @1, @1.08];
        spread.keyTimes = @[@0, @.32, @.7, @1];
        spread.duration = duration;
        [bloom addAnimation:spread forKey:@"ambientExpansion"];
        CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        fade.values = @[@0, @1, @.9, @0];
        fade.keyTimes = @[@0, @.08, @.52, @1];
        fade.duration = duration;
        [bloom addAnimation:fade forKey:@"ambientFade"];
    }
}
// Only positively identified native layouts may illuminate key faces.
// WeType keeps its existing cut-out mask, even if a native-looking view exists.
- (BOOL)usesNativeKeycapGlow {
    if ([NSBundle.mainBundle.bundleIdentifier.lowercaseString containsString:@"wetype"]) return NO;
    for (UIView *v = self.superview; v && ![v isKindOfClass:UIWindow.class]; v = v.superview) {
        if (RKClassFeatures(v.class) & RKFeatureLayoutStar) return YES;
    }
    return NO;
}

// Conservative native nine-key detection: never change WeType's mask.
- (BOOL)usesNativeNineKeyBed {
    if ([NSBundle.mainBundle.bundleIdentifier.lowercaseString containsString:@"wetype"]) return NO;
    BOOL native = NO;
    for (UIView *v = self.superview; v && ![v isKindOfClass:UIWindow.class]; v = v.superview) {
        if (RKClassFeatures(v.class) & RKFeatureLayoutStar) { native = YES; break; }
    }
    if (!native || self.keyFrames.count < 9 || self.keyFrames.count > 25) return NO;
    CGFloat width = self.bounds.size.width;
    if (width <= 0) return NO;
    NSUInteger broadKeys = 0;
    for (NSValue *value in self.keyFrames) {
        CGRect r = value.CGRectValue;
        if (r.size.width >= width*.14 && r.size.width <= width*.30 &&
            r.size.height >= 25 && r.size.height <= 85) broadKeys++;
    }
    return broadKeys >= 8;
}

// Native keys need a separate luminous bed: a full-bed mask alone makes the
// much larger key faces dominate the thin seams, especially on nine-key.
// Keep this inside the existing pulse so both regions share its fade/limits.
- (CALayer *)nativeGutterMask {
    if (!self.keyFrames.count) return nil;
    CGRect bed = CGRectNull;
    for (NSValue *value in self.keyFrames) bed = CGRectUnion(bed,value.CGRectValue);
    CGRect area = CGRectIntersection(CGRectInset(bed,-3,-4),self.bounds);
    if (CGRectIsNull(area) || CGRectIsEmpty(area)) return nil;
    UIBezierPath *path = [UIBezierPath bezierPathWithRect:area];
    for (UIBezierPath *face in self.cachedFacePaths) [path appendPath:face];
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.frame = self.bounds;
    mask.path = path.CGPath;
    mask.fillRule = kCAFillRuleEvenOdd;
    return mask;
}

- (void)addNativeBedSpreadToPulse:(CALayer *)pulse origin:(CGPoint)origin
                           reach:(CGFloat)reach color:(UIColor *)color
                        duration:(CGFloat)duration reduce:(BOOL)reduce {
    if (![self usesNativeKeycapGlow]) return;
    CALayer *mask = [self nativeGutterMask];
    if (!mask) return;
    CALayer *bed = [CALayer layer];
    bed.frame = self.bounds;
    bed.mask = mask;
    [pulse addSublayer:bed];
    CAGradientLayer *wash = [CAGradientLayer layer];
    wash.type = kCAGradientLayerRadial;
    wash.frame = CGRectMake(origin.x-reach, origin.y-reach, reach*2, reach*2);
    wash.startPoint = CGPointMake(.5,.5);
    wash.endPoint = CGPointMake(1,1);
    wash.colors = @[(id)[color colorWithAlphaComponent:.9].CGColor,
                    (id)[color colorWithAlphaComponent:.85].CGColor,
                    (id)[color colorWithAlphaComponent:.58].CGColor,
                    (id)[color colorWithAlphaComponent:0].CGColor];
    wash.locations = @[@0,@.3,@.72,@1];
    [bed addSublayer:wash];
    if (!reduce) {
        CABasicAnimation *spread = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        spread.fromValue = @.06;
        spread.toValue = @1;
        spread.duration = duration;
        spread.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [wash addAnimation:spread forKey:@"nativeBedExpansion"];
    }
}

// Rebuild the 1.1.8 native "keyWave" outline on top of the new spreading
// pool. The deb ships only a compiled dylib; it cannot supply verbatim source.
// Each nearby key lights up as the expanding front arrives. WeType never enters.
- (void)addNativeKeyWavesToPulse:(CALayer *)pulse origin:(CGPoint)origin
                           reach:(CGFloat)reach color:(UIColor *)color
                        duration:(CGFloat)duration reduce:(BOOL)reduce {
    if (![self usesNativeKeycapGlow] || !self.cachedWaveGeometries.count) return;
    CGFloat maxDistance = MAX(1,reach);
    NSMutableArray<NSNumber *> *nearby = [NSMutableArray array];
    for (NSUInteger i = 0; i < self.cachedCenters.count; i++) {
        CGPoint center = self.cachedCenters[i].CGPointValue;
        CGFloat distance = hypot(center.x-origin.x,center.y-origin.y);
        if (distance <= maxDistance + 14) [nearby addObject:@(i)];
    }
    [nearby sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        CGPoint ca = self.cachedCenters[a.unsignedIntegerValue].CGPointValue;
        CGPoint cb = self.cachedCenters[b.unsignedIntegerValue].CGPointValue;
        CGFloat da = hypot(ca.x-origin.x,ca.y-origin.y);
        CGFloat db = hypot(cb.x-origin.x,cb.y-origin.y);
        return da < db ? NSOrderedAscending : (da > db ? NSOrderedDescending : NSOrderedSame);
    }];
    // Bound the layer cost even on a 26-key layout / rapid typing.
    NSUInteger count = MIN((NSUInteger)18,nearby.count);
    for (NSUInteger j = 0; j < count; j++) {
        NSUInteger index = nearby[j].unsignedIntegerValue;
        CGPoint center = self.cachedCenters[index].CGPointValue;
        CGFloat distance = hypot(center.x-origin.x,center.y-origin.y);
        RKKeyWaveGeometry *geometry = self.cachedWaveGeometries[index*2];
        CAShapeLayer *wave = [CAShapeLayer layer];
        wave.name = @"keyWave";
        wave.frame = geometry.edgeFrame;
        wave.path = geometry.outer.CGPath;
        wave.fillRule = kCAFillRuleEvenOdd;
        wave.fillColor = [color colorWithAlphaComponent:.85].CGColor;
        wave.opacity = 0;
        wave.contentsScale = self.window.screen.scale;
        [pulse addSublayer:wave];
        CFTimeInterval start = reduce ? 0 : duration*.38*MIN(1,distance/maxDistance);
        CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        fade.values = @[@0,@.9,@.65,@0];
        fade.keyTimes = @[@0,@.18,@.55,@1];
        fade.beginTime = start;
        fade.duration = MAX(.14,duration*.48);
        [wave addAnimation:fade forKey:@"waveFade"];
        if (!reduce) {
            CABasicAnimation *grow = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            grow.fromValue = @.82;
            grow.toValue = @1.06;
            grow.beginTime = start;
            grow.duration = fade.duration;
            grow.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [wave addAnimation:grow forKey:@"keyWaveExpansion"];
        }
    }
}

- (CALayer *)waveUnderCapMask {
    CGFloat screenScale = self.window.screen.scale;
    if (screenScale <= 0) screenScale = 2;
    // Native: let the existing wave illuminate both the bed and key faces.
    // WeType/unknown: retain the original face cut-outs and all animation values.
    BOOL nativeFaces = [self usesNativeKeycapGlow];
    if (!self.underlightMaskImage || self.underlightMaskIncludesNativeFaces != nativeFaces ||
        !CGRectEqualToRect(self.underlightMaskBounds,self.bounds) ||
        self.underlightMaskImage.scale != screenScale) {
        UIGraphicsBeginImageContextWithOptions(self.bounds.size, NO, screenScale);
        CGContextRef context = UIGraphicsGetCurrentContext();
        if (!context) { UIGraphicsEndImageContext(); return nil; }
        CGContextTranslateCTM(context,-self.bounds.origin.x,-self.bounds.origin.y);
        CGRect bed = CGRectNull;
        for (NSValue *value in self.keyFrames) bed = CGRectUnion(bed,value.CGRectValue);
        [[UIColor whiteColor] setFill];
        UIRectFill(CGRectIntersection(CGRectInset(bed,-3,-4),self.bounds));
        CGContextSetBlendMode(context,kCGBlendModeClear);
        // Cut out the actual rounded key-face shape, not the rectangular
        // hit-test frame. Rectangular cutouts leak square-edged shadows around
        // every cap when the under-key light spreads.
        if (!nativeFaces) for (NSValue *value in self.keyFrames) {
            UIBezierPath *face = RKKeyboardKeyFacePath(value.CGRectValue);
            CGContextAddPath(context,face.CGPath);
            CGContextFillPath(context);
        }
        self.underlightMaskImage = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        self.underlightMaskBounds = self.bounds;
        self.underlightMaskIncludesNativeFaces = nativeFaces;
    }
    if (!self.underlightMaskImage) return nil;
    CALayer *mask = [CALayer layer];
    mask.frame = self.bounds;
    mask.contentsScale = screenScale;
    mask.contents = (__bridge id)self.underlightMaskImage.CGImage;
    return mask;
}
// Both effects live in the exposed keyboard bed. Neither outlines keycaps.
- (void)showBedEffectAtPoint:(CGPoint)point style:(NSInteger)style {
    CGRect pressed = CGRectNull;
    for (NSValue *value in self.keyFrames) {
        CGRect rect = value.CGRectValue;
        if (CGRectContainsPoint(rect, point) && (CGRectIsNull(pressed) ||
            rect.size.width*rect.size.height < pressed.size.width*pressed.size.height)) pressed = rect;
    }
    if (CGRectIsNull(pressed) || CGRectIsEmpty(self.bounds)) return;
    CALayer *mask = [self waveUnderCapMask];
    if (!mask) return;
    CGFloat brightness = [self number:@"Brightness" fallback:.95 low:0 high:1];
    CGFloat alpha = [self number:@"Opacity" fallback:.65 low:0 high:1];
    if (brightness <= 0 || alpha <= 0) return;
    BOOL fast = RKAdaptiveFastInput() || RKAdaptiveLevel() >= 2;
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    NSUInteger limit = style == 0 ? 3 : (fast ? 1 : 2);
    while (self.layer.sublayers.count >= limit) [self.layer.sublayers.firstObject removeFromSuperlayer];
    NSInteger mode = (NSInteger)[self number:@"ColorMode" fallback:0 low:0 high:2];
    self.hue = fmod(self.hue+.137,1);
    CGFloat hue = mode == 1 ? [self number:@"Hue" fallback:.55 low:0 high:1] :
        (mode == 2 ? point.x/MAX(1,self.bounds.size.width) : self.hue);
    UIColor *color = [UIColor colorWithHue:hue saturation:[self neonSaturation:1] brightness:brightness alpha:1];
    CGFloat reach = MIN(210,MAX(100,[self number:@"BackgroundRadius" fallback:180 low:60 high:360]));
    CGFloat duration = MIN(.75,MAX(.42,[self number:@"Duration" fallback:.55 low:.15 high:1.2]));
    if (fast) { duration = .38; reach = MIN(reach,145); }
    if (style == 0) {
        // Broad ocean swells: wider reach, but slower than the small ripples.
        // Keep the same bounded pulse count and skip the trailing front when busy.
        reach = MIN(165,MAX(125,pressed.size.width*1.4));
        duration = 1.35;
    }
    if (reduce) reach = 32;
    CGPoint origin = CGPointMake(CGRectGetMidX(pressed),CGRectGetMaxY(pressed)+1);
    // Ripples originate just below the key so their first crest is visible immediately.
    CALayer *pulse = [CALayer layer];
    pulse.name = style == 0 ? @"RKBedRipples" : @"RKBedSpread";
    pulse.frame = self.bounds;
    pulse.bounds = self.bounds;
    pulse.opacity = 0;
    pulse.mask = mask;
    [self.layer addSublayer:pulse];
    [self addNativeBedSpreadToPulse:pulse origin:origin reach:reach color:color
                          duration:duration reduce:reduce];
    [self addNativeKeyWavesToPulse:pulse origin:origin reach:reach color:color
                         duration:duration reduce:reduce];
    CFTimeInterval now = [pulse convertTime:CACurrentMediaTime() fromLayer:nil];
    if (style == 0) {
        // A broad body, bright shoulder and crisp foam crest, followed by a weaker swell.
        NSUInteger fronts = fast || reduce ? 1 : 2;
        for (NSUInteger i = 0; i < fronts; i++) {
            for (NSUInteger pass = 0; pass < 3; pass++) {
                CAShapeLayer *ring = [CAShapeLayer layer];
                ring.frame = self.bounds;
                ring.bounds = self.bounds;
                ring.contentsScale = self.window.screen.scale;
                ring.fillColor = UIColor.clearColor.CGColor;
                UIColor *crest = [UIColor colorWithHue:hue
                    saturation:[self neonSaturation:.35] brightness:brightness alpha:1];
                UIColor *tint = pass == 2 ? crest : color;
                CGFloat layerAlpha = pass == 0 ? .38 : (pass == 1 ? .9 : 1);
                ring.strokeColor = [tint colorWithAlphaComponent:layerAlpha*(i ? .8 : 1)].CGColor;
                ring.lineWidth = pass == 0 ? 28 : (pass == 1 ? 14 : 3.5);
                ring.opacity = 0;
                CGFloat initial = reduce ? 26 : 8;
                UIBezierPath *start = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(origin.x-initial,origin.y-initial,initial*2,initial*2)];
                UIBezierPath *end = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(origin.x-reach,origin.y-reach,reach*2,reach*2)];
                ring.path = end.CGPath;
                [pulse addSublayer:ring];
                CFTimeInterval begin = now + i*duration*.25;
                if (!reduce) {
                    CABasicAnimation *expand = [CABasicAnimation animationWithKeyPath:@"path"];
                    expand.fromValue = (__bridge id)start.CGPath;
                    expand.toValue = (__bridge id)end.CGPath;
                    expand.beginTime = begin;
                    expand.duration = duration*.75;
                    expand.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
                    [ring addAnimation:expand forKey:@"roundWaveTravel"];
                }
                CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
                fade.values = @[@0,@1,@1,@0]; fade.keyTimes = @[@0,@.03,@.8,@1];
                fade.beginTime = begin; fade.duration = duration*.75;
                [ring addAnimation:fade forKey:@"roundWaveFade"];
            }
        }
    } else {
        // A compact, expanding pool with a defined edge, clipped to gaps.
        // No central flash, per-key outline, shadow, or key-face fill.
        CAGradientLayer *pool = [CAGradientLayer layer];
        pool.type = kCAGradientLayerRadial;
        pool.frame = CGRectMake(origin.x-reach,origin.y-reach,reach*2,reach*2);
        pool.startPoint = CGPointMake(.5,.5);
        pool.endPoint = CGPointMake(1,1);
        pool.colors = @[(id)[color colorWithAlphaComponent:.38].CGColor,
            (id)[color colorWithAlphaComponent:.75].CGColor,
            (id)color.CGColor, (id)[color colorWithAlphaComponent:0].CGColor];
        pool.locations = @[@0,@.4,@.72,@1];
        [pulse addSublayer:pool];
        if (!reduce) {
            CABasicAnimation *spread = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            spread.fromValue = @.06; spread.toValue = @1;
            spread.duration = duration;
            spread.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [pool addAnimation:spread forKey:@"bedSpreadTravel"];
        }
    }
    CAKeyframeAnimation *life = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    CGFloat peak = MIN(1,alpha*(style == 0 ? 1.55 : 1.35));
    life.values = @[@0,@(peak),@(peak),@0];
    life.keyTimes = @[@0,@.06,@.65,@1];
    life.duration = duration;
    [pulse addAnimation:life forKey:@"bedEffectLifetime"];
    // Transparent when finished; bounded pulses (three for ripples), no timer queue.
}

- (CGRect)pressedKeyAtPoint:(CGPoint)point {
    CGRect pressed = CGRectNull;
    for (NSValue *value in self.keyFrames) {
        CGRect rect = value.CGRectValue;
        if (CGRectContainsPoint(rect, point) && (CGRectIsNull(pressed) ||
            rect.size.width * rect.size.height < pressed.size.width * pressed.size.height)) pressed = rect;
    }
    return pressed;
}

// Native-only variant of WeType's spread. Keep showBedEffectAtPoint unchanged.
- (void)showNativeWeTypeSpreadAtPoint:(CGPoint)point {
    if (![self usesNativeKeycapGlow]) return;
    CGRect pressed = CGRectNull;
    for (NSValue *value in self.keyFrames) {
        CGRect rect = value.CGRectValue;
        if (CGRectContainsPoint(rect, point) && (CGRectIsNull(pressed) ||
            rect.size.width*rect.size.height < pressed.size.width*pressed.size.height)) pressed = rect;
    }
    if (CGRectIsNull(pressed) || CGRectIsEmpty(self.bounds)) return;
    // Native hit cells may tile the whole keyboard. Cut out inset faces,
    // not full hit cells, to preserve the seams on both 9/26-key layouts.
    CALayer *mask = [self nativeGutterMask];
    if (!mask) return;
    CGFloat brightness = [self number:@"Brightness" fallback:.95 low:0 high:1];
    CGFloat alpha = [self number:@"Opacity" fallback:.65 low:0 high:1];
    if (brightness <= 0 || alpha <= 0) return;
    BOOL fast = RKAdaptiveFastInput() || RKAdaptiveLevel() >= 2;
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    NSUInteger limit = fast ? 1 : 2;
    while (self.layer.sublayers.count >= limit) [self.layer.sublayers.firstObject removeFromSuperlayer];
    NSInteger mode = (NSInteger)[self number:@"ColorMode" fallback:0 low:0 high:2];
    self.hue = fmod(self.hue+.137,1);
    CGFloat hue = mode == 1 ? [self number:@"Hue" fallback:.55 low:0 high:1] :
        (mode == 2 ? point.x/MAX(1,self.bounds.size.width) : self.hue);
    UIColor *color = [UIColor colorWithHue:hue saturation:[self neonSaturation:1] brightness:brightness alpha:1];
    CGFloat reach = MIN(210,MAX(100,[self number:@"BackgroundRadius" fallback:180 low:60 high:360]));
    CGFloat duration = MIN(.75,MAX(.42,[self number:@"Duration" fallback:.55 low:.15 high:1.2]));
    if (fast) { duration = .38; reach = MIN(reach,145); }
    if (reduce) reach = 32;
    CGPoint origin = CGPointMake(CGRectGetMidX(pressed),CGRectGetMaxY(pressed)+1);
    CALayer *pulse = [CALayer layer];
    pulse.name = @"RKNativeWeTypeSpread";
    pulse.frame = self.bounds;
    pulse.bounds = self.bounds;
    pulse.opacity = 0;
    [self.layer addSublayer:pulse];
    CALayer *bed = [CALayer layer];
    bed.frame = self.bounds;
    bed.bounds = self.bounds;
    bed.mask = mask;
    [pulse addSublayer:bed];
    // This pool uses the same colors, stops, origin and animation as WeType.
    CAGradientLayer *pool = [CAGradientLayer layer];
    pool.type = kCAGradientLayerRadial;
    pool.frame = CGRectMake(origin.x-reach,origin.y-reach,reach*2,reach*2);
    pool.startPoint = CGPointMake(.5,.5);
    pool.endPoint = CGPointMake(1,1);
    pool.colors = @[(id)[color colorWithAlphaComponent:.38].CGColor,
        (id)[color colorWithAlphaComponent:.75].CGColor,
        (id)color.CGColor, (id)[color colorWithAlphaComponent:0].CGColor];
    pool.locations = @[@0,@.4,@.72,@1];
    [bed addSublayer:pool];
    // Only the tapped key gets an additional face-local expansion.
    UIBezierPath *facePath = RKKeyboardKeyFacePath(pressed);
    CGRect face = facePath.bounds;
    CAShapeLayer *capMask = [CAShapeLayer layer];
    capMask.frame = self.bounds;
    capMask.path = facePath.CGPath;
    CALayer *cap = [CALayer layer];
    cap.frame = self.bounds;
    cap.bounds = self.bounds;
    cap.mask = capMask;
    [pulse addSublayer:cap];
    CGPoint center = CGPointMake(CGRectGetMidX(face),CGRectGetMidY(face));
    CGFloat capReach = MAX(1,hypot(face.size.width,face.size.height)*.6);
    CAGradientLayer *capPool = [CAGradientLayer layer];
    capPool.type = pool.type;
    capPool.frame = CGRectMake(center.x-capReach,center.y-capReach,capReach*2,capReach*2);
    capPool.startPoint = pool.startPoint;
    capPool.endPoint = pool.endPoint;
    capPool.colors = pool.colors;
    capPool.locations = pool.locations;
    [cap addSublayer:capPool];
    if (!reduce) {
        CABasicAnimation *spread = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        spread.fromValue = @.06; spread.toValue = @1;
        spread.duration = duration;
        spread.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [pool addAnimation:spread forKey:@"bedSpreadTravel"];
        [capPool addAnimation:spread forKey:@"pressedCapSpreadTravel"];
    }
    CAKeyframeAnimation *life = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    CGFloat peak = MIN(1,alpha*1.35);
    life.values = @[@0,@(peak),@(peak),@0];
    life.keyTimes = @[@0,@.06,@.65,@1];
    life.duration = duration;
    [pulse addAnimation:life forKey:@"bedEffectLifetime"];
    // Shared lifetime and eviction: no timers, snapshots or per-neighbor waves.
}

- (void)showGapFlowAtPoint:(CGPoint)point {
    CGRect key=[self pressedKeyAtPoint:point]; if (CGRectIsNull(key)) return;
    for (CALayer *layer in self.layer.sublayers.copy) if ([layer.name isEqualToString:@"RKKeyGapFlow"]) [layer removeFromSuperlayer];
    CGFloat alpha=[self number:@"Opacity" fallback:.65 low:0 high:1]; self.hue=fmod(self.hue+.21,1);
    UIColor *c=[UIColor colorWithHue:self.hue saturation:.8 brightness:1 alpha:1]; CALayer *p=[CALayer layer]; p.name=@"RKKeyGapFlow"; p.frame=self.bounds; [self.layer addSublayer:p];
    CGPoint o=CGPointMake(CGRectGetMidX(key),CGRectGetMidY(key)); NSMutableArray *near=[NSMutableArray arrayWithArray:self.keyFrames];
    [near sortUsingComparator:^NSComparisonResult(NSValue *x,NSValue *y){CGRect a=x.CGRectValue,b=y.CGRectValue; CGFloat da=hypot(CGRectGetMidX(a)-o.x,CGRectGetMidY(a)-o.y),db=hypot(CGRectGetMidX(b)-o.x,CGRectGetMidY(b)-o.y); return da<db?NSOrderedAscending:(da>db?NSOrderedDescending:NSOrderedSame);}];
    NSUInteger count=MIN((NSUInteger)9,near.count); CGFloat duration=.72;
    for(NSUInteger i=0;i<count;i++){ CGRect r=[near[i] CGRectValue]; CAShapeLayer *dot=[CAShapeLayer layer]; dot.frame=self.bounds; CGFloat sz=i?3.0:5.5; dot.path=[UIBezierPath bezierPathWithOvalInRect:CGRectMake(CGRectGetMidX(r)-sz,CGRectGetMidY(r)-sz,sz*2,sz*2)].CGPath; dot.fillColor=[c colorWithAlphaComponent:i?(.35*alpha):alpha].CGColor; [p addSublayer:dot]; CAKeyframeAnimation *a=[CAKeyframeAnimation animationWithKeyPath:@"opacity"]; a.values=@[@0,@1,@0]; a.keyTimes=@[@0,@.12,@1]; a.beginTime=[p convertTime:CACurrentMediaTime() fromLayer:nil]+i*.055; a.duration=duration; [dot addAnimation:a forKey:@"starPulse"]; }
    CAKeyframeAnimation *life=[CAKeyframeAnimation animationWithKeyPath:@"opacity"]; life.values=@[@1,@1,@0]; life.keyTimes=@[@0,@.7,@1]; life.duration=duration+.5; [p addAnimation:life forKey:@"starLife"];
}


- (void)showRippleAtPoint:(CGPoint)point {
    [self showRippleAtPoint:point sourceView:nil];
}

- (void)clearLegacyKeycapFeedback {
    for (CALayer *layer in self.layer.sublayers.copy) {
        NSString *name = layer.name ?: @"";
        if ([name isEqualToString:@"neonKeyPress"] || [name isEqualToString:@"RKFastInputFeedback"]) {
            [layer removeAllAnimations];
            [layer removeFromSuperlayer];
        }
    }
}
- (void)showCrispUnderlightAtPoint:(CGPoint)point {
    CGRect pressed = CGRectNull;
    for (NSValue *value in self.keyFrames) {
        CGRect r = value.CGRectValue;
        if (CGRectContainsPoint(r, point) &&
            (CGRectIsNull(pressed) || r.size.width*r.size.height < pressed.size.width*pressed.size.height)) pressed = r;
    }
    if (CGRectIsNull(pressed) || CGRectIsEmpty(self.bounds)) return;
    CGFloat brightness = [self number:@"Brightness" fallback:.95 low:0 high:1];
    CGFloat opacity = [self number:@"Opacity" fallback:.65 low:0 high:1];
    if (brightness <= 0 || opacity <= 0) return;
    CGFloat screenScale = self.window.screen.scale;
    if (screenScale <= 0) screenScale = 2;
    // Native: let the existing wave illuminate both the bed and key faces.
    // WeType/unknown: retain the original face cut-outs and all animation values.
    BOOL nativeFaces = [self usesNativeKeycapGlow];
    if (!self.underlightMaskImage || self.underlightMaskIncludesNativeFaces != nativeFaces ||
        !CGRectEqualToRect(self.underlightMaskBounds,self.bounds) ||
        self.underlightMaskImage.scale != screenScale) {
        UIGraphicsBeginImageContextWithOptions(self.bounds.size, NO, screenScale);
        CGContextRef context = UIGraphicsGetCurrentContext();
        if (!context) { UIGraphicsEndImageContext(); return; }
        CGContextTranslateCTM(context,-self.bounds.origin.x,-self.bounds.origin.y);
        CGRect bed = CGRectNull;
        for (NSValue *value in self.keyFrames) bed = CGRectUnion(bed,value.CGRectValue);
        [[UIColor whiteColor] setFill];
        UIRectFill(CGRectIntersection(CGRectInset(bed,-3,-4),self.bounds));
        CGContextSetBlendMode(context,kCGBlendModeClear);
        // Cut out the actual rounded key-face shape, not the rectangular
        // hit-test frame. Rectangular cutouts leak square-edged shadows around
        // every cap when the under-key light spreads.
        if (!nativeFaces) for (NSValue *value in self.keyFrames) {
            UIBezierPath *face = RKKeyboardKeyFacePath(value.CGRectValue);
            CGContextAddPath(context,face.CGPath);
            CGContextFillPath(context);
        }
        self.underlightMaskImage = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        self.underlightMaskBounds = self.bounds;
        self.underlightMaskIncludesNativeFaces = nativeFaces;
    }
    if (!self.underlightMaskImage) return;
    BOOL fast = RKAdaptiveFastInput() || RKAdaptiveLevel() >= 2;
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    NSUInteger limit = fast ? 1 : 2;
    while (self.layer.sublayers.count >= limit) [self.layer.sublayers.firstObject removeFromSuperlayer];
    NSInteger mode = (NSInteger)[self number:@"ColorMode" fallback:0 low:0 high:2];
    self.hue = fmod(self.hue + .137,1);
    CGFloat hue = mode == 1 ? [self number:@"Hue" fallback:.55 low:0 high:1] :
        (mode == 2 ? point.x/MAX(1,self.bounds.size.width) : self.hue);
    UIColor *color = [UIColor colorWithHue:hue saturation:[self neonSaturation:1] brightness:brightness alpha:1];
    CALayer *pulse = [CALayer layer];
    pulse.name = @"RKExpandingUnderlight";
    pulse.frame = self.bounds;
    pulse.bounds = self.bounds;
    pulse.opacity = 0;
    CALayer *mask = [CALayer layer];
    mask.frame = self.bounds;
    mask.contentsScale = screenScale;
    mask.contents = (__bridge id)self.underlightMaskImage.CGImage;
    pulse.mask = mask;
    [self.layer addSublayer:pulse];
    // Launch from just underneath the pressed key, rather than its letter.
    CGPoint origin = CGPointMake(CGRectGetMidX(pressed),CGRectGetMaxY(pressed)+1);
    CGFloat reach = MIN(210,MAX(105,[self number:@"BackgroundRadius" fallback:180 low:60 high:360]));
    CGFloat duration = MIN(.65,MAX(.38,[self number:@"Duration" fallback:.55 low:.15 high:1.2]));
    if (fast) { reach = MIN(reach,145); duration = .38; }
    CGFloat initial = reduce ? 26 : 5;
    CGFloat finalRadius = reduce ? initial : reach;
    [self addNativeBedSpreadToPulse:pulse origin:origin reach:reach color:color
                          duration:duration reduce:reduce];
    [self addNativeKeyWavesToPulse:pulse origin:origin reach:reach color:color
                         duration:duration reduce:reduce];
    UIBezierPath *start = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(origin.x-initial,origin.y-initial,initial*2,initial*2)];
    UIBezierPath *end = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(origin.x-finalRadius,origin.y-finalRadius,finalRadius*2,finalRadius*2)];
    // A 20pt moving band with an 8pt bright core. No Gaussian blur or
    // whole-keyboard color wash. Both layers are clipped to the same gaps.
    for (NSUInteger pass = 0; pass < 2; pass++) {
        CAShapeLayer *ring = [CAShapeLayer layer];
        ring.frame = self.bounds;
        ring.bounds = self.bounds;
        ring.contentsScale = screenScale;
        ring.fillColor = UIColor.clearColor.CGColor;
        ring.strokeColor = [color colorWithAlphaComponent:pass ? 1 : .28].CGColor;
        ring.lineWidth = pass ? 8 : 20;
        ring.path = end.CGPath;
        [pulse addSublayer:ring];
        if (!reduce) {
            CABasicAnimation *expand = [CABasicAnimation animationWithKeyPath:@"path"];
            expand.fromValue = (__bridge id)start.CGPath;
            expand.toValue = (__bridge id)end.CGPath;
            expand.duration = duration;
            expand.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [ring addAnimation:expand forKey:@"underlightExpansion"];
        }
    }
    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    CGFloat peak = MIN(1,opacity*1.35);
    fade.values = @[@0,@(peak),@(peak),@0];
    fade.keyTimes = @[@0,@.06,@.62,@1];
    fade.duration = duration;
    [pulse addAnimation:fade forKey:@"underlightLifetime"];
    // Transparent after expiration; the next press evicts old layers (max two).
}

- (void)showAmbientBedAtPoint:(CGPoint)point {
    CGRect key=[self pressedKeyAtPoint:point]; if (CGRectIsNull(key) || CGRectIsEmpty(self.bounds)) return;
    for (CALayer *layer in self.layer.sublayers.copy) if ([layer.name isEqualToString:@"RKNewAmbientBed"]) [layer removeFromSuperlayer];
    CGFloat alpha=[self number:@"Opacity" fallback:.65 low:0 high:1];
    CGFloat brightness=[self number:@"Brightness" fallback:.95 low:0 high:1];
    if (alpha<=0 || brightness<=0) return;
    self.hue=fmod(self.hue+.09,1);
    UIColor *c=[UIColor colorWithHue:self.hue saturation:.78 brightness:brightness alpha:1];
    CALayer *p=[CALayer layer]; p.name=@"RKNewAmbientBed"; p.frame=self.bounds; p.opacity=0;
    p.mask=[self waveUnderCapMask];
    CAGradientLayer *g=[CAGradientLayer layer];
    g.frame=CGRectMake(-self.bounds.size.width,0,self.bounds.size.width*3,self.bounds.size.height);
    g.colors=@[(id)[c colorWithAlphaComponent:0].CGColor,(id)[c colorWithAlphaComponent:.18].CGColor,(id)[c colorWithAlphaComponent:.82].CGColor,(id)[c colorWithAlphaComponent:.12].CGColor,(id)[c colorWithAlphaComponent:0].CGColor];
    g.locations=@[@0,@.34,@.5,@.66,@1];
    [p addSublayer:g]; [self.layer addSublayer:p];
    CGFloat d=MIN(.9,MAX(.5,[self number:@"Duration" fallback:.65 low:.15 high:1.2]));
    CABasicAnimation *slide=[CABasicAnimation animationWithKeyPath:@"position.x"]; slide.fromValue=@(-self.bounds.size.width*.55); slide.toValue=@(self.bounds.size.width*1.55); slide.duration=d; slide.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]; [g addAnimation:slide forKey:@"auroraSlide"];
    CAKeyframeAnimation *fade=[CAKeyframeAnimation animationWithKeyPath:@"opacity"]; fade.values=@[@0,@(alpha),@(alpha*.72),@0]; fade.keyTimes=@[@0,@.18,@.62,@1]; fade.duration=d+.18; [p addAnimation:fade forKey:@"auroraLife"];
}
- (void)showMechanicalWaveAtPoint:(CGPoint)point {
    CGRect key=[self pressedKeyAtPoint:point]; if (CGRectIsNull(key)) return;
    for (CALayer *layer in self.layer.sublayers.copy) if ([layer.name isEqualToString:@"RKNewMechanicalWave"]) [layer removeFromSuperlayer];
    CGFloat alpha=[self number:@"Opacity" fallback:.65 low:0 high:1]; self.hue=fmod(self.hue+.14,1);
    UIColor *c=[UIColor colorWithHue:self.hue saturation:.9 brightness:1 alpha:1];
    CALayer *p=[CALayer layer]; p.name=@"RKNewMechanicalWave"; p.frame=self.bounds; [self.layer addSublayer:p];
    CGPoint o=CGPointMake(CGRectGetMidX(key),CGRectGetMaxY(key)); CGFloat r=MIN(190,MAX(85,[self number:@"BackgroundRadius" fallback:150 low:60 high:360]));
    UIBezierPath *a=[UIBezierPath bezierPathWithOvalInRect:CGRectMake(o.x-8,o.y-8,16,16)];
    UIBezierPath *b=[UIBezierPath bezierPathWithOvalInRect:CGRectMake(o.x-r,o.y-r,r*2,r*2)];
    for (NSUInteger i=0;i<2;i++) { CAShapeLayer *ring=[CAShapeLayer layer]; ring.frame=self.bounds; ring.fillColor=UIColor.clearColor.CGColor; ring.strokeColor=[c colorWithAlphaComponent:i?.9:.24].CGColor; ring.lineWidth=i?3.2:15; ring.path=b.CGPath; [p addSublayer:ring]; CABasicAnimation *path=[CABasicAnimation animationWithKeyPath:@"path"]; path.fromValue=(__bridge id)a.CGPath; path.toValue=(__bridge id)b.CGPath; path.duration=.62+i*.1; path.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]; [ring addAnimation:path forKey:@"rippleExpand"]; CAKeyframeAnimation *fade=[CAKeyframeAnimation animationWithKeyPath:@"opacity"]; fade.values=@[@0,@(alpha),@0]; fade.keyTimes=@[@0,@.12,@1]; fade.duration=.7+i*.1; [ring addAnimation:fade forKey:@"rippleFade"]; }
}
- (void)showEmberTrailAtPoint:(CGPoint)point {
    CGRect key=[self pressedKeyAtPoint:point]; if (CGRectIsNull(key)) return;
    for (CALayer *layer in self.layer.sublayers.copy) if ([layer.name isEqualToString:@"RKNewEmberTrail"]) [layer removeFromSuperlayer];
    self.hue=fmod(self.hue+.035,1); UIColor *c=[UIColor colorWithHue:self.hue saturation:.95 brightness:1 alpha:1];
    CALayer *p=[CALayer layer]; p.name=@"RKNewEmberTrail"; p.frame=self.bounds; [self.layer addSublayer:p];
    CGPoint o=CGPointMake(CGRectGetMidX(key),CGRectGetMidY(key)); NSMutableArray *near=[NSMutableArray arrayWithArray:self.keyFrames];
    [near sortUsingComparator:^NSComparisonResult(NSValue *x,NSValue *y){CGRect a=x.CGRectValue,b=y.CGRectValue; CGFloat da=hypot(CGRectGetMidX(a)-o.x,CGRectGetMidY(a)-o.y),db=hypot(CGRectGetMidX(b)-o.x,CGRectGetMidY(b)-o.y); return da<db?NSOrderedAscending:(da>db?NSOrderedDescending:NSOrderedSame);}];
    NSUInteger count=MIN((NSUInteger)7,near.count); UIBezierPath *trail=[UIBezierPath bezierPath];
    for(NSUInteger i=0;i<count;i++){CGRect r=[near[i] CGRectValue]; CGPoint q=CGPointMake(CGRectGetMidX(r),CGRectGetMidY(r)); if(i==0)[trail moveToPoint:q]; else [trail addLineToPoint:q];}
    CAShapeLayer *line=[CAShapeLayer layer]; line.frame=self.bounds; line.path=trail.CGPath; line.fillColor=UIColor.clearColor.CGColor; line.strokeColor=[c colorWithAlphaComponent:.95].CGColor; line.lineWidth=3; line.lineCap=kCALineCapRound; line.lineJoin=kCALineJoinRound; [p addSublayer:line];
    CABasicAnimation *draw=[CABasicAnimation animationWithKeyPath:@"strokeEnd"]; draw.fromValue=@0; draw.toValue=@1; draw.duration=.42; [line addAnimation:draw forKey:@"cometDraw"];
    CAKeyframeAnimation *fade=[CAKeyframeAnimation animationWithKeyPath:@"opacity"]; fade.values=@[@0,@1,@.75,@0]; fade.keyTimes=@[@0,@.12,@.55,@1]; fade.duration=.9; [p addAnimation:fade forKey:@"cometFade"];
}


- (void)showKeyBottomSpreadAtPoint:(CGPoint)point {
    CGRect key=[self pressedKeyAtPoint:point];
    if (CGRectIsNull(key) || CGRectIsEmpty(self.bounds)) return;
    for (CALayer *layer in self.layer.sublayers.copy)
        if ([layer.name isEqualToString:@"RKKeyBottomSpread"]) [layer removeFromSuperlayer];
    CGFloat alpha=[self number:@"Opacity" fallback:.65 low:0 high:1];
    CGFloat brightness=[self number:@"Brightness" fallback:.95 low:0 high:1];
    if (alpha<=0 || brightness<=0) return;
    self.hue=fmod(self.hue+.11,1);
    UIColor *color=[UIColor colorWithHue:self.hue saturation:.88 brightness:brightness alpha:1];
    CGPoint origin=CGPointMake(CGRectGetMidX(key),CGRectGetMaxY(key)+2);
    CGFloat reach=MIN(MAX(self.bounds.size.width,self.bounds.size.height)*.72,360);
    CGFloat duration=MIN(.95,MAX(.58,[self number:@"Duration" fallback:.7 low:.15 high:1.2]));
    CALayer *pulse=[CALayer layer]; pulse.name=@"RKKeyBottomSpread"; pulse.frame=self.bounds; pulse.opacity=0;
    pulse.mask=[self waveUnderCapMask];
    CAGradientLayer *wash=[CAGradientLayer layer]; wash.type=kCAGradientLayerRadial;
    wash.frame=CGRectMake(origin.x-reach,origin.y-reach,reach*2,reach*2);
    wash.startPoint=CGPointMake(.5,.5); wash.endPoint=CGPointMake(1,1);
    wash.colors=@[(id)[color colorWithAlphaComponent:.95].CGColor,
                  (id)[color colorWithAlphaComponent:.62].CGColor,
                  (id)[color colorWithAlphaComponent:.18].CGColor,
                  (id)[color colorWithAlphaComponent:0].CGColor];
    wash.locations=@[@0,@.16,@.52,@1];
    [pulse addSublayer:wash]; [self.layer addSublayer:pulse];
    CABasicAnimation *spread=[CABasicAnimation animationWithKeyPath:@"transform.scale"];
    spread.fromValue=@.035; spread.toValue=@1.0; spread.duration=duration;
    spread.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [wash addAnimation:spread forKey:@"bottomLightSpread"];
    CAShapeLayer *originGlow=[CAShapeLayer layer]; originGlow.frame=self.bounds;
    CGFloat w=MAX(18,key.size.width*.72), h=MAX(7,key.size.height*.16);
    originGlow.path=[UIBezierPath bezierPathWithRoundedRect:CGRectMake(origin.x-w/2,origin.y-h/2,w,h) cornerRadius:h/2].CGPath;
    originGlow.fillColor=[color colorWithAlphaComponent:alpha].CGColor;
    originGlow.shadowColor=color.CGColor; originGlow.shadowRadius=12; originGlow.shadowOpacity=.9;
    [pulse addSublayer:originGlow];
    CAKeyframeAnimation *originFade=[CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    originFade.values=@[@0,@1,@.55,@0]; originFade.keyTimes=@[@0,@.08,@.35,@1]; originFade.duration=duration+.2;
    [originGlow addAnimation:originFade forKey:@"bottomGlowFade"];
    CAKeyframeAnimation *life=[CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    life.values=@[@0,@(alpha),@(alpha*.78),@0]; life.keyTimes=@[@0,@.08,@.62,@1]; life.duration=duration+.22;
    [pulse addAnimation:life forKey:@"bottomSpreadFade"];
}


// A moving light segment follows the gutter network; never expands radially.
- (void)rk_showWanderingGuttersAtPoint:(CGPoint)point {
    CGRect key=[self pressedKeyAtPoint:point];
    if (CGRectIsNull(key) || !self.keyFrames.count) return;
    // This effect has its own key-bed clip: never illuminate the candidate bar.
    CGRect keyBed=CGRectNull;
    for (NSValue *value in self.keyFrames) keyBed=CGRectUnion(keyBed,value.CGRectValue);
    if (CGRectIsNull(keyBed) || CGRectIsEmpty(keyBed)) return;
    CGRect clip=CGRectIntersection(CGRectInset(keyBed,-2,0),self.bounds);
    UIBezierPath *gaps=[UIBezierPath bezierPathWithRect:clip];
    for (UIBezierPath *face in self.cachedFacePaths) [gaps appendPath:face];
    CAShapeLayer *mask=[CAShapeLayer layer]; mask.frame=self.bounds;
    mask.path=gaps.CGPath; mask.fillRule=kCAFillRuleEvenOdd;
    CGFloat alpha=[self number:@"Opacity" fallback:.65 low:0 high:1];
    CGFloat brightness=[self number:@"Brightness" fallback:.95 low:0 high:1];
    if (alpha<=0 || brightness<=0) return;
    for (CALayer *old in self.layer.sublayers.copy) [old removeFromSuperlayer];
    CGPoint origin=CGPointMake(CGRectGetMidX(key),CGRectGetMaxY(key)+1);
    CGFloat speed=MAX(300,self.bounds.size.width*1.3);
    CGFloat lifetime=1.65;
    self.hue=fmod(self.hue+.137,1);
    NSInteger mode=(NSInteger)[self number:@"ColorMode" fallback:0 low:0 high:2];
    CGFloat hue=mode==1 ? [self number:@"Hue" fallback:.55 low:0 high:1] : self.hue;
    UIColor *color=[UIColor colorWithHue:hue saturation:[self neonSaturation:1] brightness:brightness alpha:1];
    CALayer *pulse=[CALayer layer]; pulse.name=@"RKWanderingGutters";
    pulse.frame=self.bounds; pulse.mask=mask; pulse.opacity=0;
    [self.layer addSublayer:pulse];
    // Branch from the pressed key's lower edge into the connected gutter grid.
    // Each route grows from its source; distance controls arrival, not a circle mask.
    NSMutableArray<NSNumber *> *rows=[NSMutableArray array];
    NSMutableArray<NSNumber *> *columns=[NSMutableArray array];
    CGRect bed=CGRectNull;
    for (NSValue *v in self.keyFrames) {
        CGRect r=v.CGRectValue; bed=CGRectUnion(bed,r);
        CGFloat yy=CGRectGetMaxY(r)+1;
        BOOL found=NO;
        for (NSNumber *n in rows) if (fabs(n.doubleValue-yy)<7) {found=YES;break;}
        if (!found) [rows addObject:@(yy)];
        // Use gaps adjacent to the pressed row, so all branches have a visible
        // connection to the initial horizontal gutter rather than remote starts.
        if (fabs(CGRectGetMidY(r)-CGRectGetMidY(key))<8) {
            CGFloat xx=CGRectGetMaxX(r)+1;
            BOOL duplicate=NO;
            for (NSNumber *n in columns) if (fabs(n.doubleValue-xx)<7) {duplicate=YES;break;}
            if (!duplicate) [columns addObject:@(xx)];
        }
    }
    // Include the top edge, not just each row's bottom edge. This reaches
    // the upper numeric row while staying inside the actual key-bed bounds.
    CGFloat topEdge=CGRectGetMinY(bed)+1;
    [rows addObject:@(topEdge)];
    CGFloat left=CGRectGetMinX(bed)-1,right=CGRectGetMaxX(bed)+1;
    [columns addObject:@(left)];
    NSMutableArray<UIBezierPath *> *paths=[NSMutableArray array];
    NSMutableArray<NSNumber *> *delays=[NSMutableArray array];
    NSMutableArray<NSNumber *> *lengths=[NSMutableArray array];
    for (NSNumber *edge in @[@(left),@(right)]) {
        UIBezierPath *p=[UIBezierPath bezierPath]; [p moveToPoint:origin];
        [p addLineToPoint:CGPointMake(edge.doubleValue,origin.y)];
        [paths addObject:p]; [delays addObject:@0]; [lengths addObject:@(fabs(edge.doubleValue-origin.x))];
    }
    // The two edge trunks turn into every row; inner trunks provide nearby
    // branches, clipped by the same gutter mask used by the underlight.
    NSUInteger count=0;
    for (NSNumber *column in columns) {
        if (count++>=13) break;
        CGFloat x=column.doubleValue;
        for (NSNumber *row in rows) {
            CGFloat y=row.doubleValue;
            if (fabs(y-origin.y)<7) continue;
            UIBezierPath *p=[UIBezierPath bezierPath];
            [p moveToPoint:CGPointMake(x,origin.y)]; [p addLineToPoint:CGPointMake(x,y)];
            [paths addObject:p]; [delays addObject:@(fabs(x-origin.x)/speed)];
            [lengths addObject:@(fabs(y-origin.y))];
        }
    }
    for (NSNumber *row in rows) {
        CGFloat y=row.doubleValue; if (fabs(y-origin.y)<7) continue;
        for (NSNumber *edge in @[@(left),@(right)]) {
            CGFloat x=edge.doubleValue;
            UIBezierPath *p=[UIBezierPath bezierPath]; [p moveToPoint:CGPointMake(x,y)];
            [p addLineToPoint:CGPointMake(x==left?right:left,y)];
            [paths addObject:p]; [delays addObject:@((fabs(x-origin.x)+fabs(y-origin.y))/speed)];
            [lengths addObject:@(right-left)];
        }
    }
    CFTimeInterval now=[pulse convertTime:CACurrentMediaTime() fromLayer:nil];
    for (NSUInteger i=0;i<paths.count;i++) {
        CAShapeLayer *line=[CAShapeLayer layer]; line.frame=self.bounds;
        line.path=paths[i].CGPath; line.fillColor=UIColor.clearColor.CGColor;
        line.strokeColor=[color colorWithAlphaComponent:.65].CGColor;
        line.lineWidth=3; line.lineCap=kCALineCapRound; line.lineJoin=kCALineJoinRound;
        line.strokeEnd=0; [pulse addSublayer:line];
        CABasicAnimation *grow=[CABasicAnimation animationWithKeyPath:@"strokeEnd"];
        grow.fromValue=@0; grow.toValue=@1; grow.beginTime=now+delays[i].doubleValue;
        grow.duration=MAX(.04,lengths[i].doubleValue/speed);
        grow.fillMode=kCAFillModeBoth; grow.removedOnCompletion=NO;
        [line addAnimation:grow forKey:@"connectedGutterSpread"];
        lifetime=MAX(lifetime,delays[i].doubleValue+grow.duration+.45);
    }
    CAKeyframeAnimation *fade=[CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    fade.values=@[@0,@(alpha),@(alpha),@0]; fade.keyTimes=@[@0,@.03,@.68,@1];
    fade.duration=lifetime; [pulse addAnimation:fade forKey:@"networkLifetime"];
    __weak CALayer *weakPulse=pulse;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((lifetime+.05)*NSEC_PER_SEC)),dispatch_get_main_queue(),^{[weakPulse removeFromSuperlayer];});
}

- (void)showRippleAtPoint:(CGPoint)point sourceView:(UIView *)sourceView {
    // Configuration is cached and invalidated by the settings Darwin notification.
    // Do not perform preference/transport checks on every key press.
    // Input activity is recorded once in sendEvent, before decoration coalescing.
    NSString *bid = NSBundle.mainBundle.bundleIdentifier.lowercaseString ?: @"";
    BOOL weType = [bid containsString:@"wetype"];
    if (![self flag:@"Enabled"] || ![self flag:@"RippleEnabled"] || ![self flag:weType ? @"WeChatKeyboard" : @"NativeKeyboard"]) {
        for (CALayer *l in self.layer.sublayers.copy) [l removeFromSuperlayer];
        return;
    }
    if (!self.window || self.hidden) return;
    NSInteger style = (NSInteger)[self number:@"EffectStyle" fallback:0 low:0 high:7];
    if(style==4){[self showAmbientBedAtPoint:point];return;}
    if(style==5){[self showMechanicalWaveAtPoint:point];return;}
    if(style==6){[self showKeyBottomSpreadAtPoint:point];return;}
    if(style==7){[self rk_showWanderingGuttersAtPoint:point];return;}
    // Bed-only styles must not coexist with a captured keycap feedback layer.
    if (style == 0 || style == 1 || style >= 3) [self clearLegacyKeycapFeedback];
    // Keep the user's original configured style; adaptive mode only reduces work.
    if (style != self.lastStyle) {
        for (CALayer *layer in self.layer.sublayers.copy) [layer removeFromSuperlayer];
        self.lastStyle = style;
    }
    if (style == 1 && !weType && [self usesNativeKeycapGlow]) {
        [self showNativeWeTypeSpreadAtPoint:point];
        return;
    }
    if (style == 3) {
        [self showCrispUnderlightAtPoint:point];
        return;
    }
    if (style == 0 || style == 1) {
        [self showBedEffectAtPoint:point style:style];
        return;
    }
    CGFloat brightness = [self number:@"Brightness" fallback:.95 low:0 high:1];
    CGFloat duration = [self number:@"Duration" fallback:.55 low:.15 high:1.2];
    NSUInteger limit = (NSUInteger)[self number:@"MaxEffects" fallback:4 low:1 high:8];
    while (self.layer.sublayers.count >= limit) [self.layer.sublayers.firstObject removeFromSuperlayer];
    NSInteger mode = (NSInteger)[self number:@"ColorMode" fallback:0 low:0 high:2];
    self.hue = fmod(self.hue + .137, 1);
    CGFloat hue = mode == 1 ? [self number:@"Hue" fallback:.55 low:0 high:1] : (mode == 2 ? point.x / MAX(1,self.bounds.size.width) : self.hue);
    if (style == 2) {
        for (NSValue *value in self.keyFrames) {
            if (!CGRectContainsPoint(value.CGRectValue, point)) continue;
            self.pressHue = fmod(self.pressHue + .38196601125, 1);
            BOOL single = [self number:@"PressColorMode" fallback:0 low:0 high:1] == 1;
            UIColor *color = single ? RKKeyboardColor(self.config, @"PressColor") :
                [UIColor colorWithHue:self.pressHue saturation:1 brightness:1 alpha:1];
            CGFloat pressBrightness = [self number:@"PressBrightness" fallback:1 low:0 high:1];
            NSInteger theme = [self.config[@"Theme"] integerValue];
            if (theme >= 1 && theme <= 9) {
                // Preset themes take priority; Custom retains independent press colors.
                color = [UIColor colorWithHue:hue saturation:[self neonSaturation:1]
                                   brightness:1 alpha:1];
                pressBrightness = brightness;
            }
            RKShowNeonKeyPress(self, value.CGRectValue, color,
                pressBrightness,
                duration, UIAccessibilityIsReduceMotionEnabled() || [self flag:@"SmartPerformance"], sourceView);
            break;
        }
        return;
    }
}
@end
