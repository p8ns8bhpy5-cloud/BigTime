//
//  BigTime.xm
//  锁屏大时间拉长（仿 iOS26）
//
//  稳定架构（与用户真机验证过的 LockTime 同一套，逐点对齐）：
//    1) 不替换系统 _UIAnimatingLabel 的字体（数字滚动动画 label，强改字体会崩）；
//    2) 隐藏原生大时钟容器 CSProminentTimeView + CoverSheet 窗口内的原生时间 label；
//    3) 在共同父容器 CSProminentDisplayView 上自建全屏容器 + 单个大 UILabel，
//       用 axs66 可变字体 HGHT/wdth/wght 轴渲染，跟随父容器继承锁屏抬起/上滑 transform；
//    4) GCD 定时器 0.12s 主线程高频重放（对抗系统重置 frame/隐藏），分钟变化才刷新文本；
//    5) 锁屏 appear/disappear 通知 + SBDashBoardViewController/SBFLockScreenController hook 双驱动；
//    6) 纯 runtime（Logos internal generator），不链接 CydiaSubstrate，不依赖 MSHookMessageEx。
//

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <dlfcn.h>
#import <errno.h>

#import "BTConfig.h"
#import "BTFontEngine.h"
#import "BTLog.h"
#import "BTTimeFormat.h"

#pragma mark - 全局状态

static UIView      *gContainer = nil;
static UILabel     *gTimeLabel = nil;
static UIView      *gAnchorView = nil;
static dispatch_source_t gTimer = nil;
static BOOL gLockVisible = NO;
static NSInteger gLastMinute = -1;
static NSInteger gTick = 0;
static CGFloat gCachedNativeTopY = -1;
static CGFloat gCachedNativeSize = 84;
static BOOL gTimeRestoring = NO;

static const void *kBTTimeHiddenKey = &kBTTimeHiddenKey;

#pragma mark - 文本/窗口/父链工具（对齐 LockTime）

static NSString *BTLabelText(UILabel *lab) {
    if (lab.text.length) return lab.text;
    return lab.attributedText.string;
}

// 匹配锁屏大时间：HH:mm / h:mm，冒号前 1-2 位数字
static BOOL BTMatchesTimeText(NSString *s) {
    if (s.length < 3 || s.length > 6) return NO;
    NSRange r = [s rangeOfString:@":"];
    if (r.location == NSNotFound || r.location < 1 || r.location > 2) return NO;
    NSString *head = [s substringToIndex:r.location];
    NSString *tail = [s substringFromIndex:r.location + 1];
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    if (head.length < 1 || head.length > 2) return NO;
    if ([[head stringByTrimmingCharactersInSet:digits] length] != 0) return NO;
    if (tail.length < 2) return NO;
    if ([[tail substringToIndex:2] rangeOfCharacterFromSet:digits].location == NSNotFound) return NO;
    return YES;
}

static NSMutableSet *BTCollectWindows(void) {
    NSMutableSet *windows = [NSMutableSet set];
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc respondsToSelector:@selector(windows)]) {
            for (UIWindow *w in [(id)sc windows]) [windows addObject:w];
        }
    }
    return windows;
}

static UIWindow *BTBestDisplayWindow(void) {
    UIWindow *best = nil;
    for (UIWindow *w in BTCollectWindows()) {
        if (w.isHidden) continue;
        if (!best || w.bounds.size.height > best.bounds.size.height) best = w;
    }
    return best;
}

static BOOL BTIsStatusBarOrSwitcher(UIView *v) {
    NSString *cls = NSStringFromClass([v class]);
    if ([cls containsString:@"StatusBar"]) return YES;
    UIWindow *win = v.window;
    if (win && [NSStringFromClass([win class]) containsString:@"Switcher"]) return YES;
    return NO;
}

static UIView *BTFullscreenAncestor(UIView *label) {
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    UIView *node = label;
    while (node.superview) {
        node = node.superview;
        if (node.bounds.size.height >= screenH * 0.75) return node;
    }
    return label.superview;
}

static UIView *BTVisibleAnchor(UIView *anchor) {
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    UIView *node = anchor;
    while (node) {
        if (!node.isHidden && node.bounds.size.height >= screenH * 0.50) return node;
        node = node.superview;
    }
    return anchor;
}

static NSArray<UIView *> *BTSuperviewChain(UIView *label) {
    NSMutableArray *chain = [NSMutableArray array];
    UIView *node = label.superview;
    while (node) { [chain addObject:node]; node = node.superview; }
    return chain;
}

