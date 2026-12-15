//
//  XYBTNotificationShrink.m
//

#import "XYBTNotificationShrink.h"
#import "XYBTConfig.h"
#import "XYBTClockController.h"
#import "XYBTLog.h"
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>

#pragma mark - 几何 / 状态

// 通知顶部 y 与时钟回缩的映射参数（真机可调，先给合理默认）：
//  当最近通知顶部 <= kShrinkFullTopY（约 150pt，贴近时钟）时，回缩到配置的 ShrinkHeight；
//  当最近通知顶部 >= kShrinkNoneTopY（约 320pt，远离时钟）时，保持默认高度。
static const CGFloat kShrinkFullTopY = 150.0;
static const CGFloat kShrinkNoneTopY  = 340.0;
// 动画插值：每帧逼近目标的比例（越大越快），配合 CADisplayLink。
static const double kAnimationLerp = 0.18;
// 布局重算节流（秒），避免 layoutSubviews 高频触发。
static const NSTimeInterval kRecalcThrottle = 0.05;
// 无通知时恢复的延迟（秒），避免通知短暂消失导致抖动。
static const NSTimeInterval kRelaxDelay = 0.35;

@interface XYBTNotificationShrink ()
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) double animatedAxis;
@property (nonatomic, assign) double targetAxis;
@property (nonatomic, assign) NSTimeInterval lastRecalcTime;
@property (nonatomic, assign) NSTimeInterval lastNotificationTime;
@property (nonatomic, assign) BOOL coverSheetVisible;
@property (nonatomic, assign) BOOL installed;
@property (nonatomic, strong) NSMutableSet<NSString *> *hookedClasses;
@end

@implementation XYBTNotificationShrink

+ (instancetype)shared {
    static XYBTNotificationShrink *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[XYBTNotificationShrink alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _animatedAxis = [XYBTConfig heightAxis];
        _targetAxis = [XYBTConfig heightAxis];
        _hookedClasses = [NSMutableSet set];
    }
    return self;
}

#pragma mark - 安装 hook

- (void)install {
    if (self.installed) return;
    self.installed = YES;

    // v1.0.0-5 稳定性优先：临时关闭 block-based 通知 hook。
    // 原因：arm64e 上用 imp_implementationWithBlock 替换 NCNotificationListView /
    // CSCoverSheetViewController 等系统方法，在部分 iOS17 真机上会在 hook 安装后、
    // 尚未 attach 时钟时就触发 SpringBoard 崩溃循环。待时钟字体路径验证稳定后，
    // 改用与 Clock 一致的 C 函数 IMP（无 block trampoline）重写并重新打开。
    static const BOOL kXYBTShrinkHookEnabled = NO;
    if (!kXYBTShrinkHookEnabled) {
        XYBTLogAlways(@"[Shrink] 通知回缩 hook 本版暂不安装（稳定性优先，后续以 C 函数 IMP 重写）");
        return;
    }

    // 通知列表：didMoveToWindow / layoutSubviews（布局时机已足够覆盖通知出现/上滑）。
    // 注意：绝不 hook setFrame: —— 它的参数是 CGRect 结构体（arm64 走 x2/x3 双寄存器），
    // 用 imp_implementationWithBlock 的 id 签名透传会 ABI 错配导致 SpringBoard 崩溃循环。
    [self hookClass:@"NCNotificationListView"
           selectors:@[@"didMoveToWindow", @"layoutSubviews"]
           handler:^(id selfObj, SEL _cmd, ...) {
        [XYBTNotificationShrink.shared scheduleRecalculate];
    }];

    // 通知结构化列表控制器：布局变化
    [self hookClass:@"NCNotificationStructuredListViewController"
           selectors:@[@"viewWillLayoutSubviews", @"viewDidLayoutSubviews"]
           handler:^(id selfObj, SEL _cmd, ...) {
        [XYBTNotificationShrink.shared scheduleRecalculate];
    }];

    // 锁屏控制器：出现/消失（决定是否在锁屏场景回缩）
    [self hookClass:@"CSCoverSheetViewController"
           selectors:@[@"viewWillAppear:", @"viewDidAppear:", @"viewDidDisappear:"]
           handler:^(id selfObj, SEL _cmd, ...) {
        BOOL appear = [NSStringFromSelector(_cmd) containsString:@"Appear"];
        [XYBTNotificationShrink.shared coverSheetDidAppear:appear];
        [XYBTNotificationShrink.shared scheduleRecalculate];
    }];

    // 启动 displayLink（暂停时不占 CPU；仅在需要动画时 resume）。
    [self startDisplayLink];
    XYBTLogAlways(@"[Shrink] hooks installed");
}

#pragma mark - 纯 runtime hook 安装（method_setImplementation，不链 substrate）

