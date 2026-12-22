#import <string.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <mach/mach.h>
#import "FrameStats.h"

// Presentation callbacks can arrive off the main thread. Keep UIKit and
// statistics work outside the lock. No layers or drawables are retained.
static os_unfair_lock frameLock = OS_UNFAIR_LOCK_INIT;
static SFStream streams[SFStreamCount];
static double sessionStart;
static BOOL observing;

static void startSession(BOOL active) {
    os_unfair_lock_lock(&frameLock);
    observing = active;
    sessionStart = CACurrentMediaTime();
    memset(streams, 0, sizeof streams);
    os_unfair_lock_unlock(&frameLock);
}

static void recordFrame(SFSource source, uintptr_t key, uint64_t pixels, double t) {
    os_unfair_lock_lock(&frameLock);
    if (observing && t >= sessionStart) sfSample(streams, source, key, pixels, t);
    os_unfair_lock_unlock(&frameLock);
}

static id<CAMetalDrawable> (*nextDrawable)(CAMetalLayer *, SEL);
static id<CAMetalDrawable> measuredDrawable(CAMetalLayer *layer, SEL cmd) {
    id<CAMetalDrawable> drawable = nextDrawable(layer, cmd);
    if (drawable && [drawable respondsToSelector:@selector(addPresentedHandler:)]) {
        uintptr_t key = (uintptr_t)(__bridge void *)layer;
        id<MTLTexture> texture = drawable.texture;
        uint64_t pixels = (uint64_t)texture.width * texture.height;
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            double time = shown.presentedTime;
            if (time > 0) recordFrame(SFMetal, key, pixels, time);
        }];
    }
    return drawable;
}

// Optional legacy path. Count successful renderbuffer submissions only.
// OpenGL ES has no equivalent of MTLDrawable.presentedTime here.
static BOOL (*glPresent)(id, SEL, unsigned int);
static BOOL measuredGL(id context, SEL cmd, unsigned int target) {
    BOOL ok = glPresent(context, cmd, target);
    if (ok) recordFrame(SFOpenGL, (uintptr_t)(__bridge void *)context, 0, CACurrentMediaTime());
    return ok;
}

static void installGLIfLoaded(void) {
    if (glPresent) return;
    Method m = class_getInstanceMethod(objc_lookUpClass("EAGLContext"),
                                       sel_registerName("presentRenderbuffer:"));
    if (m) {
        glPresent = (__typeof__(glPresent))method_getImplementation(m);
        method_setImplementation(m, (IMP)measuredGL);
    }
}

static NSString *memoryString(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) return @"—";
    double mib = info.phys_footprint / 1048576.0;
    return mib >= 1024 ? [NSString stringWithFormat:@"%.2f GiB", mib / 1024]
                       : [NSString stringWithFormat:@"%.0f MiB", mib];
}

static NSString *thermalString(void) {
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: return @"Nominal";
        case NSProcessInfoThermalStateFair: return @"Fair";
        case NSProcessInfoThermalStateSerious: return @"Serious";
        case NSProcessInfoThermalStateCritical: return @"Critical";
        default: return @"—";
    }
}

static NSString *const prefsKey = @"SimpleFPS.HUD.v1";
static const CGFloat scales[] = {0.85, 1, 1.3};

@interface SFPSPanel : UIView
- (void)update:(SFStats)stats source:(SFSource)source link:(SFStats)link;
@property(nonatomic, readonly) BOOL expanded;
- (void)positionInWindow;
@end

@implementation SFPSPanel {
    UILabel *_rate, *_unit, *_kind;
    NSArray<UILabel *> *_titles, *_values;
    UIView *_divider;
    NSInteger _size;
    CGPoint _anchor;
    double _lastSystemRead;
}

static UILabel *makeLabel(UIView *parent, NSString *text, NSTextAlignment alignment) {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.textAlignment = alignment;
    label.textColor = UIColor.whiteColor;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    [parent addSubview:label];
    return label;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0.055 alpha:0.83];
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.22].CGColor;
    self.layer.zPosition = 10000;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = @"SimpleFPS";
    self.accessibilityHint = @"Tap for details, hold to resize, drag to move.";
    self.accessibilityTraits = UIAccessibilityTraitButton;

    NSDictionary *settings = [NSUserDefaults.standardUserDefaults dictionaryForKey:prefsKey];
    _size = settings ? [settings[@"size"] integerValue] : 1;
    if (_size < 0 || _size > 2) _size = 1;
    _anchor = CGPointMake([settings[@"x"] doubleValue], [settings[@"y"] doubleValue]);
    _expanded = [settings[@"expanded"] boolValue];

    _rate = makeLabel(self, @"—", NSTextAlignmentLeft);
    _unit = makeLabel(self, @"", NSTextAlignmentLeft);
    _kind = makeLabel(self, @"", NSTextAlignmentLeft);
    _kind.textColor = [UIColor colorWithWhite:0.8 alpha:1];
    _divider = [[UIView alloc] init];
    _divider.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
    [self addSubview:_divider];
    NSMutableArray *titles = [NSMutableArray array], *values = [NSMutableArray array];
    for (NSString *name in @[@"Frame time", @"1% low", @"Memory", @"Thermal", @"UI link"]) {
        UILabel *title = makeLabel(self, name, NSTextAlignmentLeft);
        title.textColor = _kind.textColor;
        [titles addObject:title];
        [values addObject:makeLabel(self, @"—", NSTextAlignmentRight)];
    }
    _titles = [titles copy];
    _values = [values copy];

    UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(movePanel:)];
    drag.maximumNumberOfTouches = 1;
    [self addGestureRecognizer:drag];
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(resize:)];
    hold.minimumPressDuration = 0.48;
    [self addGestureRecognizer:hold];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleDetails)];
    [tap requireGestureRecognizerToFail:hold];
    [self addGestureRecognizer:tap];
    [self configure];
    return self;
}