static UIView *BTCommonAncestorOfChains(NSArray<NSArray<UIView *> *> *chains) {
    if (chains.count == 0) return nil;
    if (chains.count == 1) return chains[0].firstObject;
    NSUInteger minLen = NSNotFound;
    for (NSArray *c in chains) minLen = MIN(minLen, c.count);
    UIView *common = nil;
    for (NSUInteger i = 0; i < minLen; i++) {
        UIView *ref = chains[0][i];
        BOOL same = YES;
        for (NSArray *c in chains) { if (c[i] != ref) { same = NO; break; } }
        if (!same) break;
        common = ref;
    }
    return common;
}

// 找原生大时钟 label（字号 >=50，排除状态栏 17pt），并缓存其在锚点坐标系的位置/字号
static UILabel *BTFindNativeTimeLabel(UIView *root) {
    if (!root) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:[UILabel class]]) {
            UILabel *lab = (UILabel *)v;
            NSString *t = BTLabelText(lab);
            if (BTMatchesTimeText(t) && lab.font.pointSize >= 50) return lab;
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return nil;
}

// 锚点：优先 CSProminentDisplayView（iOS17 共同父容器，继承锁屏 transform），
// 其次多条时间 label 父链的最近共同祖先，再次全屏祖先，最后最佳 window。
static UIView *BTFindAnchor(void) {
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;

    // 1) 直接按类名找 CSProminentDisplayView / CSProminentTimeView
    for (NSString *clsName in @[@"CSProminentDisplayView", @"CSProminentTimeView"]) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        for (UIWindow *win in BTCollectWindows()) {
            NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
            while (stack.count) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:cls] && v.bounds.size.height > 0) {
                    return BTVisibleAnchor(v);
                }
                for (UIView *sub in v.subviews) [stack addObject:sub];
            }
        }
    }

    // 2) 收集所有大时间 label 父链，取最近共同祖先
    NSMutableArray<NSArray<UIView *> *> *chains = [NSMutableArray array];
    UILabel *firstLabel = nil;
    for (UIWindow *win in BTCollectWindows()) {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *lab = (UILabel *)v;
                if (BTMatchesTimeText(BTLabelText(lab)) && lab.font.pointSize >= 50) {
                    [chains addObject:BTSuperviewChain(lab)];
                    if (!firstLabel) firstLabel = lab;
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
    UIView *common = BTCommonAncestorOfChains(chains);
    if (common && common.bounds.size.height >= screenH * 0.50) return BTVisibleAnchor(common);
    if (firstLabel) return BTVisibleAnchor(BTFullscreenAncestor(firstLabel));

    // 3) 兜底
    return BTBestDisplayWindow();
}

#pragma mark - 颜色

static UIColor *BTColorFromHex(NSString *hex) {
    NSString *h = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (h.length == 0) h = @"FFFFFF";
    if ([h hasPrefix:@"#"]) h = [h substringFromIndex:1];
    if (h.length == 3) {
        unichar r = [h characterAtIndex:0], g = [h characterAtIndex:1], b = [h characterAtIndex:2];
        h = [NSString stringWithFormat:@"%C%c%c%c%c%c", r, r, g, g, b, b];
    }
    unsigned int rgb = 0;
    [[NSScanner scannerWithString:h] scanHexInt:&rgb];
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1.0];
}

#pragma mark - 容器 / label

static void BTCacheNativeMetrics(UIView *anchor) {
    if (!anchor) return;
    for (UIWindow *win in BTCollectWindows()) {
        UILabel *native = BTFindNativeTimeLabel(win);
        if (native) {
            CGRect inAnchor = [anchor convertRect:native.bounds fromView:native];
            if (inAnchor.size.height > 0) {
                gCachedNativeTopY = inAnchor.origin.y;
                gCachedNativeSize = native.font.pointSize;
                BTLogAlways(@"[BT] 原生大时钟 frame-in-anchor=%@ size=%.1f",
                            NSStringFromCGRect(inAnchor), gCachedNativeSize);
            }
            break;
        }
    }
}

