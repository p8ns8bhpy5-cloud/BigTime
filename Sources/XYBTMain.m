//
//  XYBTMain.m
//  刘海大字时钟（com.xiaoyu.bigtime）主入口与时钟标签 hook。
//
//  目标：iOS 17.0 / iPhone13 / NathanLR + ElleKit，仅注入 com.apple.springboard。
//  纯 runtime：全部 method_setImplementation，不链接 CydiaSubstrate、不引用 MSHookMessageEx。
//
//  安装策略（参考 BigTime 逆向 + skill 安全 hook 模板）：
//   - constructor 里只做单例锁 + 日志 + 配置监听 + 字体就位；
//   - 延迟到 SpringBoard 启动后主线程安装 hook（此时私有类已存在），并做 crashguard；
//   - 每个 hook 独立 orig IMP 指针，先放行原 IMP 再做自己的事，绝不阻断系统行为；
//   - 私有类/选择子全部动态解析 + @try，找不到就跳过并落日志，不崩溃。
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/file.h>
#import <sys/stat.h>

#import "XYBTConfig.h"
#import "XYBTLog.h"
#import "XYBTFontEngine.h"
#import "XYBTClockController.h"
#import "XYBTNotificationShrink.h"

#pragma mark - 单例锁（双目录都被扫描时只装配一个实例）

static int g_lockFd = -1;
static void XYBTAcquireSingletonLock(void) {
    const char *paths[] = {
        "/var/mobile/Library/BigTime.lock",
        "/tmp/BigTime.lock",
    };
    for (size_t i = 0; i < sizeof(paths)/sizeof(paths[0]); i++) {
        int fd = open(paths[i], O_CREAT | O_RDWR, 0666);
        if (fd < 0) continue;
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
            g_lockFd = fd;
            chmod(paths[i], 0666);
            return;
        }
        close(fd);
    }
}

#pragma mark - 通用 orig 槽（按 类+selector 保存，replacement 按 self 实际类反查）

typedef struct {
    Class cls;
    SEL sel;
    IMP orig;
} XYBTOrigSlot;

static NSMutableArray<NSValue *> *g_origSlots = nil; // 存 XYBTOrigSlot 包装

static IMP XYBTFindOrig(Class cls, SEL sel) {
    if (!g_origSlots) return NULL;
    // 第一轮：精确匹配 self 的实际类（子类自己 override 的 orig 优先）。
    for (NSValue *v in g_origSlots) {
        XYBTOrigSlot *slot = (XYBTOrigSlot *)v.pointerValue;
        if (slot->sel == sel && slot->cls == cls) return slot->orig;
    }
    // 第二轮：沿继承链找最近的已 hook 父类。
    for (NSValue *v in g_origSlots) {
        XYBTOrigSlot *slot = (XYBTOrigSlot *)v.pointerValue;
        if (slot->sel == sel && [cls isSubclassOfClass:slot->cls]) return slot->orig;
    }
    return NULL;
}

// 为某个类的某个实例方法安装 replacement，并登记独立 orig 槽。
// 仅当该类“自己实现”了该 selector（而非继承自父类）时才安装，避免对继承方法
// 重复 method_setImplementation 导致 orig 链指向 replacement 自身而递归。
static BOOL XYBTClassOwnsMethod(Class cls, SEL sel) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL owns = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) { owns = YES; break; }
    }
    free(methods);
    return owns;
}