- (void)configure {
    CGFloat s = scales[_size];
    self.bounds = CGRectMake(0, 0, round((_expanded ? 182 : 114) * s),
                             round((_expanded ? 166 : 52) * s));
    self.layer.cornerRadius = 14 * s;
    _rate.frame = CGRectMake(10*s, 4*s, 54*s, 44*s);
    _rate.font = [UIFont monospacedDigitSystemFontOfSize:27*s weight:UIFontWeightBold];
    _unit.frame = CGRectMake(66*s, 9*s, 44*s, 17*s);
    _unit.font = [UIFont systemFontOfSize:13*s weight:UIFontWeightBold];
    _kind.frame = CGRectMake(66*s, 25*s, (_expanded ? 108 : 44)*s, 16*s);
    _kind.font = [UIFont systemFontOfSize:11*s weight:UIFontWeightMedium];
    _divider.frame = CGRectMake(11*s, 51*s, 160*s, 0.5);
    _divider.hidden = !_expanded;
    for (NSUInteger i = 0; i < _titles.count; i++) {
        CGFloat y = (56 + 20*i) * s;
        _titles[i].frame = CGRectMake(11*s, y, 72*s, 20*s);
        _values[i].frame = CGRectMake(84*s, y, 87*s, 20*s);
        _titles[i].font = [UIFont systemFontOfSize:12*s weight:UIFontWeightMedium];
        _values[i].font = [UIFont monospacedDigitSystemFontOfSize:12*s weight:UIFontWeightSemibold];
        _titles[i].hidden = !_expanded;
        _values[i].hidden = !_expanded;
    }
    _lastSystemRead = 0;
    [self positionInWindow];
}

- (CGRect)movementArea {
    CGRect safe = CGRectInset(UIEdgeInsetsInsetRect(self.superview.bounds, self.superview.safeAreaInsets), 8, 8);
    safe.size.width = MAX(0, safe.size.width - self.bounds.size.width);
    safe.size.height = MAX(0, safe.size.height - self.bounds.size.height);
    return safe;
}

- (void)positionInWindow {
    if (!self.superview) return;
    CGRect area = [self movementArea];
    CGPoint centre = CGPointMake(round(area.origin.x + area.size.width * _anchor.x) + self.bounds.size.width/2,
                                 round(area.origin.y + area.size.height * _anchor.y) + self.bounds.size.height/2);
    if (!CGPointEqualToPoint(self.center, centre)) self.center = centre;
}

- (void)saveSettings {
    [NSUserDefaults.standardUserDefaults setObject:@{@"size":@(_size), @"expanded":@(_expanded),
        @"x":@(_anchor.x), @"y":@(_anchor.y)} forKey:prefsKey];
}

- (void)movePanel:(UIPanGestureRecognizer *)pan {
    if (!self.superview) return;
    CGRect area = [self movementArea];
    CGPoint delta = [pan translationInView:self.superview];
    [pan setTranslation:CGPointZero inView:self.superview];
    if (area.size.width) _anchor.x = fmin(1, fmax(0, _anchor.x + delta.x/area.size.width));
    if (area.size.height) _anchor.y = fmin(1, fmax(0, _anchor.y + delta.y/area.size.height));
    [self positionInWindow];
    if (pan.state == UIGestureRecognizerStateEnded) [self saveSettings];
}

- (void)resize:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    _size = (_size + 1) % 3;
    [self configure];
    [self saveSettings];
}

- (void)toggleDetails {
    _expanded = !_expanded;
    [self configure];
    [self saveSettings];
}

- (BOOL)accessibilityActivate {
    [self toggleDetails];
    return YES;
}