static void BTEnsureContainer(void) {
    if (gContainer) return;
    UIView *anchor = BTFindAnchor();
    if (!anchor) { BTLogAlways(@"[BT] ERR 找不到挂载锚点"); return; }
    gAnchorView = anchor;
    BTCacheNativeMetrics(anchor);

    gContainer = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    gContainer.backgroundColor = [UIColor clearColor];
    gContainer.userInteractionEnabled = NO;
    gContainer.clipsToBounds = NO;
    gContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [anchor addSubview:gContainer];

    gTimeLabel = [[UILabel alloc] init];
    gTimeLabel.backgroundColor = [UIColor clearColor];
    gTimeLabel.textAlignment = NSTextAlignmentCenter;
    gTimeLabel.adjustsFontSizeToFitWidth = NO;
    gTimeLabel.clipsToBounds = NO;
    [gContainer addSubview:gTimeLabel];

    BTLogAlways(@"[BT] OK 容器挂载 anchor=%@ bounds=%@",
                NSStringFromClass(anchor.class), NSStringFromCGRect(anchor.bounds));
}

static void BTRelinkIfNeeded(void) {
    if (!gContainer) return;
    if (gContainer.window) return;
    UIView *anchor = BTFindAnchor();
    if (!anchor) return;
    gAnchorView = anchor;
    gContainer.frame = [UIScreen mainScreen].bounds;
    gContainer.clipsToBounds = NO;
    [anchor addSubview:gContainer];
    BTLogAlways(@"[BT] RELINK anchor=%@", NSStringFromClass(anchor.class));
}

// 应用样式（必须主线程）
static void BTApplyStyles(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ BTApplyStyles(); });
        return;
    }
    if (![BTConfig enabled]) {
        gContainer.hidden = YES;
        return;
    }

    [[BTFontEngine shared] registerAllFonts];
    BTEnsureContainer();
    BTRelinkIfNeeded();
    if (!gContainer) return;

    gContainer.hidden = NO;
    [gContainer.superview bringSubviewToFront:gContainer];

    CGFloat screenW = [UIScreen mainScreen].bounds.size.width;

    CGFloat size = [BTConfig fontSize];
    if (gCachedNativeSize > 0 && fabs(size - 84.0) < 0.1) size = gCachedNativeSize;

    double hAxis = [BTConfig heightAxis];
    double wAxis = [BTConfig widthAxis];
    double wgtAxis = [BTConfig weightAxis];

    UIFont *font = [[BTFontEngine shared] fontForFile:[BTConfig fontFile]
                                                 size:size
                                           heightAxis:hAxis
                                            widthAxis:wAxis
                                           weightAxis:wgtAxis];
    gTimeLabel.font = font;
    gTimeLabel.textColor = BTColorFromHex([BTConfig colorHex]);

    CGFloat centerX = screenW * [BTConfig centerX];
    CGFloat topY = [BTConfig topY];
    if (gCachedNativeTopY >= 0 && fabs(topY - 118.0) < 0.1) topY = gCachedNativeTopY;

    CGFloat heightScale = hAxis / 100.0;
    CGFloat labelH = size * 1.5 * heightScale;
    gTimeLabel.frame = CGRectMake(0, topY, screenW, labelH);
    gTimeLabel.center = CGPointMake(centerX, topY + labelH / 2.0);

    BTLog(@"[BT] apply size=%.1f h=%.0f w=%.0f wgt=%.0f topY=%.1f font=%@",
          size, hAxis, wAxis, wgtAxis, topY, font.fontName);
}

static void BTRefreshText(void) {
    if (!gTimeLabel) return;
    gTimeLabel.text = BTTimeString();
}

#pragma mark - 隐藏原生时间（仅 CoverSheet 窗口，关联对象标记，防误隐藏桌面/弹窗）

