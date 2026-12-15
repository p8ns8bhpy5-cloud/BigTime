//
//  BTConfig.m
//

#import "BTConfig.h"
#import <notify.h>

NSString *const BTPreferencesDomain = @"com.xiaoyu.bigtime";
NSString *const BTPreferencesPath = @"/var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist";
NSString *const BTPreferencesChangedNotification = @"com.xiaoyu.bigtime.prefschanged";

static NSDictionary *BTDefaults(void) {
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{
            @"Enabled": @YES,
            @"Height": @100.0,
            @"Width": @100.0,
            @"Weight": @400.0,
            @"FontSize": @84.0,
            @"CenterX": @0.5,
            @"TopY": @118.0,
            @"FontFile": @"",
            @"ColorHex": @"FFFFFF",
            @"ShrinkEnabled": @NO,
            @"ShrinkHeight": @100.0,
        };
    });
    return d;
}

static double BTClamp(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

@interface BTConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@end

@implementation BTConfig

+ (instancetype)shared {
    static BTConfig *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[BTConfig alloc] init];
        [inst reload];
    });
    return inst;
}

+ (void)startObserving {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL, BTPreferencesDarwinCallback,
                                        (__bridge CFStringRef)BTPreferencesChangedNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    });
}

static void BTPreferencesDarwinCallback(CFNotificationCenterRef center, void *observer,
                                        CFStringRef name, const void *object,
                                        CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[BTConfig shared] reload];
        // 通知主线程刷新 UI（由主 tweak 监听本地通知）
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:@"BTConfigDidChange" object:nil];
        });
    });
}

- (void)reload {
    NSMutableDictionary *merged = [BTDefaults() mutableCopy];
    @try {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:BTPreferencesPath];
        if ([disk isKindOfClass:[NSDictionary class]]) [merged addEntriesFromDictionary:disk];
    } @catch (__unused NSException *e) {}
    self.snapshot = [merged copy];
}

+ (NSDictionary *)snapshot { return [[self shared] snapshot]; }

+ (BOOL)enabled {
    id v = self.snapshot[@"Enabled"];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
}
+ (double)heightAxis {
    id v = self.snapshot[@"Height"];
    return BTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 100.0, 100, 500);
}
+ (double)widthAxis {
    id v = self.snapshot[@"Width"];
    return BTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 100.0, 60, 100);
}
+ (double)weightAxis {
    id v = self.snapshot[@"Weight"];
    return BTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 400.0, 1, 1000);
}
+ (double)fontSize {
    id v = self.snapshot[@"FontSize"];
    return BTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 84.0, 40, 160);
}
+ (double)centerX {
    id v = self.snapshot[@"CenterX"];
    return BTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0.5, 0.1, 0.9);
}
+ (double)topY {
    id v = self.snapshot[@"TopY"];
    return BTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 118.0, 0, 500);
}
+ (NSString *)fontFile {
    id v = self.snapshot[@"FontFile"];
    return [v isKindOfClass:[NSString class]] ? v : @"";
}
+ (NSString *)colorHex {
    id v = self.snapshot[@"ColorHex"];
    return [v isKindOfClass:[NSString class]] && [(NSString *)v length] ? v : @"FFFFFF";
}
+ (BOOL)shrinkEnabled {
    id v = self.snapshot[@"ShrinkEnabled"];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO;
}
+ (double)shrinkHeight {
    id v = self.snapshot[@"ShrinkHeight"];
    return BTClamp([v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 100.0, 100, 500);
}

@end