// 通用 hook：对类的每个 selector 安装同一个可变参数 replacement。
// replacement 用 va_list 透传参数较复杂，这里为每个 selector 生成独立的、签名匹配的 IMP。
- (void)hookClass:(NSString *)className selectors:(NSArray<NSString *> *)selectors
          handler:(void (^)(id, SEL, ...))handler {
    Class cls = NSClassFromString(className);
    if (!cls) {
        XYBTLog(@"[Shrink] class not found: %@", className);
        return;
    }
    for (NSString *selName in selectors) {
        SEL sel = NSSelectorFromString(selName);
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) {
            XYBTLog(@"[Shrink] %@ %@ not found", className, selName);
            continue;
        }
        [self hookMethod:m class:cls selector:sel handler:handler];
    }
}

- (void)hookMethod:(Method)m class:(Class)cls selector:(SEL)sel
           handler:(void (^)(id, SEL, ...))handler {
    // 保存原 IMP 到关联对象，replacement 内通过 objc_getAssociatedObject 取回。
    IMP origIMP = method_getImplementation(m);
    NSString *key = [NSString stringWithFormat:@"xybt_orig_%@_%@",
                     NSStringFromClass(cls), NSStringFromSelector(sel)];
    objc_setAssociatedObject(cls, NSSelectorFromString(key),
                             [NSValue valueWithPointer:origIMP],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // 用 block 作为 IMP：block 签名必须与方法 ABI 严格一致。
    // 关键：不能用 method_getTypeEncoding 字符串下标猜参数类型（编码串含返回类型、
    // 帧大小、偏移数字，下标极易错位）。必须用 method_getArgumentType 取“第 N 个参数”
    // 的真实类型。这里只安全支持：无参方法、单 BOOL/char、单对象 id/Class。
    // 遇到结构体（{，如 CGRect/CGPoint）、double/float、指针/块等一律跳过，绝不替换，
    // 否则 arm64 寄存器/栈参数错位会直接 EXC_BAD_ACCESS 导致循环注销。
    unsigned argCount = method_getNumberOfArguments(m); // 含 self(_arg0)、_cmd(_arg1)
    IMP replacement = NULL;

    if (argCount <= 2) {
        // 无参实例方法：(id self, SEL _cmd)
        replacement = imp_implementationWithBlock(^(id selfObj, SEL _cmd) {
            @try { handler(selfObj, _cmd); } @catch (__unused NSException *e) {}
            IMP orig = [self origIMPForClass:cls selector:sel];
            if (orig) ((void (*)(id, SEL))orig)(selfObj, _cmd);
        });
    } else if (argCount == 3) {
        char argType[64] = {0};
        method_getArgumentType(m, 2, argType, sizeof(argType)); // 第一个实际参数
        char t = argType[0];
        if (t == 'B' || t == 'c' || t == 'C') {
            // BOOL / char / unsigned char（arm64 上都是整数寄存器，按 BOOL 透传安全）。
            replacement = imp_implementationWithBlock(^(id selfObj, SEL _cmd, BOOL arg) {
                @try { handler(selfObj, _cmd, arg); } @catch (__unused NSException *e) {}
                IMP orig = [self origIMPForClass:cls selector:sel];
                if (orig) ((void (*)(id, SEL, BOOL))orig)(selfObj, _cmd, arg);
            });
        } else if (t == '@' || t == '#') {
            // 对象 / 类。
            replacement = imp_implementationWithBlock(^(id selfObj, SEL _cmd, id arg) {
                @try { handler(selfObj, _cmd, arg); } @catch (__unused NSException *e) {}
                IMP orig = [self origIMPForClass:cls selector:sel];
                if (orig) ((void (*)(id, SEL, id))orig)(selfObj, _cmd, arg);
            });
        } else {
            // 结构体/浮点/指针等：ABI 不安全，跳过（不调用 method_setImplementation，原方法不变）。
            XYBTLogAlways(@"[Shrink] skip unsafe-arg hook %@ %@ type=%s",
                          NSStringFromClass(cls), NSStringFromSelector(sel), argType);
            return;
        }
    } else {
        // 多参数方法本插件不 hook。
        XYBTLogAlways(@"[Shrink] skip multi-arg hook %@ %@ argc=%u",
                      NSStringFromClass(cls), NSStringFromSelector(sel), argCount);
        return;
    }

    if (replacement) {
        method_setImplementation(m, replacement);
        [self.hookedClasses addObject:NSStringFromClass(cls)];
        XYBTLogAlways(@"[Shrink] hooked %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
    }
}

- (IMP)origIMPForClass:(Class)cls selector:(SEL)sel {
    NSString *key = [NSString stringWithFormat:@"xybt_orig_%@_%@",
                     NSStringFromClass(cls), NSStringFromSelector(sel)];
    NSValue *v = objc_getAssociatedObject(cls, NSSelectorFromString(key));
    return v ? (IMP)[v pointerValue] : NULL;
}

#pragma mark - 重算最近通知顶部

- (void)scheduleRecalculate {
    // v1.0.0-5：hook 未实际安装（稳定性开关关闭）时，整个回缩模块不参与任何布局/动画，
    // 避免宿主 layoutSubviews 里的调用路径在未初始化状态下产生副作用。
    if (!self.installed) return;
    if (![XYBTConfig shrinkEnabled]) {
        // 关闭回缩：目标回到默认高度。
        self.targetAxis = [XYBTConfig heightAxis];
        return;
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastRecalcTime < kRecalcThrottle) return;
    self.lastRecalcTime = now;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self recalculateOnMain];
    });
}