static void BTHideNativeTime(void) {
    if (![BTConfig enabled]) return;
    for (UIWindow *win in BTCollectWindows()) {
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (v == gContainer || v == gTimeLabel) continue;
            if (BTIsStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            if (![v isKindOfClass:[UILabel class]]) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            UILabel *lab = (UILabel *)v;
            NSString *text = BTLabelText(lab);
            UIWindow *labWin = lab.window;
            CGPoint originInWindow = labWin ? [lab convertPoint:CGPointZero toView:labWin] : lab.frame.origin;
            BOOL inStatusBar = (originInWindow.y < 50);
            if (!inStatusBar && BTMatchesTimeText(text) && lab.font.pointSize >= 50) {
                if (!lab.isHidden) {
                    objc_setAssociatedObject(lab, kBTTimeHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    lab.hidden = YES;
                    BTLogAlways(@"[BT] HIDE native label text=%@ cls=%@", text, NSStringFromClass(lab.class));
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 恢复原生时间（关闭总开关时）
static void BTRestoreNativeTime(void) {
    for (UIWindow *win in BTCollectWindows()) {
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *lab = (UILabel *)v;
                if (objc_getAssociatedObject(lab, kBTTimeHiddenKey)) {
                    objc_setAssociatedObject(lab, kBTTimeHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    lab.hidden = NO;
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

#pragma mark - 定时器（0.12s 高频重放，对抗系统重置）

static void BTStartTimer(void) {
    if (gTimer || !gLockVisible) return;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                              120 * NSEC_PER_MSEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(gTimer, ^{
        if (!gLockVisible) return;
        gTick++;
        // 每 tick 轻量重挂/置顶，防止系统布局把容器挤掉
        BTRelinkIfNeeded();
        if (gContainer && !gContainer.hidden) {
            [gContainer.superview bringSubviewToFront:gContainer];
        }
        // 每 ~0.5s 隐藏一次原生时间（系统可能在分钟跳动/布局时恢复显示）
        if (gTick % 4 == 0) BTHideNativeTime();
        NSInteger minute = [[NSCalendar currentCalendar] component:NSCalendarUnitMinute fromDate:[NSDate date]];
        if (minute != gLastMinute) {
            gLastMinute = minute;
            BTRefreshText();
            BTHideNativeTime();
        }
    });
    dispatch_resume(gTimer);
}

static void BTStopTimer(void) {
    if (gTimer) {
        dispatch_source_cancel(gTimer);
        gTimer = nil;
    }
}

#pragma mark - 锁屏状态

static void BTLockDidAppear(NSString *source) {
    BOOL wasHidden = !gLockVisible;
    gLockVisible = YES;
    BTLogAlways(@"[BT] APPEAR source=%@%@", source, wasHidden ? @" (was hidden)" : @"");
    dispatch_async(dispatch_get_main_queue(), ^{
        BTApplyStyles();
        BTRefreshText();
        BTHideNativeTime();
        BTStartTimer();
    });
}

static void BTLockDidDisappear(NSString *source) {
    gLockVisible = NO;
    BTLogAlways(@"[BT] DISAPPEAR source=%@", source);
    dispatch_async(dispatch_get_main_queue(), ^{
        BTStopTimer();
        if (gContainer) gContainer.hidden = YES;
    });
}

#pragma mark - 偏好变更

static void BTPrefsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                            const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    BTLogAlways(@"[BT] 偏好变更，实时刷新");
    dispatch_async(dispatch_get_main_queue(), ^{
        [[BTConfig shared] reload];
        if ([BTConfig enabled]) {
            BTApplyStyles();
            BTRefreshText();
            BTHideNativeTime();
        } else {
            if (gContainer) gContainer.hidden = YES;
            BTRestoreNativeTime();
        }
    });
}

#pragma mark - 单例锁

// 返回本 dylib 实际被 dyld 加载的路径（用于真机确认注入的是哪个目录的副本）
static NSString *BTSelfImagePath(void) {
    Dl_info info;
    memset(&info, 0, sizeof(info));
    // 传入本函数自身地址，dladdr 会定位到包含它的镜像
    if (dladdr((void *)&BTSelfImagePath, &info) && info.dli_fname) {
        return [NSString stringWithUTF8String:info.dli_fname];
    }
    return @"(unknown)";
}

static int BTAcquireSingletonLock(void) {
    const char *lockPath = "/var/mobile/Library/BigTime.singleton.lock";
    int fd = open(lockPath, O_CREAT | O_RDWR, 0666);
    if (fd < 0) return -1;
    chmod(lockPath, 0666);
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    int savedErrno = errno;
    close(fd);
    if (savedErrno == EWOULDBLOCK) return -2;
    return -1;
}

#pragma mark - Hook：隐藏原生大时钟容器（与 LockTime 同模式，防闪回）

%hook CSProminentTimeView
- (void)setHidden:(BOOL)hidden {
    if ([BTConfig enabled]) {
        %orig(YES);
    } else {
        if (!gTimeRestoring) {
            gTimeRestoring = YES;
            if ([(UIView *)self isHidden]) [(UIView *)self setHidden:NO];
            gTimeRestoring = NO;
        }
        %orig(hidden);
    }
}
- (void)layoutSubviews {
    %orig;
    if ([BTConfig enabled]) {
        [(UIView *)self setHidden:YES];
    } else if (!gTimeRestoring) {
        if ([(UIView *)self isHidden]) {
            gTimeRestoring = YES;
            [(UIView *)self setHidden:NO];
            gTimeRestoring = NO;
        }
    }
}
%end

// 锁屏控制器 appear/disappear（比通知更可靠，对齐 LockTime）
%hook SBDashBoardViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig(animated);
    BTLockDidAppear(@"hook:SBDashBoardViewController.viewDidAppear");
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig(animated);
    BTLockDidDisappear(@"hook:SBDashBoardViewController.viewDidDisappear");
}
%end

%hook SBFLockScreenController
- (void)viewDidAppear:(BOOL)animated {
    %orig(animated);
    BTLockDidAppear(@"hook:SBFLockScreenController.viewDidAppear");
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig(animated);
    BTLockDidDisappear(@"hook:SBFLockScreenController.viewDidDisappear");
}
%end

#pragma mark - 入口

%ctor {
    // 0) 独立铁证：不依赖任何自定义日志函数，直接用 Foundation 写一个 ctor 标记文件。
    //    只要 dylib 被 dyld 加载并执行 ctor，这个文件就一定会出现（除非沙盒完全禁止写 /var/mobile）。
    @autoreleasepool {
        @try {
            NSString *proc = [[NSProcessInfo processInfo] processName] ?: @"?";
            // 用 dladdr 取本 dylib 实际加载路径，确认注入器加载的是哪个目录的文件
            NSString *selfPath = BTSelfImagePath();
            NSString *mark = [NSString stringWithFormat:
                @"BigTime ctor fired\n"
                @"time=%@\nproc=%@ pid=%d\nselfPath=%@\n",
                [NSDate date], proc, getpid(), selfPath];
            // 追加写（多次注入/多次注销都保留）
            NSData *d = [mark dataUsingEncoding:NSUTF8StringEncoding];
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:@"/var/mobile/BigTime.ctor"];
            if (fh) { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; }
            else { [d writeToFile:@"/var/mobile/BigTime.ctor" atomically:YES]; }
            chmod("/var/mobile/BigTime.ctor", 0666);
        } @catch (__unused NSException *e) {}
    }

    // 1) 最先初始化日志并写“进程已加载”铁证（在抢锁之前，确保只要 dylib 被注入就有记录）
    BTLogInit();
    NSString *procName = [[NSProcessInfo processInfo] processName] ?: @"?";
    BTLogAlways(@"[CTOR] BigTime dylib 已注入进程: %@ (pid=%d)", procName, getpid());

    // 2) 单例锁（双目录重复注入时只保留一个实例）
    int lockState = BTAcquireSingletonLock();
    if (lockState == -2) {
        BTLogAlways(@"[CTOR] 另一镜像实例已持锁，本实例退出（重复注入，正常）");
        return;
    }
    BTLogAlways(@"[CTOR] 单例锁状态=%d（>=0 表示本实例装配）", lockState);
    BTLogAlways(@"===== BigTime loaded (com.xiaoyu.bigtime) =====");

    @autoreleasepool {
        [BTConfig startObserving];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL, &BTPrefsChanged,
                                        (__bridge CFStringRef)BTPreferencesChangedNotification,
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        NSArray *appearNames = @[
            @"SBLockScreenViewDidAppearNotification",
            @"SBDashBoardViewPresentedNotification",
            @"SBFLockScreenPresentedNotification",
            @"SBLockScreenDidAppearNotification"
        ];
        NSArray *disappearNames = @[
            @"SBLockScreenViewDidDisappearNotification",
            @"SBDashBoardViewDismissedNotification",
            @"SBFLockScreenDismissedNotification",
            @"SBLockScreenDidDisappearNotification"
        ];
        for (NSString *n in appearNames) {
            [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil
                                                            queue:[NSOperationQueue mainQueue]
                                                       usingBlock:^(NSNotification *note) {
                BTLockDidAppear([NSString stringWithFormat:@"notify:%@", n]);
            }];
        }
        for (NSString *n in disappearNames) {
            [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil
                                                            queue:[NSOperationQueue mainQueue]
                                                       usingBlock:^(NSNotification *note) {
                BTLockDidDisappear([NSString stringWithFormat:@"notify:%@", n]);
            }];
        }

        for (NSNumber *d in @[@1.0, @2.5, @5.0, @9.0]) {
            NSString *src = [NSString stringWithFormat:@"boot-%.1fs", d.doubleValue];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                BTLockDidAppear(src);
            });
        }
    }
}