- (void)update:(SFStats)stats source:(SFSource)source link:(SFStats)link {
    BOOL ui = source == SFLink;
    NSString *kind = ui ? @"UI link" : (source == SFMetal ? @"Metal" : @"GL ES");
    if (_expanded && !ui) kind = source == SFMetal ? @"Metal · shown" : @"GL ES · submitted";
    NSString *number = stats.ready ? [NSString stringWithFormat:@"%.0f", stats.fps] : @"—";
    if (![_rate.text isEqualToString:number] || ![_kind.text isEqualToString:kind]) {
        _rate.text = number;
        _unit.text = ui ? @"Hz" : @"FPS";
        _kind.text = kind;
        _rate.textColor = (ui || !stats.ready) ? UIColor.systemTealColor :
                          stats.fps >= 55 ? UIColor.systemGreenColor :
                          stats.fps >= 30 ? UIColor.systemYellowColor : UIColor.systemRedColor;
        self.accessibilityValue = [NSString stringWithFormat:@"%@ %@, %@", number, _unit.text, kind];
    }
    if (!_expanded) return;
    _titles[0].text = ui ? @"Link time" : @"Frame time";
    _values[0].text = stats.milliseconds > 0 ? [NSString stringWithFormat:@"%.2f ms", stats.milliseconds] : @"—";
    _values[1].text = stats.lowReady && !ui ? [NSString stringWithFormat:@"%.0f FPS", stats.low] : @"—";
    _values[4].text = link.ready ? [NSString stringWithFormat:@"%.0f Hz", link.fps] : @"—";
    double now = CACurrentMediaTime();
    if (now - _lastSystemRead >= 1) {
        _values[2].text = memoryString();
        _values[3].text = thermalString();
        _lastSystemRead = now;
    }
}
@end

// Attach a small view directly to a normal app window. Only the panel's
// bounds receive touches. Do not take key-window status or install an
// input intercept over the rest of the screen.
static UIWindow *foregroundWindow(void) {
    UIWindow *candidate = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.hidden || w.alpha <= 0 || !w.rootViewController ||
                w.windowLevel != UIWindowLevelNormal || CGRectIsEmpty(w.bounds)) continue;
            if (w.isKeyWindow) return w;
            if (!candidate) candidate = w;
        }
    }
    return candidate;
}

@interface SFPSMonitor : NSObject
- (void)start;
@end

@implementation SFPSMonitor {
    SFPSPanel *_panel;
    NSTimer *_timer;
    CADisplayLink *_link;
    SFHistoryBuffer _linkHistory;
}

- (void)start {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(resume:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(suspend:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(suspend:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) [self resume:nil];
}

- (void)resume:(NSNotification *)note {
    if (_timer) return;
    startSession(YES);
    installGLIfLoaded();
    _timer = [NSTimer timerWithTimeInterval:0.25 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
    _timer.tolerance = 0.025;
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    [self refresh:_timer];
}

- (void)suspend:(NSNotification *)note {
    startSession(NO);
    [_timer invalidate];
    _timer = nil;
    [self setLinkEnabled:NO];
    [_panel removeFromSuperview];
}

- (void)setLinkEnabled:(BOOL)enabled {
    if (enabled == (_link != nil)) return;
    _linkHistory.count = _linkHistory.next = 0;
    if (!enabled) {
        [_link invalidate];
        _link = nil;
        return;
    }
    // This measures our own UI callbacks only. Leave rate preferences alone.
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)tick:(CADisplayLink *)link {
    sfRecord(&_linkHistory, link.timestamp);
}

- (void)refresh:(NSTimer *)timer {
    UIWindow *window = foregroundWindow();
    if (!window) {
        [_panel removeFromSuperview];
        [self setLinkEnabled:NO];
        return;
    }
    if (!_panel) _panel = [[SFPSPanel alloc] initWithFrame:CGRectZero];
    if (_panel.superview != window) [window addSubview:_panel];
    [_panel positionInWindow];

    double now = CACurrentMediaTime();
    SFHistoryBuffer snapshot;
    SFSource source = SFLink;
    os_unfair_lock_lock(&frameLock);
    const SFStream *selected = sfSelect(streams, now);
    if (selected) {
        snapshot = selected->history;
        source = selected->source;
    }
    os_unfair_lock_unlock(&frameLock);
    if (source == SFLink && !glPresent) installGLIfLoaded();
    [self setLinkEnabled:source == SFLink || _panel.expanded];
    SFStats link = sfMeasure(&_linkHistory, now, false);
    SFStats stats = source == SFLink ? link : sfMeasure(&snapshot, now, _panel.expanded);
    [_panel update:stats source:source link:link];
}
@end

__attribute__((constructor))
static void initializeSimpleFPS(void) {
    @autoreleasepool {
        Method m = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
        if (m) {
            nextDrawable = (__typeof__(nextDrawable))method_getImplementation(m);
            method_setImplementation(m, (IMP)measuredDrawable);
        }
        installGLIfLoaded();
        dispatch_async(dispatch_get_main_queue(), ^{
            static SFPSMonitor *monitor;
            monitor = [SFPSMonitor new];
            [monitor start];
        });
    }
}