static void XYBTHookMethodForClass(Class cls, SEL sel, IMP replacement) {
    if (!cls || !sel) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        XYBTLogAlways(@"[Hook] missing %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        return;
    }
    // 子类未自己实现时，基类 hook 已通过继承覆盖，跳过以免污染共享 Method。
    if (!XYBTClassOwnsMethod(cls, sel)) {
        XYBTLog(@"[Hook] skip inherited %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        return;
    }
    IMP orig = method_getImplementation(m);
    if (!g_origSlots) g_origSlots = [NSMutableArray array];
    XYBTOrigSlot *slot = calloc(1, sizeof(XYBTOrigSlot));
    slot->cls = cls;
    slot->sel = sel;
    slot->orig = orig;
    [g_origSlots addObject:[NSValue valueWithPointer:slot]];
    method_setImplementation(m, replacement);
    XYBTLogAlways(@"[Hook] installed %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
}

#pragma mark - UILabel 文本/字体 hook（含 _UIAnimatingLabel 等可能 override 的子类）

static void XYBTLabelSetText(UILabel *self, SEL _cmd, NSString *text) {
    IMP orig = XYBTFindOrig(object_getClass(self), _cmd);
    if (orig) ((void (*)(id, SEL, NSString *))orig)(self, _cmd, text);
    @try {
        if ([XYBTConfig enabled] && ![[XYBTClockController shared] isApplyingLabel:self]) {
            // 文本设置后尝试挂接（内部会判断是否为时间文本）。
            [[XYBTClockController shared] attachLabel:self host:nil];
        }
    } @catch (NSException *e) {
        XYBTLog(@"[Hook] setText exception: %@", e.reason);
    }
}

static void XYBTLabelSetAttributedText(UILabel *self, SEL _cmd, NSAttributedString *text) {
    IMP orig = XYBTFindOrig(object_getClass(self), _cmd);
    if (orig) ((void (*)(id, SEL, NSAttributedString *))orig)(self, _cmd, text);
    @try {
        if ([XYBTConfig enabled] && ![[XYBTClockController shared] isApplyingLabel:self]) {
            [[XYBTClockController shared] attachLabel:self host:nil];
        }
    } @catch (NSException *e) {
        XYBTLog(@"[Hook] setAttributedText exception: %@", e.reason);
    }
}

static void XYBTLabelSetFont(UILabel *self, SEL _cmd, UIFont *font) {
    IMP orig = XYBTFindOrig(object_getClass(self), _cmd);
    if (orig) ((void (*)(id, SEL, UIFont *))orig)(self, _cmd, font);
    @try {
        // 插件自己 applyToLabel 里的 label.font= 会递归进这里，必须跳过，否则无限递归。
        if ([XYBTConfig enabled] && ![[XYBTClockController shared] isApplyingLabel:self]) {
            // 记录原始字体并尝试应用变体；attachLabel 内部幂等。
            [[XYBTClockController shared] attachLabel:self host:nil];
        }
    } @catch (NSException *e) {
        XYBTLog(@"[Hook] setFont exception: %@", e.reason);
    }
}

#pragma mark - 宿主视图 hook：didMoveToWindow / layoutSubviews 遍历子视图找时钟标签

// 对宿主类的这两个方法，先放行原 IMP，再遍历子视图挂接 UILabel。
// rootHost 始终是被 hook 的顶层时钟宿主（CSProminentTimeView 等），一路透传，
// 这样深层 label 也能按“纯时钟宿主子树”放宽识别（小时/分钟分离的情况）。
static void XYBTAttachLabelsInViewWithRoot(UIView *view, UIView *rootHost) {
    if (!view) return;
    @try {
        for (UIView *sub in view.subviews) {
            if ([sub isKindOfClass:[UILabel class]]) {
                [[XYBTClockController shared] attachLabel:(UILabel *)sub host:rootHost];
            } else {
                XYBTAttachLabelsInViewWithRoot(sub, rootHost);
            }
        }
    } @catch (__unused NSException *e) {}
}

static void XYBTAttachLabelsInView(UIView *view) {
    XYBTAttachLabelsInViewWithRoot(view, view);
}

// 每个宿主类独立的 orig IMP 指针已统一到上方 XYBTOrigSlot 机制。

static void XYBTHostDidMoveToWindow(UIView *self, SEL _cmd) {
    IMP orig = XYBTFindOrig(object_getClass(self), _cmd);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    @try {
        if ([XYBTConfig enabled] && self.window) {
            XYBTAttachLabelsInView(self);
        }
    } @catch (__unused NSException *e) {}
}

static void XYBTHostLayoutSubviews(UIView *self, SEL _cmd) {
    IMP orig = XYBTFindOrig(object_getClass(self), _cmd);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    @try {
        if ([XYBTConfig enabled]) {
            XYBTAttachLabelsInView(self);
            // 布局变化也可能是通知上滑导致，触发回缩重算（内部有节流）。
            [[XYBTNotificationShrink shared] scheduleRecalculate];
        }
    } @catch (__unused NSException *e) {}
}

// 为某个类的某个 selector 安装宿主 hook，统一走 XYBTHookMethodForClass（登记独立 orig 槽）。

#pragma mark - 安装

static void XYBTInstallHooks(void) {
    @autoreleasepool {
        // 1) UILabel 文本/字体（全局，仅在识别为时间文本时才改）。
        //    v1.0.0-5：只 hook UILabel 基类（C 函数 IMP，参考插件同款，最稳）。
        //    不再单独 hook _UIAnimatingLabel 的 setFont: —— 它是系统私有动画 label，
        //    单独替换其 override 的 setFont: 在 arm64e 上有额外风险；大时钟即使不 hook
        //    它的 setFont，也会由下方宿主 layoutSubviews 遍历 + UILabel setText hook 覆盖。
        Class labelCls = [UILabel class];
        XYBTHookMethodForClass(labelCls, @selector(setText:), (IMP)XYBTLabelSetText);
        XYBTHookMethodForClass(labelCls, @selector(setAttributedText:), (IMP)XYBTLabelSetAttributedText);
        XYBTHookMethodForClass(labelCls, @selector(setFont:), (IMP)XYBTLabelSetFont);
        XYBTLogAlways(@"[Hook] label setText/setAttributedText/setFont installed (UILabel base)");

        // 2) 锁屏大时钟宿主（iOS17 现代类 + 旧版类）。
        //    v1.0.0-5：不再把 _UIAnimatingLabel 本身列为宿主——它是系统私有动画 label，
        //    其 layoutSubviews 处于数字滚动动画状态机中，hook 它收益为零（label 无容器子视图）
        //    却有额外崩溃风险。大时钟由真正的容器宿主 CSProminentTimeView 等遍历挂接，
        //    并由 UILabel setText/setFont 全局 hook 兜底。
        NSArray<NSString *> *hostClasses = @[
            @"CSProminentTimeView",
            @"CSProminentDisplayView",
            @"SBFLockScreenDateView",
            @"SBFLockScreenDateSubtitleDateView",
            @"CSProminentSubtitleDateView",
        ];
        for (NSString *name in hostClasses) {
            Class cls = NSClassFromString(name);
            if (!cls) { XYBTLog(@"[Hook] host class absent: %@", name); continue; }

            // _UIAnimatingLabel 本身是标签，上面已 hook 文本/字体；这里只 hook 视图生命周期用于遍历。
            XYBTHookMethodForClass(cls, @selector(didMoveToWindow), (IMP)XYBTHostDidMoveToWindow);
            XYBTHookMethodForClass(cls, @selector(layoutSubviews), (IMP)XYBTHostLayoutSubviews);
        }

        // 3) 通知回缩状态机（内部 hook 通知列表/锁屏控制器）。
        [[XYBTNotificationShrink shared] install];

        // 4) 配置变更后刷新所有已挂接标签（Darwin 通知已在 Config 注册，这里额外监听
        //    一个主线程本地通知，确保 UI 刷新在主线程）。
        [[NSNotificationCenter defaultCenter] addObserverForName:XYBTPreferencesChangedNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            (void)note;
            // 配置可能改了高度轴：重置动态轴并刷新。
            [[XYBTClockController shared] resetDynamicHeightAxis];
            [[XYBTNotificationShrink shared] scheduleRecalculate];
        }];
    }
}

#pragma mark - 崩溃循环熔断（防止无限 respring）

// 记录每次 SpringBoard 加载本 dylib 的时间戳。若 60 秒内加载 >=3 次，
// 判定为“崩溃→重启→再加载”的循环，本次直接不安装任何 hook，让系统能稳定进入桌面，
// 用户可在设置/Filza 中卸载或查看日志。熔断后清空计数，给后续启动干净窗口。
static BOOL XYBTShouldCircuitBreak(void) {
    const char *path = "/var/mobile/Library/BigTime.launchlog";
    NSString *pathStr = [NSString stringWithUTF8String:path];
    NSMutableArray<NSNumber *> *recent = [NSMutableArray array];

    NSString *content = [NSString stringWithContentsOfFile:pathStr
                                                  encoding:NSUTF8StringEncoding error:nil];
    if (content.length) {
        double now0 = [NSDate timeIntervalSinceReferenceDate];
        for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
            double t = line.doubleValue;
            if (t > 0 && now0 - t <= 60.0) [recent addObject:@(t)];
        }
    }

    double now = [NSDate timeIntervalSinceReferenceDate];
    [recent addObject:@(now)];

    // 写回最近 10 条，避免文件无限增长。
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSInteger start = MAX(0, (NSInteger)recent.count - 10);
    for (NSInteger i = start; i < (NSInteger)recent.count; i++) {
        [lines addObject:[NSString stringWithFormat:@"%.3f", recent[i].doubleValue]];
    }
    NSString *out = [lines componentsJoinedByString:@"\n"];
    [out writeToFile:pathStr atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(path, 0666);

    if (recent.count >= 3) {
        // 熔断：清空计数，本次不装 hook。
        [@"" writeToFile:pathStr atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return YES;
    }
    return NO;
}

#pragma mark - constructor

__attribute__((constructor))
static void XYBTMain(void) {
    XYBTAcquireSingletonLock();
    XYBTLogInit();
    XYBTLogAlways(@"===== BigTime 刘海大字时钟 loaded (com.xiaoyu.bigtime) =====");

    // 崩溃循环熔断：若短时间内反复加载，本次完全不干预，保证能进系统。
    if (XYBTShouldCircuitBreak()) {
        XYBTLogAlways(@"[Safety] 检测到短时间内多次加载（疑似崩溃循环），本次已熔断：不安装任何 hook。"
                      @"如反复出现，请在 Filza 删除 /var/jb/Library/MobileSubstrate/DynamicLibraries/BigTime.dylib 后重启。");
        return;
    }

    @try {
        [XYBTConfig startObserving];
        [[XYBTFontEngine shared] ensureBuiltinFontInstalled];
    } @catch (NSException *e) {
        XYBTLogAlways(@"[Main] init exception: %@", e.reason);
    }

    // 延迟到 SpringBoard 启动后安装 hook，确保私有类已注册。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            XYBTInstallHooks();
            // 安装后立即遍历一次当前锁屏，挂接已存在的时钟标签。
            dispatch_async(dispatch_get_main_queue(), ^{
                UIWindow *keyWindow = nil;
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if ([scene isKindOfClass:[UIWindowScene class]]) {
                        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                            if (w.isKeyWindow) { keyWindow = w; break; }
                        }
                        if (keyWindow) break;
                    }
                }
                if (!keyWindow) {
                    // 兜底：遍历所有 scene 的所有 window（不使用已废弃的 keyWindow）。
                    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                        if ([scene isKindOfClass:[UIWindowScene class]]) {
                            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                                if (w) { keyWindow = w; break; }
                            }
                            if (keyWindow) break;
                        }
                    }
                }
                if (keyWindow) XYBTAttachLabelsInView(keyWindow);
            });
        } @catch (NSException *e) {
            XYBTLogAlways(@"[Main] install hooks exception: %@", e.reason);
        }
    });
}