- (void)coverSheetDidAppear:(BOOL)appeared {
    self.coverSheetVisible = appeared;
    if (appeared) {
        self.lastNotificationTime = [NSDate timeIntervalSinceReferenceDate];
    } else {
        // 锁屏消失（解锁）：延迟恢复，避免动画突兀。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRelaxDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.targetAxis = [XYBTConfig heightAxis];
        });
    }
}

- (void)recalculateOnMain {
    if (![XYBTConfig shrinkEnabled]) {
        self.targetAxis = [XYBTConfig heightAxis];
        return;
    }

    // 从 keyWindow 递归找通知列表视图，取最靠上的通知卡片顶部 y（相对窗口）。
    UIWindow *window = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { window = w; break; }
            }
            if (window) break;
        }
    }
    if (!window) {
        // 兜底：遍历所有 scene 的所有 window（不使用已废弃的 keyWindow）。
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w) { window = w; break; }
                }
                if (window) break;
            }
        }
    }
    if (!window) return;

    CGFloat nearestTop = CGFLOAT_MAX;
    BOOL found = [self findNearestNotificationTopInView:window
                                                 window:window
                                                topOut:&nearestTop];

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (found && nearestTop < CGFLOAT_MAX) {
        self.lastNotificationTime = now;
        // 映射：顶部越靠上（y 越小）→ 回缩越多（目标轴越小）。
        double defaultH = [XYBTConfig heightAxis];
        double shrinkH = [XYBTConfig shrinkHeightAxis];
        double target;
        if (nearestTop <= kShrinkFullTopY) {
            target = shrinkH;
        } else if (nearestTop >= kShrinkNoneTopY) {
            target = defaultH;
        } else {
            double t = (nearestTop - kShrinkFullTopY) / (kShrinkNoneTopY - kShrinkFullTopY);
            t = MAX(0.0, MIN(1.0, t));
            target = shrinkH + (defaultH - shrinkH) * t;
        }
        self.targetAxis = target;
        [self startDisplayLink];
    } else {
        // 没找到通知：若距上次通知超过 relax 延迟，恢复默认。
        if (now - self.lastNotificationTime > kRelaxDelay) {
            self.targetAxis = [XYBTConfig heightAxis];
        }
    }
}

// 递归遍历视图树，识别“通知卡片”并返回其相对 window 的最小顶部 y。
// 识别策略（不依赖私有数据模型）：
//  - 类名含 Notification / Platter / LongLook / ShortLook / Banner 的视图；
//  - 或其直接子视图中存在类名含 Notification 的容器；
//  - 取这些视图在 window 坐标系下的 minY。
- (BOOL)findNearestNotificationTopInView:(UIView *)view
                                   window:(UIWindow *)window
                                   topOut:(CGFloat *)outTop {
    if (!view) return NO;
    BOOL found = NO;
    NSString *clsName = NSStringFromClass(view.class) ?: @"";
    BOOL isNotifView =
        [clsName containsString:@"Notification"] ||
        [clsName containsString:@"Platter"] ||
        [clsName containsString:@"LongLook"] ||
        [clsName containsString:@"ShortLook"] ||
        [clsName containsString:@"NotificationBanner"];

    // 排除明显不是卡片的容器（列表本身、控制器根视图）。
    BOOL isContainer =
        [clsName containsString:@"ListView"] ||
        [clsName containsString:@"ListViewController"] ||
        [clsName containsString:@"CoverSheet"];

    if (isNotifView && !isContainer && view.bounds.size.width > 120 && view.bounds.size.height > 40) {
        CGRect rectInWindow = [view convertRect:view.bounds toView:window];
        CGFloat top = CGRectGetMinY(rectInWindow);
        if (top >= 0 && top < *outTop) {
            *outTop = top;
            found = YES;
        }
    }

    for (UIView *sub in view.subviews) {
        if ([self findNearestNotificationTopInView:sub window:window topOut:outTop]) {
            found = YES;
        }
    }
    return found;
}

#pragma mark - CADisplayLink 插值动画

- (void)startDisplayLink {
    if (!self.displayLink) {
        self.displayLink = [CADisplayLink displayLinkWithTarget:self
                                                      selector:@selector(tick:)];
        [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    self.displayLink.paused = NO;
}

- (void)tick:(CADisplayLink *)link {
    // 指数逼近目标轴。
    double diff = self.targetAxis - self.animatedAxis;
    if (fabs(diff) < 0.5) {
        self.animatedAxis = self.targetAxis;
        [[XYBTClockController shared] setDynamicHeightAxis:self.animatedAxis];
        // 到达目标后暂停 displayLink，省电（下次 scheduleRecalculate 再唤醒）。
        link.paused = YES;
        return;
    }
    self.animatedAxis += diff * kAnimationLerp;
    [[XYBTClockController shared] setDynamicHeightAxis:self.animatedAxis];
}

@end
