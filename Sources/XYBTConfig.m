//
//  XYBTConfig.m
//

#import "XYBTConfig.h"
#import <objc/runtime.h>
#import <notify.h>

NSString *const XYBTPreferencesDomain = @"com.xiaoyu.bigtime";
NSString *const XYBTPreferencesPath = @"/var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist";
NSString *const XYBTPreferencesChangedNotification = @"com.xiaoyu.bigtime.prefschanged";
NSString *const XYBTFontsDir = @"/var/mobile/BigTime/Fonts";
NSString *const XYBTBuiltinFontName = @"axs66.otf";

NSString *const XYBTKeyEnabled = @"Enabled";
NSString *const XYBTKeyHeight = @"Height";
NSString *const XYBTKeyWidth = @"Width";
NSString *const XYBTKeyWeight = @"Weight";
NSString *const XYBTKeySizeScale = @"SizeScale";
NSString *const XYBTKeyShrinkEnabled = @"ShrinkEnabled";
NSString *const XYBTKeyShrinkHeight = @"ShrinkHeight";
NSString *const XYBTKeyFontFile = @"FontFile";
NSString *const XYBTKeyVerticalOffset = @"VerticalOffset";

// 业务默认值（与面板 Root.plist 的 default 保持一致；Tweak 不持久化，仅缺键回退）
static NSDictionary *XYBTDefaults(void) {
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{
            XYBTKeyEnabled: @YES,
            XYBTKeyHeight: @100.0,
            XYBTKeyWidth: @100.0,
            XYBTKeyWeight: @400.0,
            XYBTKeySizeScale: @1.0,
            XYBTKeyShrinkEnabled: @YES,
            XYBTKeyShrinkHeight: @100.0,
            XYBTKeyFontFile: @"",
            XYBTKeyVerticalOffset: @0.0,
        };
    });
    return d;
}

static double XYBTClamp(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

@interface XYBTConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@end

@implementation XYBTConfig

+ (NSDictionary *)snapshot {
    return [[self shared] snapshot];
}

+ (instancetype)shared {
    static XYBTConfig *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[XYBTConfig alloc] init];
        [inst reload];
    });
    return inst;
}

+ (void)startObserving {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Darwin 通知：面板写入后 post，SB 进程收到后在串行队列重读。
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        XYBTPreferencesDarwinCallback,
                                        (__bridge CFStringRef)XYBTPreferencesChangedNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    });
}

static void XYBTPreferencesDarwinCallback(CFNotificationCenterRef center,
                                          void *observer,
                                          CFStringRef name,
                                          const void *object,
                                          CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[XYBTConfig shared] reload];
    });
}

- (void)reload {
    NSMutableDictionary *merged = [XYBTDefaults() mutableCopy];
    @try {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:XYBTPreferencesPath];
        if ([disk isKindOfClass:[NSDictionary class]]) {
            [merged addEntriesFromDictionary:disk];
        }
    } @catch (__unused NSException *e) {
        // 文件损坏时保留默认值，不崩溃。
    }
    self.snapshot = [merged copy];
}

#pragma mark - 类型化读取（带夹紧）

+ (BOOL)enabled {
    id v = self.snapshot[XYBTKeyEnabled];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
}

+ (double)heightAxis {
    id v = self.snapshot[XYBTKeyHeight];
    return XYBTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 100.0, 100.0, 500.0);
}

+ (double)widthAxis {
    id v = self.snapshot[XYBTKeyWidth];
    // wdth 轴物理范围 60..100；>100 的“拉宽”由字体引擎用 scaleX 补偿（见 XYBTFontEngine）。
    return XYBTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 100.0, 60.0, 160.0);
}

+ (double)weightAxis {
    id v = self.snapshot[XYBTKeyWeight];
    return XYBTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 400.0, 1.0, 1000.0);
}

+ (double)sizeScale {
    id v = self.snapshot[XYBTKeySizeScale];
    return XYBTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 1.0, 0.7, 1.8);
}

+ (BOOL)shrinkEnabled {
    id v = self.snapshot[XYBTKeyShrinkEnabled];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
}

+ (double)shrinkHeightAxis {
    id v = self.snapshot[XYBTKeyShrinkHeight];
    return XYBTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 100.0, 100.0, 500.0);
}

+ (NSString *)fontFileName {
    id v = self.snapshot[XYBTKeyFontFile];
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) return v;
    return XYBTBuiltinFontName;
}

+ (double)verticalOffset {
    id v = self.snapshot[XYBTKeyVerticalOffset];
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0.0;
}

@end
