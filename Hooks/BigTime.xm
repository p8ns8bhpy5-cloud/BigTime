//
//  BigTime.xm
//  锁屏自定义时间 / 日期 / 星期
//  - hook 类 + 视图树遍历双保险隐藏系统时间、日期、星期
//  - 三个独立标签，独立位置 / 字号 / 颜色，跟随锁屏动作显隐与刷新
//  - 设置改动经 Darwin 通知主线程实时生效，无需 respring
//
//  目标环境：iOS 17.0，nathanlr（Serotonin rootless，ElleKit 注入），仅注入 SpringBoard。
//
//  强制使用 Logos internal generator：全部 %hook 走 method_setImplementation 纯
//  runtime 替换，不生成 MSHookMessageEx、不链接 CydiaSubstrate.framework，保证
//  NathanLR + ElleKit（进程内无独立 CydiaSubstrate）可直接加载。
%config(generator=internal);

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <math.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <errno.h>
// 不依赖 CydiaSubstrate：Makefile 设置 LOGOS_DEFAULT_GENERATOR=internal，
// Logos 用 method_setImplementation 纯 runtime 生成 hook（自带 register_hook），
// 不生成 MSHookMessageEx、不链接 CydiaSubstrate.framework。
#import <objc/message.h>
#import "clockformat.h"
#import "lunar.h"

// ===================== 常量 =====================
static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist";
static NSString *const kLogPath   = @"/var/mobile/BigTime.log";
static NSString *const kArtworkLogPath = @"/var/mobile/BigTime.artwork.log";
static NSString *const kFontsDir  = @"/var/mobile/BigTime/Fonts";
static NSString *const kPrefsChangedNotification = @"com.xiaoyu.bigtime.prefschanged";

// ===================== 日志 =====================
static void writeLog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
    if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
    else    { [data writeToFile:kLogPath atomically:YES]; }
}

// 封面放大诊断独立日志：不受面板“主日志末尾 40000 字节”限制，专门记录锁屏音乐/封面结构。
// 带简单轮转（超过 256KB 保留后 128KB），避免长期运行无限增长。
static void writeArtworkLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        unsigned long long sz = 0;
        if ([fm fileExistsAtPath:kArtworkLogPath]) {
            NSDictionary *attr = [fm attributesOfItemAtPath:kArtworkLogPath error:nil];
            sz = [attr fileSize];
        }
        if (sz > 256 * 1024) {
            NSData *all = [NSData dataWithContentsOfFile:kArtworkLogPath];
            NSUInteger keep = 128 * 1024;
            if (all.length > keep) {
                NSData *tail = [all subdataWithRange:NSMakeRange(all.length - keep, keep)];
                [tail writeToFile:kArtworkLogPath atomically:YES];
            }
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kArtworkLogPath];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
        else    { [data writeToFile:kArtworkLogPath atomically:YES]; }
    } @catch (__unused NSException *e) {}
}

// ===================== 偏好读取 =====================
static NSDictionary *loadPrefs(void) {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    return p ?: @{};
}

// 总开关：填 1 开启，0（或留空以外的非 1 值）关闭；缺省视为开启（兼容旧布尔 YES）
static BOOL prefEnabled(void) {
    id v = loadPrefs()[@"Enable"];
    if (v == nil) return YES;
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return [v integerValue] == 1;
}

static CGFloat readFloat(NSDictionary *prefs, NSString *key, CGFloat def) {
    id v = prefs[key];
    if (v == nil || [v isKindOfClass:[NSNull class]]) return def;
    return [v doubleValue];
}

static NSInteger readInt(NSDictionary *prefs, NSString *key, NSInteger def) {
    id v = prefs[key];
    if (v == nil || [v isKindOfClass:[NSNull class]]) return def;
    return [v integerValue];
}

// 原生时间恢复与日期/星期布局（refreshTexts 在定义之前调用，前置声明）
static void restoreNativeTime(void);          // 只恢复原生时间（时间1 关闭 / 总开关关闭）
static void restoreDateWeekNative(void);       // 只恢复原生日期与星期（日期星期关闭 / 总开关关闭）
static void layoutDateWeekViews(CGFloat containerW);

// 解析一段 “FFFFFF,100” 颜色文本（逗号前六位十六进制，# 可省略；逗号后透明度 0-100，可省略默认 100）。
// 兼容旧版独立 <Prefix>Alpha 键：文本内未带透明度时回退旧键，再回退 100。
static UIColor *parseHexColor(NSString *raw, NSDictionary *prefs, NSString *prefix) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) raw = @"FFFFFF";
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    CGFloat alphaPct = readFloat(prefs, [NSString stringWithFormat:@"%@Alpha", prefix], 100);
    NSString *hex = raw;
    NSRange comma = [raw rangeOfString:@","];
    if (comma.location != NSNotFound) {
        hex = [raw substringToIndex:comma.location];
        NSString *alphaPart = [raw substringFromIndex:comma.location + 1];
        alphaPart = [alphaPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (alphaPart.length) alphaPct = alphaPart.doubleValue;
    }
    hex = [[hex stringByReplacingOccurrencesOfString:@"#" withString:@""]
           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].uppercaseString;
    unsigned int v = 0;
    if (hex.length == 6 && [[NSScanner scannerWithString:hex] scanHexInt:&v]) {
        CGFloat r = ((v >> 16) & 0xFF) / 255.0;
        CGFloat g = ((v >> 8) & 0xFF) / 255.0;
        CGFloat b = (v & 0xFF) / 255.0;
        CGFloat a = MAX(0, MIN(1, alphaPct / 100.0));
        return [UIColor colorWithRed:r green:g blue:b alpha:a];
    }
    return [UIColor whiteColor];
}

static UIColor *readHexColor(NSDictionary *prefs, NSString *prefix) {
    NSString *raw = prefs[[NSString stringWithFormat:@"%@ColorHex", prefix]];
    return parseHexColor(raw, prefs, prefix);
}

// 解析一段 “X,Y” 位置文本（逗号分隔；X 为文本水平中心点，Y 为文本顶部；逗号后部分可省略）。
static void parseXY(NSString *raw, CGFloat defX, CGFloat defY, CGFloat *outX, CGFloat *outY) {
    *outX = defX;
    *outY = defY;
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return;
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange comma = [raw rangeOfString:@","];
    NSString *xPart = comma.location == NSNotFound ? raw : [raw substringToIndex:comma.location];
    NSString *yPart = comma.location == NSNotFound ? @"" : [raw substringFromIndex:comma.location + 1];
    xPart = [xPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    yPart = [yPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (xPart.length) *outX = xPart.doubleValue;
    if (yPart.length) *outY = yPart.doubleValue;
}

// 合并项 <Prefix>XY：格式 “X,Y”。兼容旧版独立 <Prefix>X / <Prefix>Y 键：合并项缺失/为空时逐键回退。
static void readXY(NSDictionary *prefs, NSString *prefix, CGFloat defX, CGFloat defY,
                   CGFloat *outX, CGFloat *outY) {
    NSString *raw = prefs[[NSString stringWithFormat:@"%@XY", prefix]];
    if ([raw isKindOfClass:[NSString class]] && raw.length) {
        parseXY(raw, defX, defY, outX, outY);
        return;
    }
    *outX = readFloat(prefs, [NSString stringWithFormat:@"%@X", prefix], defX);
    *outY = readFloat(prefs, [NSString stringWithFormat:@"%@Y", prefix], defY);
}

// 解析一段 “大小,粗细” 文本；maxWeight 为档位上限，越界回退 defWeight。
static void parseSizeWeight(NSString *raw, CGFloat defSize, NSInteger defWeight, NSInteger maxWeight,
                            CGFloat *outSize, NSInteger *outWeight) {
    *outSize = defSize;
    *outWeight = defWeight;
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return;
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange comma = [raw rangeOfString:@","];
    NSString *sPart = comma.location == NSNotFound ? raw : [raw substringToIndex:comma.location];
    NSString *wPart = comma.location == NSNotFound ? @"" : [raw substringFromIndex:comma.location + 1];
    sPart = [sPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    wPart = [wPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (sPart.length) *outSize = sPart.doubleValue;
    if (wPart.length) *outWeight = wPart.integerValue;
    if (*outWeight < 1 || *outWeight > maxWeight) *outWeight = defWeight;
}

// 合并项 <Prefix>SizeWeight：格式 “大小,粗细”（日期/星期/自定义 4 档）。
// 兼容旧版独立 <Prefix>Size / <Prefix>Weight 键；字重越界回退默认 4。
static void readSizeWeight(NSDictionary *prefs, NSString *prefix, CGFloat defSize, NSInteger defWeight,
                           CGFloat *outSize, NSInteger *outWeight) {
    NSString *raw = prefs[[NSString stringWithFormat:@"%@SizeWeight", prefix]];
    if ([raw isKindOfClass:[NSString class]] && raw.length) {
        parseSizeWeight(raw, defSize, defWeight, 4, outSize, outWeight);
        return;
    }
    *outSize = readFloat(prefs, [NSString stringWithFormat:@"%@Size", prefix], defSize);
    *outWeight = readInt(prefs, [NSString stringWithFormat:@"%@Weight", prefix], defWeight);
    if (*outWeight < 1 || *outWeight > 4) *outWeight = defWeight;
}

// ===================== 时间双段（时钟 / 分钟）读取 =====================
// 时间拆成时钟、分钟两个独立标签；面板同一键内用 “/” 分隔两段：前段时钟、后段分钟。
// 不含 “/” 的旧单段配置两段共用同一值，保证旧配置不丢。
static NSArray<NSString *> *splitPair(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return @[@"", @""];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange slash = [raw rangeOfString:@"/"];
    if (slash.location == NSNotFound) return @[raw, @""];   // 无斜杠：第二段留空（分钟段用默认值）
    NSString *a = [[raw substringToIndex:slash.location]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *b = [[raw substringFromIndex:slash.location + 1]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return @[a, b];
}

// ===================== 自定义字体注册与解析 =====================
// 日期 / 星期 / 自定义标签字重档位（数字输入 1-4，默认 4）：1 细体 2 常规 3 中等 4 粗体
static CGFloat weightValue(NSInteger n) {
    switch (n) {
        case 1: return UIFontWeightThin;
        case 2: return UIFontWeightRegular;
        case 3: return UIFontWeightMedium;
        case 4:
        default: return UIFontWeightBold;
    }
}

// 文件名（含扩展名）→ PostScript 名，供 UIFont fontWithName: 查找
static NSDictionary<NSString *, NSString *> *gFontMap = nil;
// 本进程已成功注册过的字体文件绝对路径：Darwin 通知会多次触发 registerCustomFonts，
// CTFontManager 对同一 URL 重复注册会返回 false 并刷“注册失败”日志，故去重。
static NSMutableSet<NSString *> *gRegisteredFontPaths = nil;

static void registerCustomFonts(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES attributes:nil error:nil];
    if (!gRegisteredFontPaths) gRegisteredFontPaths = [NSMutableSet set];

    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:kFontsDir error:nil] ?: @[];
    for (NSString *name in files) {
        NSString *lower = name.lowercaseString;
        // 支持 ttf / otf / ttc（ttc 为字体集合，CTFontManager 可直接注册，取首个字体的 PostScript 名）
        if (![lower hasSuffix:@".ttf"] && ![lower hasSuffix:@".otf"] && ![lower hasSuffix:@".ttc"]) continue;
        NSString *path = [kFontsDir stringByAppendingPathComponent:name];
        NSURL *url = [NSURL fileURLWithPath:path];
        if (![gRegisteredFontPaths containsObject:path]) {
            CFErrorRef err = NULL;
            Boolean ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
            if (!ok) {
                // 重复注册（进程内已注册）在部分系统版本也会返回 false，仅在确有 error 时记录
                if (err) {
                    writeLog([NSString stringWithFormat:@"[FONT] 注册失败 %@: %@", name, err]);
                    CFRelease(err);
                }
            } else {
                [gRegisteredFontPaths addObject:path];
            }
        }
        // 用公开 URL 属性构造字体描述符，读取 PostScript 名供 UIFont fontWithName: 查找
        NSDictionary<NSString *, NSURL *> *attrs = @{ (__bridge NSString *)kCTFontURLAttribute: url };
        CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
        if (desc) {
            CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
            if (ct) {
                CFStringRef psRef = CTFontCopyPostScriptName(ct);
                if (psRef) {
                    NSString *ps = (__bridge_transfer NSString *)psRef;
                    if (ps.length) map[name] = ps;
                }
                CFRelease(ct);
            }
            CFRelease(desc);
        }
    }
    gFontMap = [map copy];
    if (gFontMap.count)
        writeLog([NSString stringWithFormat:@"[FONT] 已注册 %lu 个自定义字体", (unsigned long)gFontMap.count]);
}

// 底层：指定字体文件名 + 系统字重；自定义字体加载成功则忽略字重档位，失败回退系统字重字体
static UIFont *fontForFileWeight(NSString *fontFile, CGFloat size, CGFloat weight) {
    if ([fontFile isKindOfClass:[NSString class]] && fontFile.length && gFontMap[fontFile]) {
        UIFont *custom = [UIFont fontWithName:gFontMap[fontFile] size:size];
        if (custom) return custom;
        writeLog([NSString stringWithFormat:@"[FONT] %@ 加载失败，回退系统字体", fontFile]);
    }
    return [UIFont systemFontOfSize:size weight:weight];
}

// 解析标签字体（日期 / 星期 / 自定义，4 档字重）：选了自定义字体则字体优先（忽略字重档位）；未选回退系统字重字体
static UIFont *resolveLabelFont(NSDictionary *prefs, NSString *prefix, CGFloat size, NSInteger weightIdx) {
    NSString *fontFile = prefs[[NSString stringWithFormat:@"%@Font", prefix]];
    if (weightIdx < 1 || weightIdx > 4) weightIdx = 4;
    return fontForFileWeight(fontFile, size, weightValue(weightIdx));
}

// ===================== BigTime 可变字体拉长引擎（axs66.otf HGHT/wdth/wght） =====================
// 设计原则（真机验证过的坑）：
//  1) 不硬编码轴 ID，运行时用 axis tag（HGHT/wdth/wght）在 CTFontCopyVariationAxes 里匹配；
//  2) 每个轴的用户值先按该轴 min/default/max 夹紧，避免越界导致字体回退；
//  3) 用 CTFontDescriptorCreateCopyWithVariation 生成变体描述符，再 UIFont fontWithDescriptor:size:；
//  4) 任何一步失败都回退到系统字体，绝不让 hook 崩溃；
//  5) 内置 axs66.otf 由 postinst 从 DynamicLibraries 复制到 /var/mobile/BigTime/Fonts，
//     这里同时兼容直接从 dylib 同目录 / 资源目录加载，避免复制时序问题。

static NSString *const kBTBuiltinFontName = @"axs66.otf";
static NSString *const kBTFontPostScriptName = @"SFAdaptiveSoftNumeric-hg100wd";

// 缓存：已注册的内置字体 URL / 轴信息
static NSURL *gBTFontURL = nil;
static NSMutableDictionary<NSNumber *, NSDictionary *> *gBTAxes = nil; // axisIdentifier -> axis dict
static BOOL gBTFontRegistered = NO;

static NSString *BTTagToString(uint32_t tag) {
    char s[5] = {0};
    s[0] = (tag >> 24) & 0xFF; s[1] = (tag >> 16) & 0xFF;
    s[2] = (tag >> 8) & 0xFF;  s[3] = tag & 0xFF;
    return [NSString stringWithUTF8String:s];
}

// 在多个候选位置寻找 axs66.otf（字体库目录、dylib 同目录、bundle 资源）
static NSURL *BTFindBuiltinFont(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    [candidates addObject:[kFontsDir stringByAppendingPathComponent:kBTBuiltinFontName]];
    // dylib 自身所在目录（DynamicLibraries / TweakInject）
    Dl_info info;
    if (dladdr((void *)&BTFindBuiltinFont, &info) && info.dli_fname) {
        NSString *dylibPath = [NSString stringWithUTF8String:info.dli_fname];
        NSString *dir = [dylibPath stringByDeletingLastPathComponent];
        [candidates addObject:[dir stringByAppendingPathComponent:kBTBuiltinFontName]];
        [candidates addObject:[dir stringByAppendingPathComponent:@"BigTime.bundle/axs66.otf"]];
    }
    // 主 bundle / 插件 bundle 资源
    NSString *res = [[NSBundle mainBundle] pathForResource:@"axs66" ofType:@"otf"];
    if (res) [candidates addObject:res];
    for (NSString *p in candidates) {
        if ([fm fileExistsAtPath:p]) return [NSURL fileURLWithPath:p];
    }
    return nil;
}

// 注册内置字体并读取 fvar 轴；返回 YES 表示可用
static BOOL BTRegisterBuiltinFont(void) {
    if (gBTFontRegistered) return gBTFontURL != nil;
    gBTFontRegistered = YES;
    NSURL *url = BTFindBuiltinFont();
    if (!url) { writeLog(@"[BT-FONT] 未找到内置 axs66.otf"); return NO; }
    gBTFontURL = url;

    CFErrorRef err = NULL;
    Boolean ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
    if (!ok && err) {
        // 重复注册返回 false 且无 error 属正常；有 error 才记录
        writeLog([NSString stringWithFormat:@"[BT-FONT] 注册返回 false: %@", err]);
        CFRelease(err);
    }

    // 用默认实例读取轴信息
    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: url });
    if (!desc) return NO;
    CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
    if (ct) {
        CFArrayRef axes = CTFontCopyVariationAxes(ct);
        if (axes) {
            gBTAxes = [NSMutableDictionary dictionary];
            CFIndex n = CFArrayGetCount(axes);
            for (CFIndex i = 0; i < n; i++) {
                CFDictionaryRef ax = (CFDictionaryRef)CFArrayGetValueAtIndex(axes, i);
                NSNumber *ident = (__bridge NSNumber *)CFDictionaryGetValue(ax, kCTFontVariationAxisIdentifierKey);
                // CoreText 轴 identifier 的低 32 位即 FourCC tag（HGHT/wdth/wght）。
                // 兼容个别实现把 tag 放在高 32 位的情况，两个位置都尝试转成字符串匹配。
                uint64_t raw = ident.unsignedLongLongValue;
                uint32_t lo = (uint32_t)(raw & 0xFFFFFFFFULL);
                uint32_t hi = (uint32_t)((raw >> 32) & 0xFFFFFFFFULL);
                NSString *tagStr = BTTagToString(lo);
                if (![tagStr length] || [tagStr isEqualToString:@"\0\0\0\0"]) tagStr = BTTagToString(hi);
                NSMutableDictionary *rec = [NSMutableDictionary dictionaryWithDictionary:(__bridge NSDictionary *)ax];
                rec[@"__tag"] = tagStr;
                if (ident) gBTAxes[ident] = rec;
                writeLog([NSString stringWithFormat:@"[BT-FONT] 轴 tag=%@ id=%@ min=%@ def=%@ max=%@",
                          tagStr, ident,
                          CFDictionaryGetValue(ax, kCTFontVariationAxisMinimumValueKey),
                          CFDictionaryGetValue(ax, kCTFontVariationAxisDefaultValueKey),
                          CFDictionaryGetValue(ax, kCTFontVariationAxisMaximumValueKey)]);
            }
            CFRelease(axes);
        }
        CFRelease(ct);
    }
    CFRelease(desc);
    writeLog([NSString stringWithFormat:@"[BT-FONT] 内置字体就绪 url=%@ axes=%lu", url.path, (unsigned long)gBTAxes.count]);
    return gBTFontURL != nil;
}

// 按 tag（HGHT/wdth/wght）找轴的 identifier
static NSNumber *BTFindAxisId(NSString *tag) {
    for (NSNumber *ident in gBTAxes) {
        NSDictionary *rec = gBTAxes[ident];
        if ([rec[@"__tag"] isEqualToString:tag]) return ident;
    }
    return nil;
}

// 夹紧到轴范围；轴缺失时用传入的 fallback 范围（default 仅用于语义完整，夹紧只看 min/max）
static CGFloat BTClampAxis(NSString *tag, CGFloat value, CGFloat fallbackMin, CGFloat fallbackDef, CGFloat fallbackMax) {
    (void)fallbackDef;
    NSNumber *ident = BTFindAxisId(tag);
    NSDictionary *rec = ident ? gBTAxes[ident] : nil;
    CGFloat mn = fallbackMin, mx = fallbackMax;
    if (rec) {
        NSNumber *a = rec[(__bridge NSString *)kCTFontVariationAxisMinimumValueKey];
        NSNumber *c = rec[(__bridge NSString *)kCTFontVariationAxisMaximumValueKey];
        if (a) mn = a.doubleValue;
        if (c) mx = c.doubleValue;
    }
    if (value < mn) value = mn;
    if (value > mx) value = mx;
    return value;
}

// 构造 axs66 可变字体：height=HGHT 高度轴(100~500)，width=wdth(60~100)，weight=wght(1~1000)
// size 为字号；返回 nil 表示不可用（调用方回退）。
static UIFont *BTMakeVariableFont(CGFloat size, CGFloat height, CGFloat width, CGFloat weight) {
    if (!BTRegisterBuiltinFont()) return nil;
    if (size <= 0) size = 84;

    // 先取默认描述符（URL 方式），再逐轴叠加 variation。
    // 注意：iPhoneOS16.5 SDK 的 CTFontDescriptorCreateCopyWithVariation 是“逐轴”签名
    //   (original, CFNumberRef axisIdentifier, CGFloat value)，一次设一个轴，需链式调用。
    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: gBTFontURL });
    if (!desc) return nil;

    // 依次对 HGHT / wdth / wght 三个轴做 copy-with-variation；任一轴缺失则跳过该轴。
    struct BTAxisReq { NSString *tag; CGFloat value; CGFloat mn, def, mx; };
    struct BTAxisReq reqs[3] = {
        { @"HGHT", height, 100, 100, 500 },   // 高度轴（拉长核心）
        { @"wdth", width,  60,  100, 100 },   // 宽度轴（物理只能收窄 60~100）
        { @"wght", weight, 1,   400, 1000 },  // 粗细轴
    };
    for (int i = 0; i < 3; i++) {
        NSNumber *axisId = BTFindAxisId(reqs[i].tag);
        if (!axisId) continue;
        CGFloat v = BTClampAxis(reqs[i].tag, reqs[i].value, reqs[i].mn, reqs[i].def, reqs[i].mx);
        CTFontDescriptorRef next = CTFontDescriptorCreateCopyWithVariation(
            desc, (__bridge CFNumberRef)axisId, v);
        CFRelease(desc);
        if (!next) { desc = NULL; break; }
        desc = next;
    }
    if (!desc) return nil;

    UIFont *font = [UIFont fontWithDescriptor:(__bridge UIFontDescriptor *)desc size:size];
    CFRelease(desc);
    if (!font) {
        // 描述符变体失败，回退 PostScript 名默认实例
        font = [UIFont fontWithName:kBTFontPostScriptName size:size];
    }
    return font;
}

// 用 CoreText 实测变体字体在代表性字符串（覆盖全部数字+冒号）下的实际字形边界。
// 关键：HGHT 轴拉高时字形主要向基线下方延伸，UIFont.lineHeight 在个别 iOS 版本上
// 不随 variation 刷新，直接用 CTFontGetBoundingRectsForGlyphs 量真实 bbox 最可靠。
// outMinY/outMaxY 为相对基线的上下边界（pt，基线 y=0）；返回字形总高。
static CGFloat BTMeasureGlyphBounds(UIFont *font, CGFloat *outMinY, CGFloat *outMaxY) {
    if (outMinY) *outMinY = 0;
    if (outMaxY) *outMaxY = 0;
    if (!font) return 0;
    CTFontRef ct = (__bridge CTFontRef)font;
    NSString *sample = @"00:00";
    NSUInteger len = sample.length;
    unichar chars[16];
    CGGlyph glyphs[16];
    [sample getCharacters:chars range:NSMakeRange(0, len)];
    if (!CTFontGetGlyphsForCharacters(ct, chars, glyphs, len)) return 0;
    CGRect rects[16];
    CTFontGetBoundingRectsForGlyphs(ct, kCTFontOrientationHorizontal, glyphs, rects, len);
    CGFloat minY = CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
    for (NSUInteger i = 0; i < len; i++) {
        if (rects[i].size.height <= 0) continue;
        minY = MIN(minY, CGRectGetMinY(rects[i]));
        maxY = MAX(maxY, CGRectGetMaxY(rects[i]));
    }
    if (minY == CGFLOAT_MAX) return 0;
    if (outMinY) *outMinY = minY;
    if (outMaxY) *outMaxY = maxY;
    return maxY - minY;
}

static CGFloat BTMeasureGlyphHeight(UIFont *font) {
    return BTMeasureGlyphBounds(font, NULL, NULL);
}

// 按轴上限 HGHT=500 实测最大字形高度（只与字号有关，按字号缓存）。
// 用途：label 容器高度固定按“字体最大值”预留，用户把 HGHT 拉到任意值（含 500）都绝不裁切。
static CGFloat BTMaxGlyphHeight(CGFloat size) {
    static CGFloat cachedSize = -1.0;
    static CGFloat cachedH = 0.0;
    if (cachedH > 0.0 && fabs(cachedSize - size) < 0.5) return cachedH;
    UIFont *mf = BTMakeVariableFont(size, 500.0, 100.0, 400.0);
    CGFloat h = BTMeasureGlyphHeight(mf);
    if (h <= 0.0) h = size * 3.7;   // 实测 axs66 HGHT=500 ≈ 3.57em，兜底留余量
    cachedSize = size;
    cachedH = h;
    return h;
}

// 时间专用视图：CoreText 自绘，彻底绕开 UILabel 行盒垂直居中。
//  背景：axs66 的 HGHT 轴围绕 baseline（≈字形顶）向下拉长，字形顶在 100~500 间几乎不动，
//  但 font.lineHeight 随 HGHT 暴涨（120pt 下约 143→478pt）。若用 UILabel，文字会在巨大行盒里
//  被垂直居中，baseline 随 HGHT 漂移，视觉上变成“上下一起缩、往中间收”。
//  做法：每次渲染把 baseline 锚定到固定的“字形顶”（btTopInBounds + 实测字形顶相对 baseline），
//  于是任意 HGHT 下字形视觉顶部都钉在同一 y，只有底部随 HGHT 收放；水平按 CTLine 宽度居中，
//  wdth 变化时以顶部中点为中心向左右对称扩散。
@interface BTTimeLabel : UILabel
@property (nonatomic, copy) NSString *btText;
@property (nonatomic, strong) UIFont *btFont;
@property (nonatomic, strong) UIColor *btColor;
@property (nonatomic, assign) CGFloat btTopInBounds;   // 字形视觉顶相对 bounds 顶的固定偏移
@property (nonatomic, assign) CGFloat btTopRelBaseline; // 当前字体字形顶相对 baseline（CT 坐标，正）
@end
@implementation BTTimeLabel
@synthesize btText = _btText, btFont = _btFont, btColor = _btColor,
            btTopInBounds = _btTopInBounds, btTopRelBaseline = _btTopRelBaseline;
- (void)setBtText:(NSString *)btText {
    _btText = [btText copy];
    [self setNeedsDisplay];
}
- (void)setBtFont:(UIFont *)btFont {
    _btFont = btFont;
    [self setNeedsDisplay];
}
- (void)setBtColor:(UIColor *)btColor {
    _btColor = btColor;
    [self setNeedsDisplay];
}
- (void)setBtTopInBounds:(CGFloat)btTopInBounds {
    _btTopInBounds = btTopInBounds;
    [self setNeedsDisplay];
}
- (void)setBtTopRelBaseline:(CGFloat)btTopRelBaseline {
    _btTopRelBaseline = btTopRelBaseline;
    [self setNeedsDisplay];
}
// 让 UILabel 传给 drawTextInRect: 的 rect 始终是整个 bounds（默认会按 lineHeight 缩成行盒，
// 导致 baseline 计算用错高度）。
- (CGRect)textRectForBounds:(CGRect)bounds limitedToNumberOfLines:(NSInteger)numberOfLines {
    (void)numberOfLines;
    return bounds;
}
// UILabel 官方自定义文字绘制入口（比重写 drawRect: 可靠，UILabel 专用 layer 也会调用）。
// 不调用 super：避免 UILabel 用 .text 再画一遍造成重影；时间文字完全由 CoreText 按固定 baseline 绘制。
- (void)drawTextInRect:(CGRect)rect {
    if (self.btText.length == 0 || !self.btFont) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    // UIKit 坐标（左上原点）转 CoreText 坐标（左下原点）
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, rect.size.height);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    NSDictionary *attrs = @{
        (id)kCTFontAttributeName: self.btFont,   // UIFont 与 CTFont toll-free bridged，直接传
        (id)kCTForegroundColorAttributeName: (__bridge id)(self.btColor ?: [UIColor whiteColor]).CGColor
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:self.btText attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (!line) { CGContextRestoreGState(ctx); return; }

    CGFloat lineW = (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CGFloat x = (rect.size.width - lineW) * 0.5;   // 水平居中（wdth 变化时向左右对称扩散）
    // baseline 锚定：字形视觉顶 = btTopInBounds（UIKit 坐标，距 bounds 顶）。
    // CT 坐标下 baseline.y = boundsHeight - topInBounds - topRelBaseline。
    CGFloat topRel = self.btTopRelBaseline > 0.0 ? self.btTopRelBaseline : self.btFont.ascender;
    CGFloat baselineY = rect.size.height - self.btTopInBounds - topRel;
    // CTLineDraw 只接收 line/context，绘制起点由 text position 决定
    CGContextSetTextPosition(ctx, x, baselineY);
    CTLineDraw(line, ctx);
    CFRelease(line);
    CGContextRestoreGState(ctx);
}
@end

// ===================== 全局视图状态 =====================
static UIView   *gContainer   = nil;
static UILabel  *gHourLabel   = nil;   // 时钟（时间拆分前段）
static UILabel  *gMinuteLabel = nil;   // 分钟（时间拆分后段）
static UILabel  *gDateLabel   = nil;
static UILabel  *gWeekLabel   = nil;
// 日期 / 星期布局参数缓存（applyStyles 设置，refreshTexts 文字更新后按右缘重算，修复切换语言错位）
static CGFloat   gDateX = 375, gDateY = 168, gDateS = 24;
static NSInteger gDateW = 4;
static CGFloat   gWeekX = 300, gWeekY = 168, gWeekS = 24;
static NSInteger gWeekW = 4;
static UIFont   *gDateFont = nil;
static UIColor  *gDateColor = nil;
static UIFont   *gWeekFont = nil;
static UIColor  *gWeekColor = nil;
static UILabel  *gCustomLabel = nil;
static UIView   *gAnchorView   = nil;
static BOOL      gLockVisible = NO;
static dispatch_source_t gTimer = nil;
static NSInteger gLastMinute  = -1;
static NSInteger gDiagRound    = 0;
static NSInteger gAnchorTick   = 0;
static NSString *gWeekPrefix  = @"周";
static NSString *gCustomText  = @"";
// 日期 / 星期共用：总开关（关闭恢复原生日期和星期）+ 共用英文开关 + 去月日开关
static BOOL      gDateWeekEnabled = YES;
static BOOL      gDateWeekEnglish = NO;
static BOOL      gDateCompact = NO;   // 中文去月日（11/1）；英文开关开启时自动失效（互斥）
// 时间拆分开关（打开=时钟/分钟双标签，关闭=合并完整时间；仅时间1）
static BOOL      gTimeSplit = NO;
// 时间1 激活状态：1=显示自定义时间，0=不显示（时间2 已独立成插件）
static NSInteger gTimeActive = 1;
// 农历（并入日期日历组，独立标签 gLunarLabel，与日期/星期同样可设位置/字号/粗细/颜色/字体）
static BOOL      gLunarEnabled = NO;
static CGFloat   gLunarX = 220, gLunarY = 90, gLunarS = 18;
static NSInteger gLunarW = 4;
static UIFont   *gLunarFont = nil;
static UIColor  *gLunarColor = nil;
static UILabel  *gLunarLabel = nil;
// 农历文本缓存（每分钟刷新，避免重复换算）
static NSString *gCachedLunarText = @"";
static NSInteger gCachedLunarDay = -1;

// ===================== BigTime 时间渲染缓存 + 通知/音乐回缩状态机 =====================
// applyStyles 读取偏好后写入 gBT* 缓存；回缩动画每帧只改 HGHT/topY 并复用缓存，避免动画中读 plist。
static CGFloat   gBTWidth = 100.0;     // wdth 宽度轴（回缩时不变）
static CGFloat   gBTWeight = 400.0;    // wght 粗细轴（回缩时不变）
static CGFloat   gBTSize = 84.0;       // 字号（回缩时不变——“只收长度”）
static CGFloat   gBTCenterX = 0.5;     // 水平中心比例（回缩时不变）
static CGFloat   gBTContainerW = 320.0;
static UIColor  *gBTColor = nil;
static CGFloat   gBTBaseAxis = 160.0;  // 用户偏好的基础 HGHT（未回缩）
static CGFloat   gBTBaseTopY = 118.0;  // 用户偏好的基础顶部 Y（未回缩）

// 回缩功能参数（面板可调）
static BOOL      gShrinkEnabled = YES;
static CGFloat   gShrinkHeight = 100.0;  // 回缩到的最短 HGHT 轴值（默认 100=收回拉长长度）
// 碰撞式连续回缩（仿参考插件“吸铁石排斥”手感）：
//  卡片顶部碰到时间自然底部后才开始挤压；卡片上滑多少，时间底部就连续上收多少，
//  下滑则连续回弹；顶部始终锚定 gBTBaseTopY 不动，只收 HGHT 垂直长度。
static const CGFloat   kBTContactGap = 0.0;    // 接触后时间底部与卡片顶部保留的间隙(pt)，0=碰到即缩
static const double    kBTFollowLerp = 0.55;   // 有卡片时每帧逼近目标轴的比例（大=跟手，约2~3帧到位）
static const double    kBTRelaxLerp = 0.12;    // 卡片消失后回弹到基础态的平滑比例
static const NSTimeInterval kBTFindThrottle = 0.08; // 视图树全量扫描节流（秒），拖动时靠每帧读缓存卡片
static const NSTimeInterval kBTRelaxDelay = 0.35;    // 卡片消失后延迟恢复（秒），防短暂消失抖动
// 碰撞几何缓存（applyStyles 时按当前字号/轴实测）
static CGFloat   gBTBaseGlyphH = 0.0;     // 基础 HGHT 下“00:00”实测字形高度（自然底部基准）
static CGFloat   gBTMinGlyphH = 0.0;      // 最短 HGHT 下实测字形高度（挤压下限）
// 回缩运行时状态
static CGFloat   gShrinkAxis = 160.0;    // 动画当前 HGHT
static CGFloat   gShrinkTargetAxis = 160.0; // 由卡片位置连续算出的目标 HGHT
static CGFloat   gShrinkLastAppliedAxis = -1.0; // 上次实际渲染的轴（静止时不重复构建字体）
static CADisplayLink *gShrinkLink = nil;
static BOOL      gShrinkAnimating = NO;
static NSTimeInterval gShrinkLastPoll = 0;
static NSTimeInterval gShrinkLastFound = 0;
static NSTimeInterval gShrinkLastScanLog = 0;
static NSTimeInterval gShrinkLastTickLog = 0;
// 最近一次扫描命中的最靠上卡片（弱引用，卡片被系统释放后自动置 nil，避免野指针）
static __weak UIView  *gShrinkCardView = nil;
static __weak UIWindow *gShrinkCardWin = nil;
static NSString      *gShrinkCardClass = nil;
static CGFloat        gShrinkCardTop = CGFLOAT_MAX;

// 音乐封面“点击放大”态（iOS17 锁屏点封面后封面变成大方形/全屏，时间直接缩到最短轴）。
// 与卡片碰撞连续回缩是两个独立触发：大封面态优先级最高，目标固定为 gShrinkHeight（默认100）。
static __weak UIView  *gArtworkView = nil;     // 锁定的封面视图（紧凑态即锁定，弱引用，每帧读实时尺寸）
static __weak UIWindow *gArtworkWin = nil;
static __weak UIView  *gMusicCardView = nil;   // 封面所在的音乐卡片（诊断/上下文，弱引用）
static NSString      *gArtworkClass = nil;
static BOOL           gArtworkBig = NO;       // 当前是否处于“大封面”态
static CGFloat        gArtworkW = 0.0;        // 最近一次封面宽度（诊断）
static CGFloat        gArtworkH = 0.0;        // 最近一次封面高度（诊断）
static CGFloat        gArtworkBaseW = 0.0;    // 卡片内封面紧凑态基准宽（首次锁定/回落到小尺寸时记录）
static CGFloat        gArtworkBaseH = 0.0;    // 卡片内封面紧凑态基准高
static NSTimeInterval gArtworkLastLog = 0;    // 封面候选诊断日志节流
static NSTimeInterval gArtworkLastDump = 0;   // 放大态视图树 dump 节流（每次进入放大态 dump 一次）
static BOOL           gArtworkWasBig = NO;    // 上一轮是否处于大封面态（用于 EXPAND/COLLAPSE 边沿事件）
static NSString      *gArtworkLastMediaSig = nil; // 上次锁屏媒体视图摘要（变化时写独立诊断文件）
static NSString      *gArtworkLastStructSig = nil; // 上次锁屏顶层结构粗签名（兜底：类名不匹配也能触发 dump）
static NSTimeInterval gArtworkLastSnap = 0;   // 媒体结构快照节流（0.5s）

// 按指定 HGHT 轴实测“00:00”字形高度（碰撞几何用）；失败时用与 BTApplyTimeLayout 一致的经验公式兜底。
// 必须放在 gBTSize/gBTWidth/gBTWeight 全局声明之后。
static CGFloat BTMeasureAxisGlyphH(CGFloat axis) {
    if (gBTSize <= 0.0) return 0.0;
    UIFont *f = BTMakeVariableFont(gBTSize, axis, gBTWidth, gBTWeight);
    CGFloat h = f ? BTMeasureGlyphBounds(f, NULL, NULL) : 0.0;
    if (h <= 0.0) {
        CGFloat factor = 0.73 + MAX(0.0, axis - 100.0) * 0.0052;
        h = gBTSize * factor;
    }
    return h;
}

// ===================== 系统锁屏小组件（widget）移动状态 =====================
// 只移动系统原生锁屏小组件/封面卡片；本插件自定义的时间/日期/星期/文本标签始终不受影响。
// 小组件垂直偏移（数值模式）：正下移 / 负上移 / 0 原位
static CGFloat gWidgetOffset = 0;
static NSInteger gWidgetDiagCount = 0;
// 防闪回：CSProminentEmptyElementView setFrame: 拦截改写中的重入标志（见 hook 区）
static BOOL ltApplyingWidgetFrame = NO;
// 缓存每个被移动视图的系统原始 frame（associatedObject），始终基于原始 frame 叠加，避免反复累加漂移
static void *kWidgetOriginalFrameKey = &kWidgetOriginalFrameKey;
// 首次命中后缓存的已跟踪视图指针：布局/解锁动画期间先对缓存指针重放，不依赖每次重新按类名发现，
// 防止系统切换层级后类名匹配失败导致一帧空隙闪回原生位置。
static NSHashTable<UIView *> *gTrackedWidgets = nil;

// ===================== 原生锁头图标（LOCKGlyph）位置 / 缩放状态 =====================
// 只保留系统原样 + 位置(X,Y) + 缩放：面板合并项 LockXY = “X,Y”，0,0 表示沿用系统原位，填非 0 才移动；
// LockScale=1 不缩放（<1 缩小，>1 放大）。位移经 transform 平移实现，不主动改写 center。
static CGFloat gLockX = 0;
static CGFloat gLockY = 0;
static CGFloat gLockScale = 1.0;
// 解锁动画锁定期：setLocked:NO 瞬间把锁头还原到系统原位，让系统飞散动画从原位开始，
// 避免大 X/Y 偏移把动画起点带到屏幕边缘导致锁头飞出屏幕消失；期间暂停套用位置。
static BOOL gLockUnlockAnimLockout = NO;
static NSInteger gLockDiagCount = 0;
static NSHashTable<UIView *> *gTrackedLocks = nil;

// ===================== 文本特征识别 =====================
static BOOL matchesTimeText(NSString *s) {
    if (!s.length) return NO;
    NSPredicate *p = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^\\d{1,2}:\\d{2}$"];
    return [p evaluateWithObject:s];
}

static BOOL matchesDateText(NSString *s) {
    if (!s.length) return NO;
    NSPredicate *p = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^\\d{1,2}月\\d{1,2}日.*"];
    return [p evaluateWithObject:s];
}

static BOOL matchesWeekText(NSString *s) {
    if (!s.length) return NO;
    static NSSet *weeks = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        weeks = [NSSet setWithArray:@[@"周日", @"周一", @"周二", @"周三", @"周四", @"周五", @"周六"]];
    });
    return [weeks containsObject:s];
}

// 原生解锁提示文字特征（中文 / 英文 Face ID、Touch ID、密码键盘、widget 编辑模式各状态文案）。
// 本轮放弃自定义解锁文字：命中即隐藏系统原生提示；短词（“编辑”）由调用处再用底部区域位置二次限定，避免误伤通知列表。
static BOOL matchesUnlockHintText(NSString *s) {
    if (!s.length) return NO;
    NSArray *keywords = @[@"轻扫以解锁", @"向上轻扫", @"向下看", @"轻扫", @"上滑", @"看一眼",
                          @"Face ID", @"FaceID", @"Touch ID", @"密码", @"解锁", @"打开",
                          @"输入密码", @"轻点", @"编辑",
                          @"swipe up", @"Swipe up", @"swipe", @"Swipe", @"Unlock", @"unlock",
                          @"to open", @"to unlock", @"Authenticate", @"authenticate", @"Unlock with"];
    for (NSString *k in keywords) if ([s containsString:k]) return YES;
    return NO;
}

// 仅短词“编辑”单独出现时，需要额外位置判定，避免把通知/桌面里的同名按钮一并隐藏。
static BOOL isShortUnlockKeyword(NSString *s) {
    return [s isEqualToString:@"编辑"];
}

// 锁屏电量 / 充电文字特征：覆盖纯百分比（82%）、“目前电量 68%”整句、“充电中/已充满”及英文文案；
// 状态栏电量由调用处 inStatusBar 排除。
static BOOL matchesBatteryPercentText(NSString *s) {
    if (!s.length) return NO;
    NSString *trimmed = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // 纯百分比数字
    NSPredicate *p = [NSPredicate predicateWithFormat:@"SELF MATCHES %@",
                      @"^\\s*(电量\\s*)?\\d{1,3}\\s*%\\s*$"];
    if ([p evaluateWithObject:trimmed]) return YES;
    // 整句含数字与 %（如“目前电量 68%”“电量剩余 82%”）
    if ([trimmed containsString:@"%"] && [trimmed rangeOfCharacterFromSet:[NSCharacterSet decimalDigitCharacterSet]].location != NSNotFound) return YES;
    // 充电 / 电量 / 剩余关键词（不含“电池”：系统低电量弹窗“电池电量低”会命中，v72 实测误隐藏弹窗文字）
    NSArray *kw = @[@"电量", @"充电", @"剩余", @"battery", @"Battery", @"charging", @"Charging", @"percent", @"Percent"];
    for (NSString *k in kw) if ([trimmed containsString:k]) return YES;
    static NSSet *chargeWords = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        chargeWords = [NSSet setWithArray:@[@"已充满", @"已充满电", @"充电中", @"Charging", @"Charged", @"Fully charged"]];
    });
    return [chargeWords containsObject:trimmed];
}

// 真机日志（BigTime(9).log，v1.0.0-28 段）实证的两个原生提示词容器：
//  - CSProminentTextElementView > _UIAnimatingLabel（顶部主提示，旧父链，已能藏）
//  - CSTeachableMomentsContainerView > UIView > SBUILegibilityLabel > UILabel（教学提示，
//    frame 0,0 被状态栏坐标判定误排除，是“一闪而过没藏住”的主体）
static BOOL isHintContainerClass(NSString *cls) {
    return [cls isEqualToString:@"CSTeachableMomentsContainerView"] ||
           [cls isEqualToString:@"CSProminentTextElementView"];
}

// 沿父链判断视图是否位于某个原生提示词容器内（绕过局部 frame 0,0 / 状态栏坐标误判）
static BOOL insideHintContainer(UIView *v) {
    UIView *node = v;
    while (node) {
        if (isHintContainerClass(NSStringFromClass([node class]))) return YES;
        node = node.superview;
    }
    return NO;
}

// 前向声明：沿父链判断视图是否位于系统原生锁屏小组件卡片内部（定义见 widget 模块，用于
// 充电大图标隐藏时排除 widget 内部图片，避免误隐藏小组件预览内容）。
static BOOL insideWidgetContainer(UIView *v);

// 真机日志实证：锁屏底部状态条 CSFixedFooterView > CSStatusTextView 承载电量文字与电池图标
// （其内 SBUILegibilityShadowView > UIImageView 27×36 即电池图标）。只识别这条底部状态链，
// 不沿链回溯隐藏上层大容器，避免连带整棵子树。
static BOOL insideBatteryStatusChain(UIView *v) {
    UIView *node = v;
    while (node) {
        NSString *cls = NSStringFromClass([node class]);
        if ([cls isEqualToString:@"CSStatusTextView"] ||
            [cls isEqualToString:@"CSFixedFooterView"]) return YES;
        node = node.superview;
    }
    return NO;
}

// 通知列表 / 通知卡片祖先判定：提示词与电量文字规则都不得命中通知内短信 / 卡片文本（口径：不碰通知列表）
static BOOL insideNotificationChain(UIView *v) {
    UIView *node = v;
    while (node) {
        NSString *cls = NSStringFromClass([node class]);
        if ([cls hasPrefix:@"NCNotification"] || [cls hasPrefix:@"CSCombinedList"]) return YES;
        node = node.superview;
    }
    return NO;
}

// 锁屏底部快捷操作区（手电筒 / 相机）祖先判定：真机日志实证该区按钮内 UIImageView(30×30) 位于
// CSQuickActionsView > CSQuickActionsButton，不得被充电大图标规则误隐藏。
static BOOL insideQuickActions(UIView *v) {
    UIView *node = v;
    while (node) {
        NSString *cls = NSStringFromClass([node class]);
        if ([cls hasPrefix:@"CSQuickActions"]) return YES;
        node = node.superview;
    }
    return NO;
}

static NSString *viewPath(UIView *v) {
    NSMutableArray *parts = [NSMutableArray array];
    UIView *cur = v;
    while (cur) {
        [parts insertObject:NSStringFromClass([cur class]) atIndex:0];
        cur = cur.superview;
    }
    return [parts componentsJoinedByString:@" > "];
}

// 诊断：逐层输出类名 / frame / transform 平移与缩放 / alpha / hidden，定位真正参与锁屏位移动画的容器
static NSString *describeViewChain(UIView *v) {
    NSMutableArray *parts = [NSMutableArray array];
    UIView *cur = v;
    NSInteger depth = 0;
    while (cur && depth < 12) {
        CGAffineTransform t = cur.transform;
        [parts addObject:[NSString stringWithFormat:
            @"%@{frame=%@,tx=%.1f,ty=%.1f,sx=%.2f,sy=%.2f,alpha=%.2f,hidden=%d}",
            NSStringFromClass([cur class]),
            NSStringFromCGRect(cur.frame),
            t.tx, t.ty, t.a, t.d, cur.alpha, cur.isHidden]];
        cur = cur.superview;
        depth++;
    }
    return [parts componentsJoinedByString:@"  >>  "];
}

// 统一取标签文本：普通 text 优先，缺失时回退富文本 string（iOS17 锁屏可能用 attributedText）
static NSString *labelText(UILabel *lab) {
    if (lab.text.length) return lab.text;
    return lab.attributedText.string;
}

// 通用取视图文本：兼容非 UILabel 容器/按钮上的 text / attributedText（原生解锁提示可能挂在按钮或私有控件内）
static NSString *viewText(id v) {
    if ([v respondsToSelector:@selector(text)]) {
        NSString *t = [v performSelector:@selector(text)];
        if (t.length) return t;
    }
    if ([v respondsToSelector:@selector(attributedText)]) {
        NSAttributedString *at = [v performSelector:@selector(attributedText)];
        if (at.length) return at.string;
    }
    return nil;
}

static BOOL isStatusBarOrSwitcher(UIView *v) {
    NSString *cls = NSStringFromClass([v class]);
    if ([cls containsString:@"StatusBar"]) return YES;
    if ([viewPath(v) containsString:@"StatusBar"]) return YES;
    UIWindow *win = v.window;
    if (win && [NSStringFromClass([win class]) containsString:@"Switcher"]) return YES;
    return NO;
}

// ===================== 农历（并入日期日历组） =====================
// 农历字符串由 Sources/lunar.m 的 ltLunarCarrierDateString() 提供（公历→农历月日，不含生肖年）。
// 这里只保留“取当天农历文本”的轻量缓存，供日期组的独立农历标签使用；不再替换状态栏运营商。

// ===================== 全屏容器/锚点辅助 =====================
// 沿标签父链选择全屏容器作为兜底：从标签往上，第一个高度 ≥75% 屏高的节点即停（低层优先），
// 避免一路爬到静态 window 而脱离锁屏动画层级。
static UIView *fullscreenAncestor(UIView *label) {
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    UIView *node = label;
    while (node.superview) {
        node = node.superview;
        if (node.bounds.size.height >= screenH * 0.75) return node;
    }
    return label.superview;
}

// 校正锚点：若所选视图（或其某层祖先）被隐藏，向上移动到第一个自身可见的全屏层，
// 避免容器挂进 hidden=YES 的子树导致整组标签不渲染。
static UIView *visibleAnchor(UIView *anchor) {
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    UIView *node = anchor;
    while (node) {
        if (!node.isHidden && node.bounds.size.height >= screenH * 0.50) return node;
        node = node.superview;
    }
    return anchor;
}

// 返回标签父链：索引 0 = 直接 superview，末尾 = window
static NSArray<UIView *> *superviewChain(UIView *label) {
    NSMutableArray<UIView *> *chain = [NSMutableArray array];
    UIView *node = label.superview;
    while (node) { [chain addObject:node]; node = node.superview; }
    return chain;
}

// 多条父链的最近共同祖先（共同父容器，与原生标签同层级，随该容器一起上滑/视差动画）
static UIView *commonAncestorOfChains(NSArray<NSArray<UIView *> *> *chains) {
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

// ===================== 窗口收集 =====================
static NSMutableSet *collectWindows(void) {
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableSet *windows = [NSMutableSet set];
    // iOS 15+ 弃用 app.windows，统一从 connectedScenes 取窗口
    for (UIScene *sc in app.connectedScenes)
        if ([sc respondsToSelector:@selector(windows)])
            for (UIWindow *w in [(id)sc windows]) [windows addObject:w];
    return windows;
}

static UIWindow *bestDisplayWindow(void) {
    UIWindow *best = nil;
    for (UIWindow *w in collectWindows()) {
        if (w.isHidden) continue;
        if (!best || w.bounds.size.height > best.bounds.size.height) best = w;
    }
    return best;
}

// ===================== 文本刷新 =====================
static void refreshTexts(void) {
    if (gTimeActive == 0) restoreNativeTime();   // 时间1 关闭：每次刷新兜底恢复原生时间
    if (gHourLabel) {
        if (gTimeActive == 0) {
            // 时间1 关闭：不显示时间
            gHourLabel.hidden = YES;
            if (gMinuteLabel) gMinuteLabel.hidden = YES;
        } else if (gTimeActive == 1 && gTimeSplit) {
            // 时间1 拆分：时钟 / 分钟两个独立标签，中间不显示冒号
            gHourLabel.hidden = NO;
            gHourLabel.text = ltHourString();
            if ([gHourLabel isKindOfClass:[BTTimeLabel class]]) {
                ((BTTimeLabel *)gHourLabel).btText = gHourLabel.text;
            }
            if (gMinuteLabel) { gMinuteLabel.hidden = NO; gMinuteLabel.text = ltMinuteString(); }
        } else {
            // 时间1 合并：完整时间（带冒号），分钟标签隐藏
            gHourLabel.hidden = NO;
            gHourLabel.text = ltTimeString();
            if ([gHourLabel isKindOfClass:[BTTimeLabel class]]) {
                ((BTTimeLabel *)gHourLabel).btText = gHourLabel.text;
            }
            if (gMinuteLabel) gMinuteLabel.hidden = YES;
        }
    }
    if (!gDateWeekEnabled) {
        // 日期星期关闭兜底：强制隐藏自定义日期/星期/农历（防 applyStyles 之外的重显示路径）
        if (gDateLabel) gDateLabel.hidden = YES;
        if (gWeekLabel) gWeekLabel.hidden = YES;
        if (gLunarLabel) gLunarLabel.hidden = YES;
    }
    if (gDateLabel) gDateLabel.text = ltDateString(gDateWeekEnglish, gDateCompact);
    if (gWeekLabel) gWeekLabel.text = ltWeekdayString(gWeekPrefix, gDateWeekEnglish);
    // 农历：仅在日期组总开关 + 农历子开关都开启时显示；按“天”缓存，跨天自动重算
    if (gLunarLabel) {
        if (gDateWeekEnabled && gLunarEnabled) {
            NSDateComponents *dc = [[NSCalendar currentCalendar]
                components:NSCalendarUnitDay fromDate:[NSDate date]];
            if (dc.day != gCachedLunarDay) {
                gCachedLunarDay = dc.day;
                gCachedLunarText = ltLunarCarrierDateString() ?: @"";
            }
            gLunarLabel.text = gCachedLunarText;
            gLunarLabel.hidden = (gCachedLunarText.length == 0);
        } else {
            gLunarLabel.hidden = YES;
        }
    }
    layoutDateWeekViews(0);   // 文字更新后按右缘重新布局（修复英文/中文切换错位）
    if (gCustomLabel) {
        gCustomLabel.text = gCustomText;
        gCustomLabel.hidden = (gCustomText.length == 0);
    }
}

// ===================== 原生视图隐藏（遍历兜底） =====================
// 隐藏标记：精确记录被本插件隐藏的原生 label，恢复时按标记 + 文本双保险（text 变化/格式不匹配也能恢复）
static void *kLTTimeHiddenKey    = &kLTTimeHiddenKey;
static void *kLTDateHiddenKey    = &kLTDateHiddenKey;
static void *kLTWeekHiddenKey    = &kLTWeekHiddenKey;

static void dumpAndHideNative(void) {
    if (!prefEnabled()) return;
    BOOL diag = (gDiagRound < 10);
    int hidden = 0;

    for (UIWindow *win in collectWindows()) {
        // 只处理锁屏封面窗口：避免把桌面 / 系统弹窗（如低电量弹窗“电池电量低”）/ 通知
        // 窗口里的文字误当原生时间/日期隐藏（v72 实测桌面时间与弹窗文字被误隐藏）
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];

            // 跳过自定义视图
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel ||
                v == gDateLabel || v == gWeekLabel || v == gCustomLabel) continue;
            // 状态栏与切换器窗口不处理（状态栏时间归其它插件）
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            if (![v isKindOfClass:[UILabel class]]) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }

            UILabel *lab = (UILabel *)v;
            NSString *text = labelText(lab);
            // 排除状态栏时间：换算到所属窗口的全局坐标再判断局部 y
            UIWindow *labWin = lab.window;
            CGPoint originInWindow = labWin ? [lab convertPoint:CGPointZero toView:labWin] : lab.frame.origin;
            BOOL inStatusBar = (originInWindow.y < 50);
            // 时间仅在时间1 开关开启时隐藏（关闭则保留原生时间，v78 修复）；日期 / 星期仅在日期星期总开关开启时隐藏
            BOOL hitTime = !inStatusBar && gTimeActive != 0 && matchesTimeText(text);
            BOOL hitDateWeek = !inStatusBar && gDateWeekEnabled &&
                               (matchesDateText(text) || matchesWeekText(text));
            BOOL hit = hitTime || hitDateWeek;

            if (diag && hit) {
                writeLog([NSString stringWithFormat:
                    @"[DIAG] text=%@ frame=%@ font=%@ path=%@",
                    text, NSStringFromCGRect(lab.frame),
                    lab.font.description, viewPath(lab)]);
            }
            if (hit && !lab.isHidden) {
                if (hitTime) objc_setAssociatedObject(lab, kLTTimeHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (matchesDateText(text)) objc_setAssociatedObject(lab, kLTDateHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (matchesWeekText(text)) objc_setAssociatedObject(lab, kLTWeekHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                lab.hidden = YES;
                hidden++;
                writeLog([NSString stringWithFormat:
                    @"[HIDE] %@ text=%@", NSStringFromClass([lab class]), text]);
            }

            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
    if (hidden > 0) writeLog([NSString stringWithFormat:@"[SWEEP] hidden=%d", hidden]);
    if (diag) gDiagRound++;
}

// 恢复原生时间：按隐藏标记（kLTTimeHiddenKey）精确恢复，另以文本匹配兜底（兼容无标记的旧隐藏）
static void restoreNativeTime(void) {
    for (UIWindow *win in collectWindows()) {
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *lab = (UILabel *)v;
                NSString *text = labelText(lab);
                UIWindow *labWin = lab.window;
                CGPoint originInWindow = labWin ? [lab convertPoint:CGPointZero toView:labWin] : lab.frame.origin;
                BOOL inStatusBar = (originInWindow.y < 50);
                BOOL marked = (objc_getAssociatedObject(lab, kLTTimeHiddenKey) != nil);
                if (!inStatusBar && lab.isHidden && (marked || matchesTimeText(text))) {
                    lab.hidden = NO;
                    if (marked) objc_setAssociatedObject(lab, kLTTimeHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    writeLog([NSString stringWithFormat:@"[RESTORE-TIME] %@ text=%@",
                              NSStringFromClass([lab class]), text]);
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 日期 / 星期总开关关闭时，仅恢复被隐藏的原生日期与星期标签（时间标签仍由本插件接管）
// 中文（!DateWeekEnglish）时独立星期 label（"周日"）不恢复：原生整行日期已含星期，避免重复显示；
// 英文（日期不含星期）时才恢复独立星期。
static void restoreDateWeekNative(void) {
    BOOL restoreWeek = (gDateWeekEnglish == 1);
    for (UIWindow *win in collectWindows()) {
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            // v58：恢复日期容器本身（v57 只恢复 label，容器 hidden=1 时仍不可见 → 关闭开关后原生日期不显示的漏网链）
            NSString *cls = NSStringFromClass([v class]);
            if ([cls rangeOfString:@"CSProminentSubtitleDateView"].location != NSNotFound && v.isHidden) {
                v.hidden = NO;
                writeLog(@"[RESTORE-DATE-VIEW] 已恢复日期容器");
            }
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *lab = (UILabel *)v;
                NSString *text = labelText(lab);
                UIWindow *labWin = lab.window;
                CGPoint originInWindow = labWin ? [lab convertPoint:CGPointZero toView:labWin] : lab.frame.origin;
                BOOL inStatusBar = (originInWindow.y < 50);
                BOOL markedDate = (objc_getAssociatedObject(lab, kLTDateHiddenKey) != nil);
                BOOL markedWeek = (objc_getAssociatedObject(lab, kLTWeekHiddenKey) != nil);
                if (!inStatusBar && lab.isHidden) {
                    BOOL hitDate = markedDate || matchesDateText(text);
                    BOOL hitWeek = (markedWeek || matchesWeekText(text)) && restoreWeek;
                    if (hitDate || hitWeek) {
                        lab.hidden = NO;
                        if (markedDate) objc_setAssociatedObject(lab, kLTDateHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        if (markedWeek) objc_setAssociatedObject(lab, kLTWeekHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        writeLog([NSString stringWithFormat:@"[RESTORE-DATE] %@ text=%@ restoreWeek=%d",
                                  NSStringFromClass([lab class]), text, restoreWeek]);
                    }
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// ===================== 锁屏附加元素隐藏：原生解锁提示容器 / 底部电量文字与电池图标 =====================
static NSInteger gExtraDiagRound = 0;

// 电量文字、原生解锁提示按总开关无条件隐藏；提示词按真机实证的两个专用容器整体隐藏，
// 底部 CSStatusTextView 状态条内的电量文字与电池图标一并隐藏；其余非文本视图仍只诊断。
// 通知列表 / 通知卡片内文本一律不参与提示词与电量规则（口径：不碰通知列表）。
static void hideLockScreenExtras(void) {
    if (!prefEnabled()) return;
    BOOL diag = (gExtraDiagRound < 10);

    for (UIWindow *win in collectWindows()) {
        NSString *winCls = NSStringFromClass([win class]);
        // 只处理锁屏封面窗口：桌面 / 系统弹窗（低电量弹窗等）/ 通知窗口一律不碰，
        // 否则“电池电量低”“取消/好”等弹窗文字会被电量/提示词规则误隐藏（v72 实测弹窗文字消失）
        if (![winCls containsString:@"CoverSheet"]) continue;
        // 锁屏封面窗口即使在 hidden 态也遍历并隐藏（插电/亮屏瞬间充电图标可能在窗口 hidden 翻转时
        // 透出；若按 old 逻辑跳过 hidden 窗口，重新可见时内容未被覆盖隐藏，用户可见充电图标）。
        // 其余窗口（桌面 / 通知 / 切换器）已在上方跳过，不存在跳过 hidden 的窗口。
        BOOL coverSheetWin = YES;
        // 充电图标诊断只看锁屏封面窗口，排除桌面 SBHomeScreenWindow 与通知/切换器窗口，避免桌面图标刷屏误藏
        BOOL lockWindow = coverSheetWin;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel ||
                v == gDateLabel || v == gWeekLabel || v == gCustomLabel) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }

            NSString *cls = NSStringFromClass([v class]);

            // 容器级：原生提示词专用容器整体隐藏。系统重建实例 / 重设文本 / 重排后会再次把
            // 容器置回可见，这里每轮都强制 hidden=YES（不再因已隐藏而跳过），压住挂载到
            // 布局回调之间可能透出的一帧。
            if (isHintContainerClass(cls)) {
                if (!v.isHidden) {
                    v.hidden = YES;
                    if (diag) writeLog([NSString stringWithFormat:@"[HIDE-HINT-CONTAINER] %@", cls]);
                } else {
                    // 已被 hook 置隐，仍持续兜底，避免系统在别处复位
                    v.hidden = YES;
                }
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }

            UIWindow *vWin = v.window;
            CGPoint originInWindow = vWin ? [v convertPoint:CGPointZero toView:vWin] : v.frame.origin;
            BOOL inStatusBar = (originInWindow.y < 50);
            CGFloat winH = win.bounds.size.height;
            // 屏幕底部区域（“编辑”等短词提示只在底部出现，避免误伤通知/桌面同名按钮）
            BOOL inBottomArea = !inStatusBar && originInWindow.y > winH * 0.62;
            // 屏幕中下部（充电大图标 / 电量文字通常出现在中部偏下）
            BOOL inChargeArea = !inStatusBar && originInWindow.y > winH * 0.25;

            NSString *text = [v isKindOfClass:[UILabel class]] ? labelText((UILabel *)v) : viewText(v);
            BOOL hasText = text.length > 0;
            BOOL inHint = insideHintContainer(v);
            BOOL inBatteryChain = insideBatteryStatusChain(v);
            BOOL inNotification = insideNotificationChain(v);

            if (hasText && !inNotification) {
                // 提示词：位于实证提示容器内的标签绕过状态栏/底部坐标限制；容器外仍按原规则位置限定
                BOOL hitHint = matchesUnlockHintText(text) &&
                               (inHint || (!inStatusBar && (!isShortUnlockKeyword(text) || inBottomArea)));
                // 电量文字：底部状态条内无条件隐藏；其余位置排除状态栏
                BOOL hitBattery = matchesBatteryPercentText(text) &&
                                   (inBatteryChain || !inStatusBar);
                if (diag && (hitHint || hitBattery)) {
                    writeLog([NSString stringWithFormat:
                        @"[EXTRA-DIAG] label=%@ text=%@ frame=%@ inHint=%d inBattery=%d path=%@",
                        cls, text, NSStringFromCGRect(v.frame), inHint, inBatteryChain, viewPath(v)]);
                }
                if (hitHint || hitBattery) {
                    // 容器内提示词即使自身已置隐也持续兜底；其余标签仅在未隐藏时写入，避免重复日志刷屏
                    if (inHint || !v.isHidden) {
                        v.hidden = YES;
                        if (diag) writeLog([NSString stringWithFormat:@"[HIDE-EXTRA] %@ text=%@", cls, text]);
                    }
                }
            } else if (inBatteryChain && [v isKindOfClass:[UIImageView class]] &&
                       v.bounds.size.width >= 8 && v.bounds.size.height >= 8) {
                // 真机实证：CSStatusTextView 内 27×36 UIImageView 即底部电池图标，直接隐藏叶子视图
                if (!v.isHidden) {
                    v.hidden = YES;
                    writeLog([NSString stringWithFormat:
                        @"[HIDE-BATTERY-ICON] %@ frame=%@ path=%@",
                        cls, NSStringFromCGRect(v.frame), viewPath(v)]);
                }
            } else if (lockWindow &&
                       [v isKindOfClass:[UIImageView class]] &&
                       v.bounds.size.width >= 16 && v.bounds.size.height >= 16) {
                // 充电大图标仅诊断，不再隐藏：v43 起取消充电隐藏专项（此前反复失败且引发布局死机），
                // 提示容器整体隐藏仍会盖住绝大多数情况；此处保留前 10 轮诊断供真机确认容器恢复节奏。
                UIImageView *iv = (UIImageView *)v;
                CGSize imgSize = iv.image.size;
                BOOL inWidget = insideWidgetContainer(v);
                BOOL inQuick = insideQuickActions(v);
                BOOL inNotif = insideNotificationChain(v);
                if (diag) {
                    writeLog([NSString stringWithFormat:
                        @"[CHARGE-DIAG] view=%@ frame=%@ hidden=%d alpha=%.2f img=(%.0f,%.0f) inHint=%d inCharge=%d inWidget=%d inQuick=%d inNotif=%d path=%@",
                        cls, NSStringFromCGRect(v.frame), v.isHidden, v.alpha,
                        imgSize.width, imgSize.height,
                        inHint ? 1 : 0, inChargeArea ? 1 : 0,
                        inWidget ? 1 : 0, inQuick ? 1 : 0, inNotif ? 1 : 0, viewPath(v)]);
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }

    // 已移除锁头样式（序列帧 / 完全隐藏）与失败抖动逻辑；锁头只保留系统原样 + 位置 / 缩放。

    if (diag) gExtraDiagRound++;
}

// 关闭插件时恢复被隐藏的提示词容器、提示/电量文字与底部电池图标
static void restoreLockScreenExtras(void) {
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            NSString *cls = NSStringFromClass([v class]);
            if (isHintContainerClass(cls)) {
                v.hidden = NO;
            } else if (v.isHidden) {
                BOOL inBatteryChain = insideBatteryStatusChain(v);
                BOOL inHint = insideHintContainer(v);
                // 恢复被隐藏的底部电池图标 / 充电大图标叶子（UIImageView），以及提示词 / 电量文字；
                // 提示容器内被整体隐藏的 SBUILegibilityLabel（充电文字+电池图标复合视图）一并恢复
                if ((inBatteryChain || inHint) && [v isKindOfClass:[UIImageView class]]) {
                    v.hidden = NO;
                } else if (inHint && [cls isEqualToString:@"SBUILegibilityLabel"]) {
                    v.hidden = NO;
                } else {
                    NSString *text = viewText(v);
                    if (text.length && (matchesUnlockHintText(text) || matchesBatteryPercentText(text))) {
                        v.hidden = NO;
                    }
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// ===================== 读取原生控件相关偏好 =====================
static void readWidgetOffsets(void) {
    NSDictionary *prefs = loadPrefs();
    gWidgetOffset = readFloat(prefs, @"WidgetOffset", 0);
    // 锁头位置合并项 LockXY = “X,Y”；兼容旧独立 LockX / LockY 单键；0 表示该轴沿用系统原位
    readXY(prefs, @"Lock", 0, 0, &gLockX, &gLockY);
    gLockScale = readFloat(prefs, @"LockScale", 1.0);
    if (gLockScale <= 0) gLockScale = 1.0;
}

// 锁屏小组件承载视图识别：真机日志实证 CSProminentEmptyElementView；同类名前缀兜底；
// 明确排除通知列表 / 通知计数指示器（只移动小组件卡片，不碰通知）。
static BOOL isWidgetContainerClass(UIView *v) {
    NSString *cls = NSStringFromClass([v class]);
    if ([cls containsString:@"Notification"] || [cls containsString:@"CountIndicator"]) return NO;
    if ([cls isEqualToString:@"CSProminentEmptyElementView"]) return YES;
    if ([cls hasPrefix:@"CSProminentEmpty"]) return YES;
    return NO;
}

// 是否位于系统原生锁屏小组件卡片内部（沿父链查找）：用于充电大图标隐藏时排除 widget 内部图片，
// 避免把小组件预览图当充电图标误隐藏。
static BOOL insideWidgetContainer(UIView *v) {
    UIView *p = v.superview;
    while (p) {
        NSString *cls = NSStringFromClass([p class]);
        if ([cls hasPrefix:@"CSProminentEmpty"]) return YES;
        if ([cls containsString:@"Notification"] || [cls containsString:@"CountIndicator"]) return NO;
        p = p.superview;
    }
    return NO;
}

// 首次记录并返回系统原始 frame；之后一直以它为基准叠加偏移，不在已移动 frame 上重复累加。
// 新实例 didMoveToWindow 可能早于首次布局、frame 仍为零尺寸，此时不缓存，避免污染基准。
static CGRect widgetOriginalFrame(UIView *v) {
    NSValue *cached = objc_getAssociatedObject(v, kWidgetOriginalFrameKey);
    if ([cached isKindOfClass:[NSValue class]]) return cached.CGRectValue;
    CGRect orig = v.frame;
    if (orig.size.width > 1 && orig.size.height > 1) {
        objc_setAssociatedObject(v, kWidgetOriginalFrameKey,
                                 [NSValue valueWithCGRect:orig], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return orig;
}

// 把视图恢复到缓存的系统原始 frame（偏移为 0 或插件关闭时调用）
static void restoreWidgetFrame(UIView *v) {
    NSValue *cached = objc_getAssociatedObject(v, kWidgetOriginalFrameKey);
    if ([cached isKindOfClass:[NSValue class]]) {
        CGRect orig = cached.CGRectValue;
        if (!CGRectEqualToRect(v.frame, orig)) v.frame = orig;
    }
}

// 对单个小组件视图套用偏移：y = 系统原始 y + WidgetOffset（叠加，兼容旧行为）。
// X / 宽 / 高始终跟随系统当前布局，避免与系统约束打架两帧来回抖动。
static void applyWidgetOffset(UIView *v) {
    if (!prefEnabled()) { restoreWidgetFrame(v); return; }
    if (!isWidgetContainerClass(v)) return;

    if (!gTrackedWidgets) gTrackedWidgets = [NSHashTable weakObjectsHashTable];
    [gTrackedWidgets addObject:v];

    if (gWidgetOffset == 0) { restoreWidgetFrame(v); return; }

    CGRect orig = widgetOriginalFrame(v);
    if (orig.size.width < 1 || orig.size.height < 1) {
        NSValue *cached = objc_getAssociatedObject(v, kWidgetOriginalFrameKey);
        if (![cached isKindOfClass:[NSValue class]]) return;
        orig = cached.CGRectValue;
    }
    CGRect nf = v.frame;
    nf.origin.y = orig.origin.y + gWidgetOffset;
    if (!CGRectEqualToRect(v.frame, nf)) v.frame = nf;

    if (gWidgetDiagCount < 10) {
        gWidgetDiagCount++;
        writeLog([NSString stringWithFormat:
            @"[WIDGET] %@ off=%.1f orig=%@ frame=%@",
            NSStringFromClass([v class]), gWidgetOffset,
            NSStringFromCGRect(orig), NSStringFromCGRect(v.frame)]);
    }
}

// ===================== 原生锁头图标（LOCKGlyph）位置 / 缩放 =====================
static void *kLockOriginalCenterKey = &kLockOriginalCenterKey;
static void *kLockOriginalTransformKey = &kLockOriginalTransformKey;
static void *kLockOriginalFrameKey = &kLockOriginalFrameKey;

// 锁头视图识别：真机日志（BigTime(5).log）实证 iOS17 真实类为 SBUIProudLockIconView；
// 其余为候选兜底。排除锁屏大容器 / 控制器。
static BOOL isLockGlyphClass(UIView *v) {
    NSString *cls = NSStringFromClass([v class]);
    if ([cls containsString:@"LockScreen"] && ![cls containsString:@"LockGlyph"]) return NO;
    NSArray *tags = @[@"SBUIProudLockIconView", @"LockGlyph", @"LockScreenLock",
                      @"CSLockGlyph", @"SBFLockScreenLock", @"LockIconView"];
    for (NSString *t in tags) if ([cls containsString:t]) return YES;
    return NO;
}

// 仅在视图已挂载、尺寸合法时缓存原始 center / transform / frame；动画早期零尺寸不缓存，避免污染基准。
static void lockOriginalState(UIView *v) {
    if (!v.window || v.bounds.size.width < 1 || v.bounds.size.height < 1) return;
    if (!objc_getAssociatedObject(v, kLockOriginalCenterKey)) {
        objc_setAssociatedObject(v, kLockOriginalCenterKey,
                                 [NSValue valueWithCGPoint:v.center], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, kLockOriginalTransformKey,
                                 [NSValue valueWithCGAffineTransform:v.transform], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, kLockOriginalFrameKey,
                                 [NSValue valueWithCGRect:v.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void restoreLockGlyph(UIView *v) {
    NSValue *c = objc_getAssociatedObject(v, kLockOriginalCenterKey);
    NSValue *t = objc_getAssociatedObject(v, kLockOriginalTransformKey);
    if ([c isKindOfClass:[NSValue class]]) v.center = c.CGPointValue;
    if ([t isKindOfClass:[NSValue class]]) v.transform = t.CGAffineTransformValue;
    v.hidden = NO;
}

// 套用锁头位置 / 缩放：LockXY 各分量为 0 表示该轴沿用系统原位；缩放默认 1 不变形。
// 位移走 transform 平移，不 hook setFrame:/setCenter:，不沿父链回溯隐藏；基准全部来自已缓存的系统锁头原始 center / frame / transform。
static void applyLockGlyph(UIView *v) {
    if (!prefEnabled()) { restoreLockGlyph(v); return; }
    if (!isLockGlyphClass(v)) return;
    // 解锁动画期间暂停位置/缩放套用，保持系统原位，飞散动画从原位开始
    if (gLockUnlockAnimLockout) return;
    lockOriginalState(v);

    if (!gTrackedLocks) gTrackedLocks = [NSHashTable weakObjectsHashTable];
    [gTrackedLocks addObject:v];

    NSValue *cc = objc_getAssociatedObject(v, kLockOriginalCenterKey);
    NSValue *fc = objc_getAssociatedObject(v, kLockOriginalFrameKey);
    if (![cc isKindOfClass:[NSValue class]] || ![fc isKindOfClass:[NSValue class]]) return; // 基准尚未就绪
    CGPoint origCenter = cc.CGPointValue;
    CGRect origFrame = fc.CGRectValue;
    NSValue *tc = objc_getAssociatedObject(v, kLockOriginalTransformKey);
    CGAffineTransform origTransform = tc ? tc.CGAffineTransformValue : CGAffineTransformIdentity;

    BOOL moveX = (gLockX != 0);
    BOOL moveY = (gLockY != 0);

    // 配置坐标按锁头自己所在窗口（SBCoverSheetWindow）坐标系给出，转换到锁头 superview 坐标系；
    // 不能用 bestDisplayWindow（可能取到另一窗口，跨窗口转换会把 center 算到屏幕外）。
    UIWindow *win = v.window;
    CGFloat targetX = moveX ? gLockX : origCenter.x;
    CGFloat targetY = moveY ? gLockY + origFrame.size.height / 2.0 : origCenter.y;
    CGPoint target = CGPointMake(targetX, targetY);
    if (win && v.superview) target = [v.superview convertPoint:target fromView:win];

    // 系统原样显示，套用缩放 + 位置（v48 恢复：直接移动 center，transform 只做缩放）
    v.hidden = NO;
    v.transform = CGAffineTransformScale(origTransform, gLockScale, gLockScale);
    if (moveX || moveY) v.center = target;

    if (gLockDiagCount < 10) {
        gLockDiagCount++;
        // 打印子视图类名（iOS17 锁头内部结构实证：确认是否有 CA 包视图 / UIImageView，用于锁头替换方案）
        NSMutableString *subs = [NSMutableString string];
        for (UIView *sv in v.subviews) {
            [subs appendFormat:@" %@(%@)", NSStringFromClass([sv class]), NSStringFromCGRect(sv.frame)];
        }
        writeLog([NSString stringWithFormat:
            @"[LOCK-DIAG] %@ scale=%.2f origCenter=%@ center=%@ target=%@ frame=%@ subviews=%lu subs=%@ path=%@",
            NSStringFromClass([v class]), gLockScale,
            NSStringFromCGPoint(origCenter), NSStringFromCGPoint(v.center),
            NSStringFromCGPoint(target),
            NSStringFromCGRect(v.frame), (unsigned long)v.subviews.count, subs, viewPath(v)]);
    }
}

// 先对已缓存的命中视图重放（视图脱离窗口树则从缓存剔除），再全树发现补充新实例
static void replayCachedTracks(void) {
    NSMutableArray *dead = [NSMutableArray array];
    for (UIView *v in gTrackedWidgets) {
        if (!v.window || !v.superview) { [dead addObject:v]; continue; }
        applyWidgetOffset(v);
    }
    for (UIView *v in dead) [gTrackedWidgets removeObject:v];
    [dead removeAllObjects];
    for (UIView *v in gTrackedLocks) {
        if (!v.window || !v.superview) { [dead addObject:v]; continue; }
        applyLockGlyph(v);
    }
    for (UIView *v in dead) [gTrackedLocks removeObject:v];
}

static void sweepWidgetViews(void) {
    if (!prefEnabled()) return;
    replayCachedTracks();
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isWidgetContainerClass(v)) applyWidgetOffset(v);
            else if (isLockGlyphClass(v)) applyLockGlyph(v);
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 轻量重放：真实容器布局回调 / 定时器即时把既有 widget 与锁头位置套回；
// 先重放缓存指针（不依赖重新类名发现），再全树补充，避免系统切换层级后一帧空隙闪回原生位置。
static void reapplyTrackedWidgets(void) {
    if (!prefEnabled()) return;
    replayCachedTracks();
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isWidgetContainerClass(v)) applyWidgetOffset(v);
            else if (isLockGlyphClass(v)) applyLockGlyph(v);
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 插件关闭：把此前被移动过的小组件与锁头全部恢复系统原始 frame / center / transform，并清空缓存
static void restoreAllWidgetFrames(void) {
    for (UIView *v in gTrackedWidgets) restoreWidgetFrame(v);
    for (UIView *v in gTrackedLocks) restoreLockGlyph(v);
    [gTrackedWidgets removeAllObjects];
    [gTrackedLocks removeAllObjects];
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isWidgetContainerClass(v)) restoreWidgetFrame(v);
            else if (isLockGlyphClass(v)) restoreLockGlyph(v);
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// ===================== 挂载锚点 =====================
// 技能 §4：优先挂时间/日期/星期的共同父容器，与原生同层级，继承锁屏抬起/上滑/视差 transform 动画；
// 真机日志（v1.0.0-5）确认 iOS17 共同父容器为 CSProminentDisplayView（全屏、原点对齐屏幕）。
// 共同父容器不是全屏级时，回退到靠近标签的第一个全屏祖先；最后才由调用方回退窗口。
static UIView *findNativeAnchor(void) {
    NSMutableArray<NSArray<UIView *> *> *chains = [NSMutableArray array];
    UIView *timeLabel = nil;
    UIView *firstLabel = nil;
    BOOL diag = (gDiagRound < 10);
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;

    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                NSString *text = labelText((UILabel *)v);
                if (matchesTimeText(text) || matchesDateText(text) || matchesWeekText(text)) {
                    [chains addObject:superviewChain(v)];
                    if (!firstLabel) firstLabel = v;
                    if (!timeLabel && matchesTimeText(text)) timeLabel = v;
                    if (diag) {
                        writeLog([NSString stringWithFormat:
                            @"[ANCHOR-DIAG] text=%@ label=%@ directParent=%@\n  chain=%@",
                            text, NSStringFromClass([v class]),
                            NSStringFromClass([v.superview class]),
                            describeViewChain(v)]);
                    }
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }

    UIView *common = commonAncestorOfChains(chains);
    if (common && diag) {
        writeLog([NSString stringWithFormat:
            @"[COMMON-ANCESTOR] %@ frame=%@ bounds=%@ transform=(tx=%.1f,ty=%.1f)\n  chain=%@",
            NSStringFromClass([common class]),
            NSStringFromCGRect(common.frame), NSStringFromCGRect(common.bounds),
            common.transform.tx, common.transform.ty, describeViewChain(common)]);
    }

    UIView *anchor = nil;
    NSString *source = nil;
    // 共同父容器达到全屏级（动画承载层）：直接挂它，同层级继承 transform
    if (common && common.bounds.size.height >= screenH * 0.50) {
        anchor = common;
        source = @"common-ancestor";
    } else if (timeLabel ?: firstLabel) {
        anchor = fullscreenAncestor(timeLabel ?: firstLabel);
        source = @"low-fullscreen";
    }
    // 避开 hidden=YES 的祖先子树，必要时上移到第一个可见全屏层
    if (anchor) anchor = visibleAnchor(anchor);

    if (anchor) {
        writeLog([NSString stringWithFormat:
            @"[ANCHOR-CHOICE] source=%@ anchor=%@ window=%@ bounds=%@",
            source, NSStringFromClass([anchor class]),
            NSStringFromClass([anchor.window class]),
            NSStringFromCGRect(anchor.bounds)]);
    }
    return anchor;
}

static UILabel *makeLabel(void) {
    UILabel *l = [[UILabel alloc] init];
    l.backgroundColor = [UIColor clearColor];
    l.textColor = [UIColor whiteColor];
    l.adjustsFontSizeToFitWidth = NO;
    l.textAlignment = NSTextAlignmentCenter;
    return l;
}

// 以 centerX 为文本水平中心点、topY 为顶部，整行宽铺满容器，文字向两侧展开居中
static void placeCentered(UILabel *lab, CGFloat centerX, CGFloat topY, CGFloat height, CGFloat containerW) {
    if (containerW <= 0) containerW = [UIScreen mainScreen].bounds.size.width;
    lab.frame = CGRectMake(0, topY, containerW, height);
    lab.textAlignment = NSTextAlignmentCenter;
    lab.center = CGPointMake(centerX, topY + height / 2.0);
}

// 右对齐放置：rightX 为文本右边缘（右为基准，向左延伸），宽度自适应文字内容
static void placeRightAligned(UILabel *lab, CGFloat rightX, CGFloat topY, CGFloat height, CGFloat containerW) {
    if (containerW <= 0) containerW = [UIScreen mainScreen].bounds.size.width;
    lab.textAlignment = NSTextAlignmentRight;
    [lab sizeToFit];
    CGRect f = lab.frame;
    f.size.height = height;
    f.origin.y = topY;
    f.origin.x = rightX - f.size.width;
    if (f.origin.x < 0) f.origin.x = 0;
    lab.frame = f;
}

// 日期 / 星期 / 农历布局应用：用缓存参数重算位置与字体颜色（文字更新后调用，保证右缘/尺寸与当前文字一致）
static void layoutDateWeekViews(CGFloat containerW) {
    if (containerW <= 0) containerW = [UIScreen mainScreen].bounds.size.width;
    if (gDateLabel) {
        placeRightAligned(gDateLabel, gDateX, gDateY, gDateS + 10, containerW);
        gDateLabel.font = gDateFont;
        gDateLabel.textColor = gDateColor;
    }
    if (gWeekLabel) {
        placeCentered(gWeekLabel, gWeekX, gWeekY, gWeekS + 10, containerW);
        gWeekLabel.font = gWeekFont;
        gWeekLabel.textColor = gWeekColor;
    }
    if (gLunarLabel) {
        // 农历默认与日期同样右对齐（X 为右边缘），用户可在面板用独立 X/Y 调整；
        // 也可把 LunarAlign 设为 center 走居中。这里统一右对齐，和日期成组。
        placeRightAligned(gLunarLabel, gLunarX, gLunarY, gLunarS + 10, containerW);
        gLunarLabel.font = gLunarFont;
        gLunarLabel.textColor = gLunarColor;
    }
}

// 沿锚点到 window 的祖先链，关闭所有 clipsToBounds=YES 的视图，避免高 HGHT 字形被系统视图裁掉。
// 返回被关闭裁剪的视图类名列表（用于诊断）。只改裁剪标志、不改 frame/布局，锁屏视图重建后会重新创建。
static NSString *BTUnclipAnchorChain(UIView *anchor) {
    NSMutableArray<NSString *> *changed = [NSMutableArray array];
    UIView *cur = anchor;
    NSInteger depth = 0;
    while (cur && depth < 14) {
        if (cur.clipsToBounds) {
            [changed addObject:[NSString stringWithFormat:@"%@(d%ld)", NSStringFromClass([cur class]), (long)depth]];
            cur.clipsToBounds = NO;
        }
        cur = cur.superview;
        depth++;
    }
    return changed.count ? [changed componentsJoinedByString:@","] : @"none";
}

static void ensureContainer(void) {
    if (gContainer) return;

    UIView *anchor = findNativeAnchor();
    BOOL fellBackToWindow = NO;
    if (!anchor) { anchor = bestDisplayWindow(); fellBackToWindow = YES; }
    if (!anchor) { writeLog(@"[ERR] 找不到挂载锚点"); return; }

    gAnchorView = anchor;
    // 锚点（CSProminentDisplayView）bounds 只有约 693 高，而自定义文本标签 Y 可能落在屏幕底部；
    // 容器取屏幕全屏尺寸、关闭裁剪，子视图超出锚点 bounds 仍可渲染，同时继续挂在动画锚点内跟随 transform。
    gContainer = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    gContainer.backgroundColor = [UIColor clearColor];
    gContainer.userInteractionEnabled = NO;
    gContainer.clipsToBounds = NO;
    gContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [anchor addSubview:gContainer];

    // 关闭锚点到 window 链上的裁剪，防止高 HGHT 字形被系统视图边界切掉
    NSString *unclipped = BTUnclipAnchorChain(anchor);

    gHourLabel = [[BTTimeLabel alloc] init];   // 时间专用：顶部对齐 + 实测高度防裁切
    gHourLabel.backgroundColor = [UIColor clearColor];
    gHourLabel.textColor = [UIColor whiteColor];
    gHourLabel.adjustsFontSizeToFitWidth = NO;
    gHourLabel.textAlignment = NSTextAlignmentCenter;
    gMinuteLabel = makeLabel();
    gDateLabel = makeLabel();
    gWeekLabel = makeLabel();
    gLunarLabel = makeLabel();
    gCustomLabel = makeLabel();
    [gContainer addSubview:gHourLabel];
    [gContainer addSubview:gMinuteLabel];
    [gContainer addSubview:gDateLabel];
    [gContainer addSubview:gWeekLabel];
    [gContainer addSubview:gLunarLabel];
    [gContainer addSubview:gCustomLabel];

    writeLog([NSString stringWithFormat:
        @"[OK]%s anchor=%@ window=%@ bounds=%@ unclipped=%@\n  anchor chain=%@",
        fellBackToWindow ? " [FALLBACK-WINDOW]" : "",
        NSStringFromClass([anchor class]),
        NSStringFromClass([anchor.window class]),
        NSStringFromCGRect(anchor.bounds),
        unclipped,
        describeViewChain(anchor)]);
}

// 锁屏视图重建后，容器脱离窗口树时重新挂回当前动画锚点
static void relinkIfNeeded(void) {
    if (!gContainer) return;
    if (gContainer.window) return;

    UIView *anchor = findNativeAnchor();
    BOOL fellBackToWindow = NO;
    if (!anchor) { anchor = bestDisplayWindow(); fellBackToWindow = YES; }
    if (!anchor) return;

    gAnchorView = anchor;
    gContainer.frame = [UIScreen mainScreen].bounds;
    gContainer.clipsToBounds = NO;
    [anchor addSubview:gContainer];
    NSString *unclipped = BTUnclipAnchorChain(anchor);
    writeLog([NSString stringWithFormat:
        @"[RELINK]%s anchor=%@ window=%@ unclipped=%@",
        fellBackToWindow ? " [FALLBACK-WINDOW]" : "",
        NSStringFromClass([anchor class]), NSStringFromClass([anchor.window class]), unclipped]);
}

// ===================== BigTime 时间渲染（applyStyles 与回缩动画共用） =====================
// 用指定 HGHT 轴与顶部 Y 渲染时间 label；宽度/粗细/字号/水平中心/颜色/容器宽用 gBT* 缓存。
// 回缩动画每帧只改 axis/topY，其余参数保持不变——即“只收缩垂直长度，宽度/粗细/字号不动”。
static void BTApplyTimeLayout(CGFloat axis, CGFloat topY) {
    if (!gHourLabel || !gContainer) return;
    CGFloat containerW = gBTContainerW > 0.0 ? gBTContainerW : gContainer.bounds.size.width;
    if (containerW <= 0.0) containerW = [UIScreen mainScreen].bounds.size.width;

    UIFont *vf = BTMakeVariableFont(gBTSize, axis, gBTWidth, gBTWeight);
    if (!vf) vf = [UIFont systemFontOfSize:gBTSize weight:UIFontWeightSemibold];
    gHourLabel.font = vf;   // 保留，供诊断日志读取 fontName/lineHeight
    gHourLabel.layer.affineTransform = CGAffineTransformIdentity;
    gHourLabel.textColor = gBTColor ?: [UIColor whiteColor];
    gHourLabel.textAlignment = NSTextAlignmentCenter;
    gHourLabel.clipsToBounds = NO;
    gHourLabel.backgroundColor = [UIColor clearColor];

    // 关键：label 顶部 y 与高度都固定（高度按 HGHT=500 最大字形预留，防裁切），
    // 回缩时只改 axis，绝不改 frame.y / frame.height —— 顶部位置恒定。
    CGFloat cx = gBTCenterX * containerW;
    CGFloat maxGlyphH = BTMaxGlyphHeight(gBTSize);
    CGFloat labelH = ceil(maxGlyphH * 1.10 + gBTSize * 0.20);
    CGFloat labelX = cx - containerW / 2.0;
    gHourLabel.frame = CGRectMake(labelX, topY, containerW, labelH);

    // CoreText 自绘：baseline 锚定固定字形顶。
    // 字形顶相对 baseline 在各 HGHT 下几乎不变（axs66 围绕 baseline 向下拉长），
    // 故 btTopInBounds 取一个固定小内边距，配合当前 axis 的 topRelBaseline 反算 baselineY，
    // 使任意 HGHT 下字形视觉顶都钉在 label 顶部同一位置，只有底部随 HGHT 上收/下放。
    if ([gHourLabel isKindOfClass:[BTTimeLabel class]]) {
        BTTimeLabel *tl = (BTTimeLabel *)gHourLabel;
        // 复用上面已构建的 vf 实测字形顶相对 baseline（maxY），避免重复建字体
        CGFloat mn = 0.0, mx = 0.0;
        CGFloat measured = BTMeasureGlyphBounds(vf, &mn, &mx);
        CGFloat topRel = (measured > 0.0 && mx > 0.0) ? mx : gBTSize * 0.715;
        tl.btFont = vf;
        tl.btColor = gBTColor ?: [UIColor whiteColor];
        tl.btTopInBounds = gBTSize * 0.04;   // 字形顶距 label 顶的固定视觉内边距
        tl.btTopRelBaseline = topRel;
        if (tl.btText.length == 0) tl.btText = gHourLabel.text ?: @"";
        [tl setNeedsDisplay];
    }
}

// ===================== 通知 / 音乐播放器出现时：时间高度回缩状态机 =====================
// 检测：锁屏 window 视图树递归找“通知卡片”或“音乐媒体控件”（不依赖私有数据模型，只看视图几何/类名）。
// 动画：CADisplayLink 指数插值 HGHT 轴与顶部 Y，平滑收缩/恢复；到达目标后暂停省电。
// 触发：gTimer 0.12s tick 内 0.2s 节流轮询 + 现有通知布局 hook 回调（BTShrinkSchedulePoll）。

// CADisplayLink 的 target 必须是 ObjC 对象，用一个轻量驱动类转发到 C 函数。
static void BTShrinkTick(CADisplayLink *link);

@interface BTShrinkDriver : NSObject
+ (instancetype)shared;
- (void)tick:(CADisplayLink *)link;
@end
@implementation BTShrinkDriver
+ (instancetype)shared {
    static BTShrinkDriver *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[BTShrinkDriver alloc] init]; });
    return inst;
}
- (void)tick:(CADisplayLink *)link { BTShrinkTick(link); }
@end

static UIWindow *BTFindKeyWindow(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w) return w;
            }
        }
    }
    return nil;
}

// 枚举当前所有 scene 的所有 window（封面放大态理论上在锁屏 window，但兜底扫全部，防止独立 window 漏检）
static NSArray<UIWindow *> *BTAllWindows(void) {
    NSMutableArray *arr = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w && ![arr containsObject:w]) [arr addObject:w];
            }
        }
    }
    return arr;
}

// 所有 window 概览（类名/frame/key/hidden），放大事件时写入日志，确认封面到底在哪个 window。
static NSString *BTAllWindowsOverview(void) {
    NSMutableArray *parts = [NSMutableArray array];
    for (UIWindow *w in BTAllWindows()) {
        [parts addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
            NSStringFromClass(w.class), w.bounds.size.width, w.bounds.size.height,
            w.bounds.origin.x, w.bounds.origin.y,
            w.isKeyWindow ? @"/key" : @"", w.hidden ? @"/HID" : @""]];
    }
    return [parts componentsJoinedByString:@" || "];
}

// 递归扫描：命中通知卡片/音乐控件返回 YES；outTop 输出最靠上命中视图相对 window 的顶部 y，
// outClass 输出其类名，outView 输出该视图引用（供每帧直接读实时 frame，实现拖动跟手）。
static BOOL BTShrinkScanView(UIView *view, UIWindow *win, CGFloat *outTop, NSString **outClass, UIView **outView) {
    if (!view) return NO;
    NSString *cn = NSStringFromClass(view.class) ?: @"";
    BOOL isNotif = [cn containsString:@"Notification"] || [cn containsString:@"Platter"] ||
                   [cn containsString:@"LongLook"] || [cn containsString:@"ShortLook"] ||
                   [cn containsString:@"NotificationBanner"];
    BOOL isMedia = [cn containsString:@"MediaControls"] || [cn containsString:@"NowPlaying"] ||
                   [cn containsString:@"PlayingView"] || [cn containsString:@"MediaPlayer"];
    // 排除列表/控制器/封面容器本身（它们类名也含 Notification，但不是卡片）
    BOOL isContainer = [cn containsString:@"ListView"] || [cn containsString:@"ListViewController"] ||
                       [cn containsString:@"CoverSheet"] || [cn containsString:@"NotificationList"];
    BOOL hit = NO;
    if ((isNotif || isMedia) && !isContainer &&
        view.bounds.size.width > 120.0 && view.bounds.size.height > 40.0 &&
        !view.hidden && view.alpha > 0.05 && view.window) {
        CGRect r = [view convertRect:view.bounds toView:win];
        if (CGRectGetMaxY(r) > 0.0 && CGRectGetMinY(r) < win.bounds.size.height) {
            CGFloat top = CGRectGetMinY(r);
            if (outTop && top < *outTop) {
                *outTop = top;
                if (outClass) *outClass = cn;
                if (outView) *outView = view;
            }
            hit = YES;
        }
    }
    for (UIView *sub in view.subviews) {
        if (BTShrinkScanView(sub, win, outTop, outClass, outView)) hit = YES;
    }
    return hit;
}

// 判断类名是否为“音乐/媒体容器”（用于把容器内的大图片视图识别为封面）
static BOOL BTIsMediaContainerClass(NSString *cn) {
    return [cn containsString:@"Platter"] || [cn containsString:@"MediaControls"] ||
           [cn containsString:@"NowPlaying"] || [cn containsString:@"PlayingView"] ||
           [cn containsString:@"MediaPlayer"] || [cn containsString:@"MediaItem"] ||
           [cn containsString:@"Artwork"] || [cn containsString:@"AlbumArt"] ||
           [cn containsString:@"Music"];
}

// 干扰类：控制中心/键盘/系统输入/我们自建的时间标签/桌面图标，绝不能当成锁屏大封面。
static BOOL BTIsArtworkNoiseClass(NSString *cn) {
    return [cn hasPrefix:@"CCUI"] || [cn hasPrefix:@"BSUI"] ||
           [cn hasPrefix:@"UIInputSet"] || [cn hasPrefix:@"UIKeyboard"] ||
           [cn hasPrefix:@"UIRemoteKeyboard"] || [cn hasPrefix:@"BTTimeLabel"] ||
           [cn hasPrefix:@"SBHomeScreen"] || [cn hasPrefix:@"SBIcon"] ||
           [cn hasPrefix:@"SBFolder"] || [cn hasPrefix:@"SBAppStatusBar"] ||
           [cn containsString:@"Wallpaper"];
}

// 沿 superview 链判断是否处于媒体容器内（tick 每帧复核单个缓存封面时用；递归扫描用 inMedia 标志）。
static BOOL BTViewHasMediaAncestor(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 24) {
        if (BTIsMediaContainerClass(NSStringFromClass(p.class) ?: @"")) return YES;
        p = p.superview;
        depth++;
    }
    return NO;
}

// 沿 superview 链判断是否处于壁纸/模糊/快照/背景等噪声层（锁屏内几何兜底排除用，防壁纸快照误判）。
static BOOL BTViewHasNoiseAncestor(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 24) {
        NSString *cn = NSStringFromClass(p.class) ?: @"";
        if ([cn containsString:@"Wallpaper"] || [cn containsString:@"Background"] ||
            [cn containsString:@"Backdrop"] || [cn containsString:@"Blur"] ||
            [cn containsString:@"EffectView"] || [cn containsString:@"Snapshot"] ||
            [cn containsString:@"Portal"] || [cn containsString:@"Poster"] ||
            [cn containsString:@"Replica"]) return YES;
        p = p.superview;
        depth++;
    }
    return NO;
}

// 非锁屏 window 黑名单：封面命中扫描只在锁屏 window 内进行；壁纸窗口是 v28 事故根源，永久排除。
static BOOL BTIsNoiseWindowClass(NSString *cn) {
    if (!cn || cn.length == 0) return YES;
    return [cn containsString:@"Wallpaper"] || [cn containsString:@"HomeScreen"] ||
           [cn containsString:@"ControlCenter"] || [cn containsString:@"StatusBar"] ||
           [cn containsString:@"Keyboard"] || [cn containsString:@"InputSet"] ||
           [cn containsString:@"Switcher"] || [cn containsString:@"AlertItem"] ||
           [cn containsString:@"Recording"] || [cn containsString:@"Screenshot"] ||
           [cn containsString:@"Medusa"] || [cn containsString:@"TextEffects"] ||
           [cn containsString:@"ReusePool"] || [cn containsString:@"Snapper"];
}

// 大封面几何判据（用视图自身 bounds，不受 transform/坐标转换影响）。
// 全屏专辑封面在 320 坐标系约 240x243（近方形），放宽比例到 0.5~2.2 以兼容不同机型/裁剪。
static BOOL BTArtworkLooksBig(CGFloat w, CGFloat h, CGFloat screenW, CGFloat screenH) {
    if (w <= 0.0 || h <= 0.0 || screenW <= 0.0 || screenH <= 0.0) return NO;
    if (w >= screenW * 0.50 && h >= screenH * 0.22) return YES;
    if (w >= 150.0 && h >= 120.0 && w >= screenW * 0.45) return YES;
    return NO;
}

// 视图在 window 坐标系中的“实际显示尺寸”：兼容“直接改 bounds”和“transform 缩放”两种放大实现。
// 系统点封面放大时可能只对封面做 transform scale（bounds 仍停在 60），只看 bounds 会漏检；
// convertRect:toView: 会累积整棵层级的 transform，取它与 bounds 的较大者即视觉尺寸。
static void BTVisualSizeInWindow(UIView *v, UIWindow *win, CGFloat *outW, CGFloat *outH) {
    CGFloat bw = v.bounds.size.width, bh = v.bounds.size.height;
    CGFloat vw = bw, vh = bh;
    if (win && v.window) {
        CGRect r = [v convertRect:v.bounds toView:win];
        if (r.size.width > 0.0 && r.size.height > 0.0) {
            vw = r.size.width;
            vh = r.size.height;
        }
    }
    if (outW) *outW = MAX(bw, vw);
    if (outH) *outH = MAX(bh, vh);
}

// 递归扫描“放大的音乐封面”（只在锁屏 window 内调用，绝不遍历壁纸等其它 window）。
// 不依赖单一私有类名（iOS17 各版本类名可能变化），用多信号：
//   ① 类名含 Artwork/AlbumArt/ArtView/CoverView（强信号，近方形且不铺满）；
//   ② 位于音乐容器内的 UIImageView 子类（封面通常是图片视图，近方形且不铺满）；
//   ③ 仅锁屏 window 内的严格几何兜底：普通 UIImageView、近方形、150~0.96屏宽 / 120~0.65屏高、
//      不铺满、且祖先链不含壁纸/模糊/快照/背景类（防 v28 壁纸全屏快照误判）。
// 紧凑态小封面约 56~92pt，远低于阈值，不会误判；大封面约 240pt、全屏封面更宽，均命中。
// outBigView/outBigClass/outW/outH 输出最大的命中封面；
// outCandidates 记录所有封面候选；outBigShapes 记录所有“大尺寸视图”的真实类名（兜底校准）。
static BOOL BTShrinkScanArtwork(UIView *view, UIWindow *win, BOOL inMedia,
                                UIView **outBigView, NSString **outBigClass,
                                CGFloat *outW, CGFloat *outH,
                                NSMutableArray *outCandidates, NSMutableArray *outBigShapes) {
    if (!view) return NO;
    NSString *cn = NSStringFromClass(view.class) ?: @"";
    BOOL selfMedia = inMedia || BTIsMediaContainerClass(cn);

    BOOL nameArt = [cn containsString:@"Artwork"] || [cn containsString:@"AlbumArt"] ||
                   [cn containsString:@"ArtView"] || [cn containsString:@"CoverView"] ||
                   [cn containsString:@"ArtworkView"];
    BOOL isImageView = [view isKindOfClass:[UIImageView class]];
    BOOL noise = BTIsArtworkNoiseClass(cn);
    BOOL candidate = !noise && (nameArt || (selfMedia && isImageView));

    BOOL big = NO;
    if (!view.hidden && view.alpha > 0.05 && view.window) {
        // 判定尺寸用“视觉尺寸”（bounds 与 transform/层级变换后的 window 坐标矩形取大），
        // 兼容系统用 transform scale 放大封面（bounds 不变）的情况；r 仍用于记录坐标。
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        CGRect r = [view convertRect:view.bounds toView:win];
        if (r.size.width > 0.0 && r.size.height > 0.0) {
            w = MAX(w, r.size.width);
            h = MAX(h, r.size.height);
        }
        CGFloat screenW = win.bounds.size.width > 0 ? win.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
        CGFloat screenH = win.bounds.size.height > 0 ? win.bounds.size.height : [UIScreen mainScreen].bounds.size.height;
        BOOL looksBig = BTArtworkLooksBig(w, h, screenW, screenH);

        // 诊断：所有大尺寸可见视图（不要求是封面候选），用于在漏检时定位真实类名
        if (outBigShapes && looksBig && outBigShapes.count < 18) {
            CGFloat ratio = w / MAX(h, 1.0);
            if (ratio >= 0.45 && ratio <= 2.4) {
                [outBigShapes addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@",
                    cn, w, h, CGRectGetMinX(r), CGRectGetMinY(r),
                    (nameArt ? @"/ART" : (isImageView ? @"/IMG" : @""))]];
            }
        }
        if (candidate && w > 20.0 && h > 20.0 && outCandidates) {
            [outCandidates addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@",
                cn, w, h, CGRectGetMinX(r), CGRectGetMinY(r), nameArt ? @"/name" : @"/img"]];
        }
        // 命中层（高置信，杜绝壁纸误判）：
        //  ① 强封面类名（MRUArtworkView 等）且近方形；
        //  ② 媒体容器内的 UIImageView 且近方形、不铺满整个 window。
        //  绝不能用“脱离容器的超大 UIImageView”兜底：壁纸窗口 _SBWallpaperSecureWindow 里的
        //  壁纸就是 320x693 全屏 UIImageView，v28 曾因此把时间永久压到 100（拉长失效事故）。
        BOOL hit = NO;
        if (looksBig && !noise) {
            CGFloat ratio = w / MAX(h, 1.0);
            BOOL squareish = (ratio >= 0.50 && ratio <= 2.0);
            BOOL fillsWindow = (w >= screenW * 0.98 && h >= screenH * 0.98);
            BOOL isLockWin = (win == gContainer.window);
            if (nameArt && squareish && !fillsWindow) {
                // 强封面类名（MRUArtworkView/AlbumArt/CoverView），近方形且不铺满
                hit = YES;
            } else if (selfMedia && isImageView && squareish && !fillsWindow) {
                // 媒体容器内的图片视图（封面通常是 UIImageView）
                hit = YES;
            } else if (isLockWin && isImageView && squareish && !fillsWindow &&
                       w >= 150.0 && h >= 120.0 &&
                       w <= screenW * 0.96 && h <= screenH * 0.65 &&
                       !BTViewHasNoiseAncestor(view)) {
                // 锁屏内几何兜底：全屏展开时封面可能被移到媒体容器外、类名是普通 UIImageView。
                // 严格尺寸（排除 320x693 全屏竖图/壁纸）+ 排除壁纸/模糊/快照祖先，杜绝 v28 壁纸误判。
                hit = YES;
            }
        }
        if (hit) {
            big = YES;
            if (outBigView && (!*outBigView || w > *outW)) {
                *outBigView = view;
                if (outBigClass) *outBigClass = cn;
                if (outW) *outW = w;
                if (outH) *outH = h;
            }
        }
    }
    for (UIView *sub in view.subviews) {
        if (BTShrinkScanArtwork(sub, win, selfMedia, outBigView, outBigClass, outW, outH,
                                outCandidates, outBigShapes)) big = YES;
    }
    return big;
}

// 音乐卡片容器类（比 BTIsMediaContainerClass 更严格：不含 Artwork 自身，用于定位“卡片”而非封面）。
static BOOL BTIsMusicCardClass(NSString *cn) {
    return [cn containsString:@"Platter"] || [cn containsString:@"MediaControls"] ||
           [cn containsString:@"NowPlaying"] || [cn containsString:@"PlayingView"] ||
           [cn containsString:@"MediaPlayer"] || [cn containsString:@"MediaItem"] ||
           [cn containsString:@"MRU"] || [cn containsString:@"Music"];
}

// 严格“音乐播放上下文”：祖先链含音乐播放器专属类（MRU=MediaRemoteUI / MediaControls / NowPlaying 等）。
// 注意不能只认 Platter——iOS17 通知卡也用 PLPlatterView，否则通知里的应用图标会被误当成封面。
static BOOL BTViewHasMusicContext(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 28) {
        NSString *cn = NSStringFromClass(p.class) ?: @"";
        if ([cn containsString:@"MRU"] || [cn containsString:@"MediaControls"] ||
            [cn containsString:@"NowPlaying"] || [cn containsString:@"PlayingView"] ||
            [cn containsString:@"MediaPlayer"] || [cn containsString:@"MediaItem"]) return YES;
        p = p.superview;
        depth++;
    }
    return NO;
}

// 找封面最近的音乐卡片容器（诊断用）。
static UIView *BTFindMusicCardAncestor(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 28) {
        if (BTIsMusicCardClass(NSStringFromClass(p.class) ?: @"")) return p;
        p = p.superview;
        depth++;
    }
    return nil;
}

// 递归：在锁屏 window 内定位音乐卡片并锁定其封面（紧凑小封面也锁定，供 tick 持续跟踪放大）。
// 与 BTShrinkScanArtwork 的区别：后者只在封面“已变大”时命中；本函数在紧凑态就锁定卡片内封面，
// 这样点封面放大（同一 view 改 frame，或被系统移到全屏容器）时，tick 都能凭弱引用/基准尺寸识别。
// 识别双保险：① 强封面类名（MRUArtworkView/AlbumArt/CoverView，通知图标不会叫这些）；
//             ② 媒体容器内近方形 UIImageView 且祖先有严格音乐上下文（排除通知应用图标）。
static BOOL BTShrinkLockArtworkRec(UIView *view,
                                   UIView **outArt, NSString **outClass,
                                   CGFloat *outW, CGFloat *outH, UIView **outCard) {
    if (!view) return NO;
    NSString *cn = NSStringFromClass(view.class) ?: @"";
    BOOL found = NO;
    if (!BTIsArtworkNoiseClass(cn) && view.window && !view.hidden && view.alpha > 0.05) {
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        if (w >= 28.0 && h >= 28.0 && w <= 360.0 && h <= 360.0) {
            BOOL nameArt = [cn containsString:@"Artwork"] || [cn containsString:@"AlbumArt"] ||
                           [cn containsString:@"CoverView"] || [cn containsString:@"ArtView"];
            BOOL isImg = [view isKindOfClass:[UIImageView class]];
            CGFloat ratio = w / MAX(h, 1.0);
            BOOL squareish = (ratio >= 0.58 && ratio <= 1.75);
            BOOL musicCtx = BTViewHasMusicContext(view);
            BOOL isCover = (nameArt && squareish) ||
                           (isImg && squareish && w >= 44.0 && musicCtx);
            if (isCover) {
                CGFloat area = w * h;
                BOOL curName = *outClass && ([*outClass containsString:@"Artwork"] ||
                                             [*outClass containsString:@"AlbumArt"] ||
                                             [*outClass containsString:@"CoverView"]);
                BOOL replace = NO;
                if (!*outArt) replace = YES;
                else if (nameArt && !curName) replace = YES;
                else if (nameArt == curName && area > (*outW * *outH)) replace = YES;
                if (replace) {
                    *outArt = view;
                    if (outClass) *outClass = cn;
                    if (outW) *outW = w;
                    if (outH) *outH = h;
                    if (outCard) *outCard = BTFindMusicCardAncestor(view);
                    found = YES;
                }
            }
        }
    }
    for (UIView *sub in view.subviews) {
        if (BTShrinkLockArtworkRec(sub, outArt, outClass, outW, outH, outCard)) found = YES;
    }
    return found;
}

static BOOL BTShrinkLockArtworkInCard(UIView *root,
                                      UIView **outArt, NSString **outClass,
                                      CGFloat *outW, CGFloat *outH, UIView **outCard) {
    if (outArt) *outArt = nil;
    if (outClass) *outClass = nil;
    if (outW) *outW = 0;
    if (outH) *outH = 0;
    if (outCard) *outCard = nil;
    return BTShrinkLockArtworkRec(root, outArt, outClass, outW, outH, outCard);
}

// dump 整个 window 视图树（限节点数/长度），放大瞬间写入日志，供漏检时一次定位真实类名与层级。
// 用迭代栈而非递归 block：避免 block 自捕获在 -Werror 下报 “variable is null when captured”。
static NSString *BTDumpViewTree(UIView *root, NSUInteger maxNodes, NSUInteger maxLen) {
    NSMutableString *s = [NSMutableString string];
    if (!root) return s;
    if (maxLen == 0) maxLen = 2400;
    NSMutableArray<NSArray *> *stack = [NSMutableArray arrayWithObject:@[root, @(0)]];
    NSUInteger n = 0;
    while (stack.count > 0 && n < maxNodes && s.length <= maxLen) {
        NSArray *top = stack.lastObject;
        [stack removeLastObject];
        UIView *v = top[0];
        NSUInteger depth = [top[1] unsignedIntegerValue];
        n++;
        CGRect wr = v.window ? [v convertRect:v.bounds toView:v.window] : v.frame;
        NSString *pad = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
        [s appendFormat:@"\n%@%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
            pad, NSStringFromClass(v.class), wr.size.width, wr.size.height,
            wr.origin.x, wr.origin.y,
            v.hidden ? @" HID" : @"", (v.alpha < 0.05) ? @" INVIS" : @""];
        // 子视图逆序入栈，保证按原顺序深度优先输出
        NSArray<UIView *> *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--) {
            [stack addObject:@[subs[i], @(depth + 1)]];
        }
    }
    return s;
}

// 递归收集锁屏 window 内所有“媒体/封面相关”视图摘要（类名+量化尺寸/位置+可见性）。
// 用于独立诊断文件：即使封面没被命中，也能看到真实音乐卡/封面类名、尺寸与所在层级。
// 尺寸/位置量化到 16pt，使静止态签名稳定、放大动画中只在跨网格时变化。
static NSString *BTDumpMediaViews(UIView *root) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableArray<NSArray *> *stack = [NSMutableArray arrayWithObject:@[root, @(0)]];
    NSUInteger n = 0;
    while (stack.count > 0 && n < 400 && out.count < 80) {
        NSArray *top = stack.lastObject;
        [stack removeLastObject];
        UIView *v = top[0];
        n++;
        NSString *cn = NSStringFromClass(v.class) ?: @"";
        BOOL media = [cn containsString:@"MRU"] || [cn containsString:@"Artwork"] ||
                      [cn containsString:@"AlbumArt"] || [cn containsString:@"NowPlaying"] ||
                      [cn containsString:@"MediaControls"] || [cn containsString:@"Platter"] ||
                      [cn containsString:@"MediaPlayer"] || [cn containsString:@"PlayingView"] ||
                      [cn containsString:@"CoverView"] || [cn containsString:@"Music"];
        if (media) {
            CGRect r = v.window ? [v convertRect:v.bounds toView:v.window] : v.frame;
            CGFloat qw = round(v.bounds.size.width / 16.0) * 16.0;
            CGFloat qh = round(v.bounds.size.height / 16.0) * 16.0;
            CGFloat qx = round(r.origin.x / 16.0) * 16.0;
            CGFloat qy = round(r.origin.y / 16.0) * 16.0;
            [out addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
                cn, qw, qh, qx, qy,
                v.hidden ? @" HID" : @"", (v.alpha < 0.05) ? @" INVIS" : @""]];
        }
        NSArray<UIView *> *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--) {
            [stack addObject:@[subs[i], @(0)]];
        }
    }
    return [out componentsJoinedByString:@" | "];
}

// 锁屏顶层结构粗签名（前 3 层：类名 + 子视图数 + 量化到 32pt 的尺寸，不含 origin）。
// 作用：即使音乐卡/封面类名不在 BTDumpMediaViews 关键词表里，只要它作为新视图出现或尺寸变化，
// 签名就会变，从而触发一次完整视图树 dump，保证真机一定能留下真实结构。
static NSString *BTLockStructureSig(UIView *root) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableArray<NSArray *> *stack = [NSMutableArray arrayWithObject:@[root, @(0)]];
    NSUInteger n = 0;
    while (stack.count > 0 && n < 140) {
        NSArray *top = stack.lastObject;
        [stack removeLastObject];
        UIView *v = top[0];
        NSInteger depth = [top[1] integerValue];
        n++;
        if (depth <= 3) {
            CGFloat qw = round(v.bounds.size.width / 32.0) * 32.0;
            CGFloat qh = round(v.bounds.size.height / 32.0) * 32.0;
            [parts addObject:[NSString stringWithFormat:@"%@(d%ld,n%lu,%.0fx%.0f)",
                NSStringFromClass(v.class) ?: @"?", (long)depth,
                (unsigned long)v.subviews.count, qw, qh]];
        }
        if (depth < 3) {
            for (UIView *sub in v.subviews) [stack addObject:@[sub, @(depth + 1)]];
        }
    }
    return [parts componentsJoinedByString:@","];
}

static void BTShrinkStopLink(void) {
    if (gShrinkLink) {
        [gShrinkLink invalidate];
        gShrinkLink = nil;
    }
    gShrinkAnimating = NO;
}

// 碰撞式连续映射（核心）：
//  以“基础拉长态的时间自然底部”为碰撞基准。卡片顶部 cardTop 还在自然底部下方时不干预（保持 baseAxis）；
//  一旦卡片顶部越过自然底部向上，就让时间底部跟随卡片顶部（保留 kBTContactGap 间隙），
//  卡片上滑多少时间就连续收多少，下滑则连续回弹；时间顶部始终固定在 gBTBaseTopY，只改 HGHT。
//  返回目标 HGHT 轴；outOverlap/outNaturalBottom/outLabelTop 可选输出用于诊断日志。
static CGFloat BTShrinkComputeTargetAxis(CGFloat cardTop, UIWindow *win,
                                          CGFloat *outOverlap, CGFloat *outNaturalBottom, CGFloat *outLabelTop) {
    if (!gHourLabel || !win) return gBTBaseAxis;

    // label 顶部在 window 坐标系（frame.y 恒定 = 用户 topY；每帧转换以兼容系统位移）
    CGRect labelWin = [gHourLabel convertRect:gHourLabel.bounds toView:win];
    CGFloat labelTopWin = CGRectGetMinY(labelWin);
    // 与 BTApplyTimeLayout 完全一致的固定字形顶内边距
    CGFloat topPad = gBTSize * 0.04;

    // 基础态 / 最短态的字形 ink 高度（applyStyles 时按当前字号/轴实测并缓存，避免每帧建字体）
    CGFloat baseInkH = gBTBaseGlyphH > 0.0 ? gBTBaseGlyphH : BTMeasureAxisGlyphH(gBTBaseAxis);
    CGFloat minInkH  = gBTMinGlyphH  > 0.0 ? gBTMinGlyphH  : BTMeasureAxisGlyphH(gShrinkHeight);
    if (baseInkH <= 0.0) baseInkH = gBTSize * 2.0;
    if (minInkH <= 0.0 || minInkH > baseInkH) minInkH = baseInkH * 0.5;

    // 顶部固定：字形视觉顶 = label 顶 + 固定内边距；自然底部 = 字形顶 + 基础 ink 高
    CGFloat inkTopWin = labelTopWin + topPad;
    CGFloat naturalBottom = inkTopWin + baseInkH;
    CGFloat overlap = naturalBottom - cardTop;   // >0：卡片顶部已进入时间自然底部之上
    if (outOverlap) *outOverlap = overlap;
    if (outNaturalBottom) *outNaturalBottom = naturalBottom;
    if (outLabelTop) *outLabelTop = labelTopWin;

    // 时间底部目标 = 卡片顶部上方留 gap（顶部固定，底部跟随卡片）。
    // 把“目标底部”换算成相对固定字形顶的目标字形高度，再在 [最短, 基础] 间反算 HGHT。
    CGFloat desiredBottom = cardTop - kBTContactGap;
    CGFloat desiredInkH = desiredBottom - inkTopWin;
    if (desiredInkH > baseInkH) desiredInkH = baseInkH;  // 未接触 / 卡片在下方：保持自然拉长
    if (desiredInkH < minInkH) desiredInkH = minInkH;    // 卡片顶到很上面：钳到最短

    // 字形高度 -> HGHT 轴：在 [最短轴, 基础轴] 之间按两端实测高度线性反算（该字体高度随轴近似线性）
    CGFloat axis = gBTBaseAxis;
    if (baseInkH - minInkH > 0.5) {
        CGFloat t = (desiredInkH - minInkH) / (baseInkH - minInkH);
        t = MAX(0.0, MIN(1.0, t));
        axis = gShrinkHeight + (gBTBaseAxis - gShrinkHeight) * t;
    }
    if (axis < 100.0) axis = 100.0;
    if (axis > 500.0) axis = 500.0;
    return axis;
}

static void BTShrinkTick(CADisplayLink *link) {
    @try {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        UIWindow *win = gShrinkCardWin;
        UIView *card = gShrinkCardView;

        // 每帧直接读缓存卡片的实时 frame（拖动时系统每帧更新，无需重新遍历视图树），保证跟手
        BOOL hasCard = NO;
        CGFloat cardTop = 0.0;
        if (card && win && !card.hidden && card.alpha > 0.05 && card.window == win) {
            CGRect r = [card convertRect:card.bounds toView:win];
            if (CGRectGetMaxY(r) > 0.0 && CGRectGetMinY(r) < win.bounds.size.height) {
                cardTop = CGRectGetMinY(r);
                hasCard = YES;
            }
        }

        // —— 最高优先级：音乐封面被点击放大 → 时间直接缩到最短轴（默认100）——
        // 每帧读缓存封面的实时 bounds（放大/缩回动画过程中连续判定），不重新遍历视图树。
        BOOL bigArt = NO;
        CGFloat artW = 0, artH = 0;
        UIWindow *artWin = gArtworkWin;
        if (gArtworkView && !gArtworkView.hidden && gArtworkView.alpha > 0.05 && gArtworkView.window) {
            artWin = gArtworkView.window;   // 以封面实际所在 window 为准，避免缓存 window 偏差
            // 双保险：缓存视图若落在壁纸/主屏/控制中心/状态栏/键盘等非锁屏 window，一律不触发
            BOOL awNoise = BTIsNoiseWindowClass(NSStringFromClass(artWin.class) ?: @"");
            if (!awNoise) {
                // 用视觉尺寸（兼容 transform 缩放放大），而非只看 bounds
                BTVisualSizeInWindow(gArtworkView, artWin, &artW, &artH);
                CGFloat screenW = artWin.bounds.size.width > 0 ? artWin.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
                CGFloat screenH = artWin.bounds.size.height > 0 ? artWin.bounds.size.height : [UIScreen mainScreen].bounds.size.height;
                CGFloat ratio = artW / MAX(artH, 1.0);
                BOOL squareish = (ratio >= 0.50 && ratio <= 2.0);
                BOOL fillsWindow = (artW >= screenW * 0.98 && artH >= screenH * 0.98);
                // 与 Poll 扫描层完全一致的三分支命中（强类名 / 媒体容器图片 / 锁屏内几何兜底）
                BOOL strongArt = [gArtworkClass containsString:@"Artwork"] ||
                                 [gArtworkClass containsString:@"AlbumArt"] ||
                                 [gArtworkClass containsString:@"CoverView"];
                BOOL isImageView = [gArtworkView isKindOfClass:[UIImageView class]];
                BOOL mediaAnc = BTViewHasMediaAncestor(gArtworkView);
                BOOL isLockWin = (artWin == gContainer.window);
                BOOL shapeOK = NO;
                if (strongArt && squareish && !fillsWindow) {
                    shapeOK = YES;
                } else if (mediaAnc && isImageView && squareish && !fillsWindow) {
                    shapeOK = YES;
                } else if (isLockWin && isImageView && squareish && !fillsWindow &&
                           artW >= 150.0 && artH >= 120.0 &&
                           artW <= screenW * 0.96 && artH <= screenH * 0.65 &&
                           !BTViewHasNoiseAncestor(gArtworkView)) {
                    shapeOK = YES;
                }
                // 放大判定（满足其一）：
                //  ① 绝对大：达到大封面几何阈值（w≥150 且 ≥0.45 屏宽等）；
                //  ② 相对基准放大：卡片内紧凑封面被放大到 ≥2 倍且至少 120pt（动画中途即可跟手触发）。
                BOOL absBig = BTArtworkLooksBig(artW, artH, screenW, screenH);
                BOOL relBig = (gArtworkBaseW > 0.0 &&
                               artW >= gArtworkBaseW * 2.0 && artW >= 120.0 && artH >= 100.0);
                if (shapeOK && (absBig || relBig)) bigArt = YES;
            }
        }
        if (bigArt) gArtworkBig = YES;
        else if (!gArtworkView) gArtworkBig = NO;   // 封面视图被释放/消失

        CGFloat targetAxis;
        if (bigArt) {
            gShrinkLastFound = now;
            targetAxis = gShrinkHeight;   // 大封面态固定缩到最短（面板“最短回缩高度”，默认100）
            gShrinkTargetAxis = targetAxis;
            double diff = targetAxis - gShrinkAxis;
            if (fabs(diff) < 0.25) gShrinkAxis = targetAxis;
            else gShrinkAxis += diff * kBTFollowLerp;
            if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                gShrinkLastAppliedAxis = gShrinkAxis;
            }
            if (now - gShrinkLastTickLog > 1.0) {
                gShrinkLastTickLog = now;
                writeLog([NSString stringWithFormat:
                    @"[SHRINK] BIG-ARTWORK cls=%@ %.0fx%.0f base=%.0fx%.0f card=%@ targetAxis=%.1f axis=%.1f minAxis=%.0f",
                    gArtworkClass ?: @"?", artW, artH, gArtworkBaseW, gArtworkBaseH,
                    NSStringFromClass(gMusicCardView.class) ?: @"-",
                    targetAxis, gShrinkAxis, gShrinkHeight]);
            }
        } else if (hasCard) {
            gShrinkLastFound = now;
            CGFloat overlap = 0, naturalBottom = 0, labelTop = 0;
            targetAxis = BTShrinkComputeTargetAxis(cardTop, win, &overlap, &naturalBottom, &labelTop);
            gShrinkTargetAxis = targetAxis;

            // 跟手逼近：系数大、滞后极小；target 本身随卡片连续变化，故手感是连续排斥而非跳变
            double diff = targetAxis - gShrinkAxis;
            if (fabs(diff) < 0.25) {
                gShrinkAxis = targetAxis;
            } else {
                gShrinkAxis += diff * kBTFollowLerp;
            }

            // 仅在轴实际变化时重建字体/布局，静止时不空转渲染
            if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);  // 顶部固定，只改 HGHT
                gShrinkLastAppliedAxis = gShrinkAxis;
            }

            // 诊断日志（0.5s 一条，且轴/卡片顶明显变化才写）：避免每帧刷屏把封面事件冲出日志缓冲
            static CGFloat sLastLogAxis = -999.0;
            static CGFloat sLastLogTop = -999.0;
            if (now - gShrinkLastTickLog > 0.5 &&
                (fabs(gShrinkAxis - sLastLogAxis) > 1.0 || fabs(cardTop - sLastLogTop) > 2.0)) {
                gShrinkLastTickLog = now;
                sLastLogAxis = gShrinkAxis;
                sLastLogTop = cardTop;
                writeLog([NSString stringWithFormat:
                    @"[SHRINK] card=%@ top=%.0f labelTop=%.0f naturalBottom=%.0f overlap=%.0f targetAxis=%.1f axis=%.1f baseAxis=%.0f minAxis=%.0f",
                    gShrinkCardClass ?: @"?", cardTop, labelTop, naturalBottom, overlap,
                    targetAxis, gShrinkAxis, gBTBaseAxis, gShrinkHeight]);
            }
        } else {
            // 卡片失效/消失：延迟 kBTRelaxDelay 后平滑回弹到基础拉长态，避免短暂消失抖动
            if (now - gShrinkLastFound > kBTRelaxDelay) {
                gShrinkTargetAxis = gBTBaseAxis;
                double diff = gBTBaseAxis - gShrinkAxis;
                if (fabs(diff) < 0.25) {
                    gShrinkAxis = gBTBaseAxis;
                    BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                    gShrinkLastAppliedAxis = gShrinkAxis;
                    BTShrinkStopLink();   // 已恢复，暂停省电；下次扫描到卡片再唤醒
                    return;
                }
                gShrinkAxis += diff * kBTRelaxLerp;
                if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                    BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                    gShrinkLastAppliedAxis = gShrinkAxis;
                }
            }
        }
    } @catch (NSException *e) {
        // 动画帧异常绝不能拖垮 SpringBoard：停掉动画并复位到基础态
        writeLog([NSString stringWithFormat:@"[SHRINK-ERR] tick: %@", e]);
        BTShrinkStopLink();
        gShrinkCardView = nil;
        gArtworkView = nil;
        gMusicCardView = nil;
        gArtworkBig = NO;
        gArtworkBaseW = 0.0;
        gArtworkBaseH = 0.0;
        gShrinkAxis = gBTBaseAxis;
        gShrinkTargetAxis = gBTBaseAxis;
        gShrinkLastAppliedAxis = -1.0;
        BTApplyTimeLayout(gBTBaseAxis, gBTBaseTopY);
    }
}

static void BTShrinkStartAnim(void) {
    if (gShrinkAnimating) return;
    gShrinkAnimating = YES;
    if (!gShrinkLink) {
        gShrinkLink = [CADisplayLink displayLinkWithTarget:[BTShrinkDriver shared]
                                                  selector:@selector(tick:)];
        [gShrinkLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    gShrinkLink.paused = NO;
}

// 轮询入口（gTimer 每 0.12s tick 调用 + 通知布局 hook 回调；内部 0.08s 节流）。
// 职责：低频全树扫描，更新“最靠上卡片”的弱引用缓存并唤醒 displayLink；
// 真正的连续映射与每帧跟手渲染在 BTShrinkTick 里读缓存卡片的实时 frame 完成。
static void BTShrinkPoll(void) {
    if (!gShrinkEnabled || !gLockVisible || !gContainer) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - gShrinkLastPoll < kBTFindThrottle) return;
    gShrinkLastPoll = now;

    @try {
        // 优先扫时间容器所在的锁屏窗口（通知/音乐卡片与大时间同窗口），兜底 keyWindow
        UIWindow *win = gContainer.window ?: BTFindKeyWindow();
        if (!win) return;
        CGFloat top = CGFLOAT_MAX;
        NSString *foundClass = nil;
        UIView *foundCard = nil;
        BOOL found = BTShrinkScanView(win, win, &top, &foundClass, &foundCard);

        // 扫描“放大的音乐封面” + 紧凑态卡片封面锁定：遍历所有 scene window，
        // 但严格跳过隐藏 window 与噪声 window（壁纸/主屏/控制中心/状态栏/键盘/切换器等）。
        // 为什么不再只扫 gContainer.window：真机锁屏音乐封面 MRUArtworkView 通常在 SBCoverSheetWindow，
        // 但不排除系统把音乐控件放在独立媒体 window；全 window 遍历 + 多重过滤可同时覆盖两种归属。
        // v28 事故根因是“无差别超大 UIImageView 兜底 + 无 window 黑名单”，并非遍历本身；
        // 现有防护：window 黑名单、视图噪声类、噪声祖先、fillsWindow 铺满排除、近方形、强类名/媒体容器，
        // 壁纸窗口 _SBWallpaperSecureWindow 会被黑名单直接跳过，绝不可能再被误判成封面。
        UIView *bigArt = nil;
        UIWindow *bigArtWin = nil;
        NSString *bigArtClass = nil;
        CGFloat artW = 0, artH = 0;
        NSMutableArray *cands = [NSMutableArray array];
        NSMutableArray *bigShapes = [NSMutableArray array];
        NSMutableArray *scanWins = [NSMutableArray array];
        BOOL artBig = NO;

        // 主路径：先在“音乐卡片”内锁定封面（紧凑小封面也锁），供 tick 持续跟踪放大。
        // 这样不依赖封面“已经变大”才被发现：紧凑态记住它的引用与基准尺寸，点放大后同一 view 变大即可识别。
        UIView *lockArt = nil; NSString *lockClass = nil;
        CGFloat lockW = 0, lockH = 0; UIView *lockCard = nil; UIWindow *lockWin = nil;

        for (UIWindow *w in BTAllWindows()) {
            if (!w || w.hidden || w.alpha <= 0.05 || !w.rootViewController.view) continue;
            NSString *wcn = NSStringFromClass(w.class) ?: @"";
            if (BTIsNoiseWindowClass(wcn)) continue;
            [scanWins addObject:wcn];
            BOOL isLockWin = (w == gContainer.window);

            // ① 已放大的封面（大几何 + 强类名/媒体容器/锁屏几何兜底）
            UIView *candView = nil; NSString *candClass = nil; CGFloat cw = 0, ch = 0;
            NSMutableArray *c = [NSMutableArray array];
            NSMutableArray *sh = [NSMutableArray array];
            BOOL hit = BTShrinkScanArtwork(w, w, NO, &candView, &candClass, &cw, &ch, c, sh);
            [cands addObjectsFromArray:c];
            [bigShapes addObjectsFromArray:sh];
            if (hit && candView) {
                // 优先锁屏 window 的命中；同优先级取面积最大；非锁屏 window 仅在锁屏无命中时兜底
                NSInteger oldPri = (bigArtWin == gContainer.window) ? 2 : 1;
                NSInteger newPri = isLockWin ? 2 : 1;
                if (!artBig || newPri > oldPri ||
                    (newPri == oldPri && cw * ch > artW * artH)) {
                    artBig = YES; bigArt = candView; bigArtWin = w;
                    bigArtClass = candClass; artW = cw; artH = ch;
                }
            }

            // ② 紧凑态卡片内小封面锁定（真机 MRUArtworkView 约 60pt 也锁），供 tick 跟踪放大
            UIView *la = nil; NSString *lc = nil; CGFloat lw = 0, lh = 0; UIView *lcard = nil;
            BTShrinkLockArtworkInCard(w, &la, &lc, &lw, &lh, &lcard);
            if (la) {
                NSInteger oldPri = (lockWin == gContainer.window) ? 2 : 1;
                NSInteger newPri = isLockWin ? 2 : 1;
                if (!lockArt || newPri > oldPri ||
                    (newPri == oldPri && lw * lh > lockW * lockH)) {
                    lockArt = la; lockClass = lc; lockW = lw; lockH = lh;
                    lockCard = lcard; lockWin = w;
                }
            }
        }

        if (found && foundCard) {
            gShrinkCardView = foundCard;
            gShrinkCardWin = win;
            gShrinkCardClass = foundClass;
            gShrinkCardTop = top;
            gShrinkLastFound = now;
            BTShrinkStartAnim();   // 唤醒每帧驱动（已在跑则无操作）
            // 扫描详情节流日志（每 2s 最多一条），便于真机确认检测到的卡片类型/顶部
            if (now - gShrinkLastScanLog > 2.0) {
                gShrinkLastScanLog = now;
                writeLog([NSString stringWithFormat:@"[SHRINK-SCAN] hit=%@ top=%.0f", foundClass ?: @"?", top]);
            }
        } else {
            // 当前视图树无卡片：清缓存，tick 会在延迟后平滑恢复（不清 gShrinkLastFound，由 tick 计时）
            gShrinkCardView = nil;
            gShrinkCardWin = nil;
        }

        // 封面缓存 + 诊断：① 全窗口大封面兜底命中优先；② 否则用音乐卡片内锁定的封面（紧凑态也跟踪）
        if (artBig && bigArt) {
            gArtworkView = bigArt;
            gArtworkWin = bigArtWin;   // 修复：必须用封面实际所在 window，而非外层锁屏 win
            gArtworkClass = bigArtClass;
            gArtworkW = artW; gArtworkH = artH;
            gArtworkBig = YES;
            gShrinkLastFound = now;
            BTShrinkStartAnim();
            // 进入放大态边沿：立即 dump 该 window 完整视图树（限频），主日志 + 独立诊断文件各一份
            if (!gArtworkWasBig) {
                gArtworkWasBig = YES;
                if (now - gArtworkLastDump > 1.0) {
                    gArtworkLastDump = now;
                    NSString *tree = BTDumpViewTree(bigArtWin, 500, 8000);
                    NSString *ev = [NSString stringWithFormat:
                        @"[ARTWORK-EVENT] EXPAND cls=%@ %.0fx%.0f win=%@%@ card=%@ base=%.0fx%.0f wins=[%@] tree=%@",
                        bigArtClass ?: @"?", artW, artH,
                        NSStringFromClass(bigArtWin.class),
                        bigArtWin.isKeyWindow ? @"(key)" : @"",
                        NSStringFromClass(gMusicCardView.class) ?: @"-",
                        gArtworkBaseW, gArtworkBaseH,
                        BTAllWindowsOverview(), tree];
                    writeLog(ev);
                    writeArtworkLog(ev);
                }
            }
        } else {
            // 本轮没扫到“已变大”的封面：优先保留正在跟踪的封面引用（放大动画中/短暂隐藏也不丢）
            BOOL keepTrack = (gArtworkView && gArtworkView.window);
            if (!keepTrack && lockArt) {
                // 缓存失效但音乐卡片内有封面：锁定它（紧凑态），记录基准尺寸，交给 tick 持续跟踪
                gArtworkView = lockArt;
                gArtworkWin = lockWin ?: win;   // 封面实际所在 window（可能是独立媒体 window）
                gArtworkClass = lockClass;
                gMusicCardView = lockCard;
                gArtworkW = lockW; gArtworkH = lockH;
                // 基准只接受紧凑小封面（≤100pt，真机 MRUArtworkView 约 60pt），避免把放大中途误当基准
                if (gArtworkBaseW <= 0.0 || (lockW >= 30.0 && lockW <= 100.0)) {
                    gArtworkBaseW = lockW; gArtworkBaseH = lockH;
                }
                gArtworkBig = NO;
                BTShrinkStartAnim();
            } else if (keepTrack) {
                // 同一封面持续跟踪：刷新视觉尺寸；仅当回落到紧凑范围(≤100)才更新基准（自适应不同封面/机型）
                BTVisualSizeInWindow(gArtworkView, gArtworkWin, &gArtworkW, &gArtworkH);
                if (gArtworkW >= 30.0 && gArtworkW <= 100.0 &&
                    gArtworkH >= 30.0 && gArtworkH <= 100.0) {
                    gArtworkBaseW = gArtworkW;
                    gArtworkBaseH = gArtworkH;
                }
            } else if (gArtworkView) {
                // 既无有效跟踪封面、卡片内也没有：彻底清理
                gArtworkView = nil;
                gArtworkWin = nil;
                gArtworkClass = nil;
                gMusicCardView = nil;
                gArtworkBig = NO;
                gArtworkBaseW = 0.0;
                gArtworkBaseH = 0.0;
            }
            if (gArtworkWasBig) {
                gArtworkWasBig = NO;
                writeLog(@"[ARTWORK-EVENT] COLLAPSE（封面缩回/消失，时间恢复连续映射）");
                writeArtworkLog(@"[ARTWORK-EVENT] COLLAPSE（封面缩回/消失）");
            }
        }

        // 锁屏媒体结构快照（0.5s 节流）：媒体摘要或顶层结构签名变化时写独立诊断文件。
        // 即使封面没被命中、甚至类名不在关键词表，只要锁屏出现音乐卡/封面（紧凑或放大），
        // artwork.log 就能留下真实类名/层级/完整视图树。
        if (win && now - gArtworkLastSnap > 0.5) {
            gArtworkLastSnap = now;
            NSString *mediaSig = BTDumpMediaViews(win);
            NSString *structSig = BTLockStructureSig(win);
            if (![mediaSig isEqualToString:gArtworkLastMediaSig] ||
                ![structSig isEqualToString:gArtworkLastStructSig]) {
                gArtworkLastMediaSig = mediaSig;
                gArtworkLastStructSig = structSig;
                NSString *snap = [NSString stringWithFormat:
                    @"[MEDIA-SNAP] win=%@ key=%d media=[%@] struct=[%@] tree=%@",
                    NSStringFromClass(win.class), win.isKeyWindow,
                    mediaSig.length ? mediaSig : @"（无媒体视图）",
                    structSig,
                    BTDumpViewTree(win, 320, 6000)];
                writeArtworkLog(snap);
            }
        }

        // 封面诊断日志（每 2s 一条，无条件）：大封面命中 + 卡片锁定封面/基准 + 候选 + 媒体摘要 + 大形状
        if (now - gArtworkLastLog > 2.0) {
            gArtworkLastLog = now;
            NSString *scanWinDesc = scanWins.count ? [scanWins componentsJoinedByString:@","] : @"(无)";
            writeLog([NSString stringWithFormat:
                @"[ARTWORK-SCAN] big=%d hit=%@ %.0fx%.0f hitWin=%@ rootWin=%@ scan=[%@] | lock=%@ %.0fx%.0f lockWin=%@ base=%.0fx%.0f card=%@ | candidates=[%@] | media=[%@] | bigShapes=[%@]",
                artBig, bigArtClass ?: @"-", artW, artH,
                bigArtWin ? NSStringFromClass(bigArtWin.class) : @"-",
                win ? NSStringFromClass(win.class) : @"-",
                scanWinDesc,
                lockClass ?: @"-(无卡片封面)", lockW, lockH,
                lockWin ? NSStringFromClass(lockWin.class) : @"-",
                gArtworkBaseW, gArtworkBaseH,
                lockCard ? NSStringFromClass(lockCard.class) : @"-",
                cands.count ? [cands componentsJoinedByString:@" | "] : @"",
                gArtworkLastMediaSig.length ? gArtworkLastMediaSig : @"",
                bigShapes.count ? [bigShapes componentsJoinedByString:@" | "] : @""]);
        }
    } @catch (NSException *e) {
        // 视图树遍历异常绝不影响锁屏主流程：记录并保持当前状态，下轮再试
        writeLog([NSString stringWithFormat:@"[SHRINK-ERR] poll: %@", e]);
    }
}

// 通知布局 hook 回调：只做轻量调度（节流由 Poll 内部保证）
static void BTShrinkSchedulePoll(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ BTShrinkPoll(); });
}

// 锁屏消失/解锁：停止动画并复位，下次出现重新检测
static void BTShrinkReset(void) {
    BTShrinkStopLink();
    gShrinkCardView = nil;
    gShrinkCardWin = nil;
    gShrinkCardClass = nil;
    gShrinkCardTop = CGFLOAT_MAX;
    gArtworkView = nil;
    gArtworkWin = nil;
    gMusicCardView = nil;
    gArtworkClass = nil;
    gArtworkBig = NO;
    gArtworkWasBig = NO;
    gArtworkW = 0; gArtworkH = 0;
    gArtworkBaseW = 0; gArtworkBaseH = 0;
    gArtworkLastMediaSig = nil;
    gArtworkLastStructSig = nil;
    gArtworkLastSnap = 0;
    gShrinkAxis = gBTBaseAxis;
    gShrinkTargetAxis = gBTBaseAxis;
    gShrinkLastAppliedAxis = -1.0;
    gShrinkLastFound = 0;
}

// ===================== 样式应用（必须主线程） =====================
static void applyStyles(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ applyStyles(); });
        return;
    }

    NSDictionary *prefs = loadPrefs();
    BOOL masterOn = prefEnabled();
    if (!masterOn) {
        // 关闭总开关：隐藏自定义容器，恢复系统原生时间/日期/星期、小组件、锁头与附加元素
        gContainer.hidden = YES;
        restoreNativeTime();
        restoreDateWeekNative();
        restoreAllWidgetFrames();
        restoreLockScreenExtras();
        return;
    }

    if (!gFontMap) registerCustomFonts();
    ensureContainer();
    relinkIfNeeded();
    if (!gContainer) return;

    gContainer.hidden = NO;
    [gContainer.superview bringSubviewToFront:gContainer];

    CGFloat containerW = gContainer.bounds.size.width;

    // 日期 / 星期总开关（默认开启）：关闭仅恢复原生日期和星期，时间标签 / 自定义文本 / widget / 锁头照常
    gDateWeekEnabled = (readInt(prefs, @"DateWeekEnabled", 1) != 0);
    // 日期 / 星期共用英文开关；兼容旧独立 DateEnglish / WeekEnglish（任一为 1 视为开启）
    int de = readInt(prefs, @"DateWeekEnglish", readInt(prefs, @"DateEnglish", 0));
    int we = readInt(prefs, @"WeekEnglish", 0);
    gDateWeekEnglish = (de == 1 || we == 1);
    // 去月日开关（中文模式）：与英文开关互斥——英文开启时本开关自动失效（强制按英文显示）
    gDateCompact = (readInt(prefs, @"DateCompact", 0) != 0) && !gDateWeekEnglish;

    // ===================== BigTime 专属：锁屏大时间拉长（axs66 可变字体） =====================
    // 沿用 LockTime 真机验证过的“隐藏原生大时钟 + 自建居中 label + 跟随锚点 transform”骨架，
    // 只把字体换成 axs66.otf 的 HGHT/wdth/wght 可变轴，并把默认尺寸/位置对齐 iOS 原生大时钟。
    // 这里不再使用 LockTime 的 TimeXY/TimeSizeWeight 双段那套，避免与 BigTime 面板键冲突。
    gTimeActive = 1;                 // 始终激活自定义时间，驱动原生时间隐藏链路
    gTimeSplit = NO;                 // 不拆分时钟/分钟，整行一个 label
    gDateWeekEnabled = NO;           // BigTime 只要大时间：默认不渲染日期/星期/农历
    gCustomText = @"";               // 不渲染自定义文本

    // 系统原生小组件垂直偏移与锁头位置缩放（不影响自定义标签）
    readWidgetOffsets();
    sweepWidgetViews();
    hideLockScreenExtras();

    // —— 读取 BigTime 面板参数（缺省值与面板一致） ——
    // 总开关沿用 LockTime 约定的 Enable 键（prefEnabled() 与各 hook 门控都读它），默认开。
    BOOL btOn = prefEnabled();
    CGFloat btHeight = (CGFloat)readFloat(prefs, @"BTHeight", 160.0);   // HGHT 高度轴 100~500，默认 160 优雅拉长
    // 硬夹紧到字体 fvar 支持范围（100~500），防止异常值；高值字形会更修长，label 高度已按实测字形自适应、锚点链已去裁剪
    if (btHeight < 100.0) btHeight = 100.0;
    if (btHeight > 500.0) btHeight = 500.0;
    CGFloat btWidth  = (CGFloat)readFloat(prefs, @"BTWidth", 100.0);    // wdth 宽度轴 60~100
    if (btWidth < 60.0) btWidth = 60.0;
    if (btWidth > 100.0) btWidth = 100.0;
    CGFloat btWeight = (CGFloat)readFloat(prefs, @"BTWeight", 400.0);   // wght 粗细轴 1~1000
    if (btWeight < 1.0) btWeight = 1.0;
    if (btWeight > 1000.0) btWeight = 1000.0;
    CGFloat btSize   = (CGFloat)readFloat(prefs, @"BTFontSize", 84.0);  // 字号，原生大时钟约 84
    CGFloat btCenterX = (CGFloat)readFloat(prefs, @"BTCenterX", 0.5);   // 水平中心比例 0.1~0.9
    CGFloat btTopY   = (CGFloat)readFloat(prefs, @"BTTopY", 118.0);     // 顶部 Y（pt）
    UIColor *btColor = parseHexColor(prefs[@"BTColorHex"] ?: @"FFFFFF", prefs, @"BTColorHex");
    if (!btColor) btColor = [UIColor whiteColor];

    // —— 通知/音乐回缩参数（默认开启：碰撞式连续挤压，只收垂直长度、顶部不动） ——
    gShrinkEnabled = (readInt(prefs, @"BTShrinkEnabled", 1) != 0);
    gShrinkHeight = (CGFloat)readFloat(prefs, @"BTShrinkHeight", 100.0);
    if (gShrinkHeight < 100.0) gShrinkHeight = 100.0;
    if (gShrinkHeight > 500.0) gShrinkHeight = 500.0;

    // 写入渲染缓存（回缩动画每帧复用，不读 plist）
    gBTWidth = btWidth;
    gBTWeight = btWeight;
    gBTSize = btSize;
    gBTCenterX = btCenterX;
    gBTContainerW = containerW;
    gBTColor = btColor;
    gBTBaseAxis = btHeight;
    gBTBaseTopY = btTopY;

    // 碰撞几何：实测基础轴与最短轴下的字形高度（供连续映射反算 HGHT）
    gBTBaseGlyphH = BTMeasureAxisGlyphH(gBTBaseAxis);
    gBTMinGlyphH = BTMeasureAxisGlyphH(gShrinkHeight);
    if (gBTMinGlyphH > gBTBaseGlyphH) gBTMinGlyphH = gBTBaseGlyphH;

    if (!btOn) {
        // 总开关关闭：隐藏自定义大时间，恢复系统原生时间
        BTShrinkStopLink();
        gShrinkCardView = nil;
        gHourLabel.hidden = YES;
        gMinuteLabel.hidden = YES;
        restoreNativeTime();
    } else {
        gHourLabel.hidden = NO;
        gMinuteLabel.hidden = YES;

        // 配置变化/锁屏出现时的权威刷新：动画未在跑就直接对齐基础轴（顶部恒为 btTopY，不上移）；
        // 若 displayLink 正在跟手动画，则保留当前 gShrinkAxis，避免打断拖动中的连续回缩。
        if (!gShrinkAnimating) {
            gShrinkAxis = btHeight;
            gShrinkTargetAxis = btHeight;
            gShrinkLastAppliedAxis = -1.0;
        }
        CGFloat renderAxis = gShrinkAnimating ? gShrinkAxis : btHeight;
        BTApplyTimeLayout(renderAxis, btTopY);
        gShrinkLastAppliedAxis = renderAxis;

        // 记录一次实际生效参数，便于诊断（仅在参数变化时写，避免刷屏）
        static NSString *lastBTKey = nil;
        NSString *curKey = [NSString stringWithFormat:@"%.1f|%.1f|%.1f|%.1f|%.3f|%.1f|%@|shrink%d:%.0f",
                            btHeight, btWidth, btWeight, btSize, btCenterX, btTopY,
                            prefs[@"BTColorHex"] ?: @"",
                            gShrinkEnabled, gShrinkHeight];
        if (![curKey isEqualToString:lastBTKey]) {
            lastBTKey = curKey;
            UIFont *cf = gHourLabel.font;
            writeLog([NSString stringWithFormat:
                @"[BT-STYLE] on=%d HGHT=%.0f wdth=%.0f wght=%.0f size=%.0f cx=%.3f topY=%.0f color=%@ font=%@ lh=%.1f labelFrame=%@ containerW=%.0f shrink=%d minAxis=%.0f baseGlyphH=%.1f minGlyphH=%.1f renderAxis=%.0f anchor=%@",
                btOn, btHeight, btWidth, btWeight, btSize, btCenterX, btTopY,
                prefs[@"BTColorHex"] ?: @"FFFFFF",
                cf.fontName ?: @"SYSTEM-FALLBACK",
                cf.lineHeight, NSStringFromCGRect(gHourLabel.frame), containerW,
                gShrinkEnabled, gShrinkHeight, gBTBaseGlyphH, gBTMinGlyphH, renderAxis,
                gAnchorView ? NSStringFromCGRect(gAnchorView.bounds) : @"nil"]);
        }
        // 锁屏出现/配置刷新后立即轮询一次（内部有节流，首次 gShrinkLastPoll=0 会执行）
        BTShrinkPoll();
    }

    // —— 日期 / 星期 / 农历（同一设置组，共用总开关与英文开关） ——
    if (!gDateWeekEnabled) {
        // 子开关关闭：隐藏自定义日期 / 星期 / 农历标签，恢复原生日期星期；时间等其它功能不受影响
        gDateLabel.hidden = YES;
        gWeekLabel.hidden = YES;
        gLunarLabel.hidden = YES;
        restoreDateWeekNative();
    } else {
        gDateLabel.hidden = NO;
        gWeekLabel.hidden = NO;

        // 日期 / 星期双段：DateXY=“日期X,日期Y/星期X,星期Y”，DateSizeWeight/DateColorHex/DateFont
        // 同理斜杠双值（前日期 / 后星期）；星期段留空 = 用默认（日期右缘 +20、同 Y）
        NSArray<NSString *> *dwp = splitPair(prefs[@"DateXY"]);
        parseXY(dwp[0], 220, 60, &gDateX, &gDateY);   // 默认 220,60（与面板一致）；日期 X 为文本右边缘，右对齐向左延伸
        if (dwp[1].length) {
            parseXY(dwp[1], gDateX + 20, gDateY, &gWeekX, &gWeekY);   // 星期段填写则用填写值
        } else {
            gWeekX = gDateX + 20; gWeekY = gDateY;                    // 留空 = 星期 X 比日期多 20、Y 相同
        }
        NSArray<NSString *> *dws = splitPair(prefs[@"DateSizeWeight"]);
        parseSizeWeight(dws[0], 18, 4, 4, &gDateS, &gDateW);   // 默认 18,4（与面板一致）
        parseSizeWeight(dws[1], 18, 4, 4, &gWeekS, &gWeekW);
        NSArray<NSString *> *dwf = splitPair(prefs[@"DateFont"]);
        gDateFont = fontForFileWeight(dwf[0].length ? dwf[0] : @"", gDateS, weightValue(gDateW));
        gWeekFont = fontForFileWeight(dwf[1].length ? dwf[1] : @"", gWeekS, weightValue(gWeekW));
        NSArray<NSString *> *dwc = splitPair(prefs[@"DateColorHex"]);
        gDateColor = parseHexColor(dwc[0], prefs, @"Date");
        gWeekColor = parseHexColor(dwc[1], prefs, @"Date");

        // 农历（并入日期日历组，独立样式 key，与日期/星期同口径）：
        // LunarEnabled 开关；LunarXY=X,Y（X 为右边缘，右对齐）；LunarSizeWeight=大小,粗细；
        // LunarColorHex=色号,透明度；LunarFont=字体文件名（由面板“选择字体”写入）。
        gLunarEnabled = (readInt(prefs, @"LunarEnabled", 0) == 1);
        readXY(prefs, @"Lunar", gDateX, gDateY + 26, &gLunarX, &gLunarY);
        readSizeWeight(prefs, @"Lunar", 16, 4, &gLunarS, &gLunarW);
        gLunarFont = resolveLabelFont(prefs, @"Lunar", gLunarS, gLunarW);
        gLunarColor = readHexColor(prefs, @"Lunar");

        // 星期前缀（可自定义，默认“周”；英文时忽略前缀）
        id wp = prefs[@"WeekPrefix"];
        gWeekPrefix = ([wp isKindOfClass:[NSString class]] && [(NSString *)wp length]) ? wp : @"周";

        layoutDateWeekViews(containerW);
    }

    // —— 自定义文本：BigTime 只做锁屏大时间，不渲染自定义文本，直接隐藏 ——
    gCustomText = @"";
    if (gCustomLabel) gCustomLabel.hidden = YES;

    refreshTexts();
    writeLog([NSString stringWithFormat:
        @"[STYLE] BigTime 激活=%ld 日期星期=%d 锁头(x=%.0f,y=%.0f,scale=%.2f)",
        (long)gTimeActive, gDateWeekEnabled, gLockX, gLockY, gLockScale]);
}

// ===================== 定时器（GCD，仅锁屏可见时运行，主线程队列） =====================
static NSInteger gExtraTick = 0;
static void startTimerIfNeeded(void) {
    if (gTimer || !gLockVisible) return;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    // 0.12s 高频：每 tick 只重放已缓存 widget / 锁头指针（轻量、不读盘、不全树遍历），
    // 压住解锁失败状态切换时系统重置 frame 造成的一帧闪回；全树发现新实例与附加元素隐藏降频。
    dispatch_source_set_timer(gTimer,
                             dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                             120 * NSEC_PER_MSEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(gTimer, ^{
        if (!gLockVisible) return;
        refreshTexts();
        NSCalendar *cal = [NSCalendar currentCalendar];
        NSInteger minute = [cal component:NSCalendarUnitMinute fromDate:[NSDate date]];
        if (minute != gLastMinute) {
            gLastMinute = minute;
            refreshTexts();
            dumpAndHideNative();
        }
        // 高频：仅重放缓存指针，把 widget / 锁头位置即时钉回
        replayCachedTracks();
        // 通知/音乐卡片出现/消失检测（内部 0.2s 节流，命中后驱动回缩动画）
        BTShrinkPoll();
        gExtraTick++;
        if (gExtraTick % 4 == 0) {
            // 每 ~0.5s 全树发现新实例并补套偏移
            sweepWidgetViews();
        }
        if (gExtraTick % 4 == 0) {
            // 约每秒兜底隐藏解锁提示 / 电量文字 / 充电大图标（插电时动态出现）
            // （v1.0.0-36：由 %8 提到 %4，缩短充电图标出现后到被覆盖的窗口期）
            hideLockScreenExtras();
        }
        // 诊断：锚点父链仅在“发生变化”时记录（静止不刷屏，避免超长 chain 冲掉封面 EXPAND 事件）；
        // 另每 ~30s 一条轻量心跳，证明定时器存活。
        if (gAnchorView && (++gAnchorTick % 40 == 0)) {
            NSString *chain = describeViewChain(gAnchorView);
            static NSString *lastAnchorChain = nil;
            static NSInteger anchorHeartbeat = 0;
            if (![chain isEqualToString:lastAnchorChain]) {
                lastAnchorChain = chain;
                writeLog([NSString stringWithFormat:@"[ANCHOR-CHG] chain=%@", chain]);
            } else if ((++anchorHeartbeat % 6) == 0) {
                writeLog(@"[ANCHOR-OK] 锚点父链无变化");
            }
        }
    });
    dispatch_resume(gTimer);
}

static void stopTimer(void) {
    if (gTimer) {
        dispatch_source_cancel(gTimer);
        gTimer = nil;
    }
}

// ===================== 锁屏状态 =====================
static void lockScreenDidAppear(NSString *source) {
    BOOL wasHidden = !gLockVisible;
    gLockVisible = YES;
    writeLog([NSString stringWithFormat:@"[APPEAR] source=%@%s", source, wasHidden ? " (was hidden)" : ""]);
    dispatch_async(dispatch_get_main_queue(), ^{
        // 点亮 / 抬起锁屏重新出现：刷新样式并隐藏原生附加元素
        applyStyles();
        dumpAndHideNative();
        hideLockScreenExtras();
        refreshTexts();
        startTimerIfNeeded();
    });
}

static void lockScreenDidDisappear(NSString *source) {
    gLockVisible = NO;
    writeLog([NSString stringWithFormat:@"[DISAPPEAR] source=%@", source]);
    dispatch_async(dispatch_get_main_queue(), ^{
        stopTimer();
        BTShrinkReset();
        gContainer.hidden = YES;
    });
}

// ===================== 偏好变更（Darwin 通知，主线程实时生效） =====================
static void prefsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef userInfo) {
    writeLog(@"[NOTIFY] 设置变更，实时刷新");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (prefEnabled()) {
            registerCustomFonts();
            readWidgetOffsets();
            applyStyles();
            dumpAndHideNative();
            hideLockScreenExtras();
            sweepWidgetViews();
        } else {
            // 总开关关闭：恢复系统原生时间/日期/小组件/锁头/附加元素
            restoreNativeTime();
            restoreDateWeekNative();
            restoreAllWidgetFrames();
            restoreLockScreenExtras();
        }
    });
}

// ===================== hook：原生时间/日期内部子视图隐藏 =====================
// 真机日志（v1.0.0-6）确认 iOS17 真实内部容器。只隐藏这两个子视图；
// 不要对 SBFLockScreenDateView 等整层大容器强制 hidden——挂载点在其子树内，
// 父视图 hidden=YES 会连带整棵子树（含自定义容器）不渲染，导致标签完全不显示。

%hook CSProminentTimeView
static BOOL gTimeRestoring = NO;
- (void)setHidden:(BOOL)hidden {
    // 时间1 开启时才强制隐藏原生时间视图；时间1 关闭 / 总开关关闭：
    // 先主动把容器恢复显示（此前可能被本插件强设 hidden=YES 后系统状态不同步），再放行系统控制
    if (prefEnabled() && gTimeActive != 0) {
        hidden = YES;
        %orig;
    } else {
        if (!gTimeRestoring) {
            gTimeRestoring = YES;
            if ([(UIView *)self isHidden]) [(UIView *)self setHidden:NO];
            gTimeRestoring = NO;
        }
        %orig;
    }
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled() && gTimeActive != 0) {
        [(UIView *)self setHidden:YES];
    } else if (prefEnabled() && !gTimeRestoring) {
        if ([(UIView *)self isHidden]) { gTimeRestoring = YES; [(UIView *)self setHidden:NO]; gTimeRestoring = NO; }
    }
}
%end

%hook CSProminentSubtitleDateView
static BOOL gDateRestoring = NO;
- (void)setHidden:(BOOL)hidden {
    // 日期星期总开关开启时才强制隐藏日期容器；关闭 / 总开关关闭：先恢复容器再放行
    if (prefEnabled() && gDateWeekEnabled) {
        hidden = YES;
        %orig;
    } else {
        if (!gDateRestoring) {
            gDateRestoring = YES;
            if ([(UIView *)self isHidden]) [(UIView *)self setHidden:NO];
            gDateRestoring = NO;
        }
        %orig;
    }
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled() && gDateWeekEnabled) {
        [(UIView *)self setHidden:YES];
    } else if (prefEnabled() && !gDateRestoring) {
        if ([(UIView *)self isHidden]) { gDateRestoring = YES; [(UIView *)self setHidden:NO]; gDateRestoring = NO; }
    }
}
%end

// ===================== hook：原生解锁提示词专用容器（BigTime(9).log 实证两条父链） =====================
// CSTeachableMomentsContainerView：教学提示容器（“向上轻扫以解锁/打开”），frame 0,0 时会被
//   坐标判定误排除，系统重设文本 / 重排后标签会再次显示；在容器自身布局回调内持续强制隐藏。
// CSProminentTextElementView：顶部主提示容器（旧父链 _UIAnimatingLabel），同口径持续隐藏。
// 只隐藏这两个提示专用容器，不碰通知列表、计数指示器与自定义标签。
%hook CSTeachableMomentsContainerView
- (void)setHidden:(BOOL)hidden {
    // 先把参数存入局部变量再 %orig，兼容各版本 logos 对 %orig(字面量) 的解析
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)willMoveToSuperview:(UIView *)newSuperview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

// CSProminentTextElementView：iOS17 真机日志实证（BigTime(4).log）该容器只承载
// “向上轻扫以解锁”提示词与“目前电量xx%”充电文字（_UIAnimatingLabel 直接挂在它下面），
// 不含时间（CSProminentTimeView）也不含日期星期（CSProminentSubtitleDateView）。
// 因此恢复 v48 的容器级无条件隐藏：若按文本条件放行，首帧容器 text 尚未挂载时
// 会显示 0.1s 再被轮询隐藏（v61 闪显根因）；日期星期的恢复由 CSProminentSubtitleDateView
// hook（gDateWeekEnabled 条件）独立负责，不受此处影响。
%hook CSProminentTextElementView
- (void)setHidden:(BOOL)hidden {
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)willMoveToSuperview:(UIView *)newSuperview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

// ===================== hook：充电大图标（参考 lynxtwo CSBatteryChargingView 隐藏电池视图） =====================
// 插电/充电时锁屏中部出现的充电电池大图标：视图级全回调强制隐藏（与提示词容器同模式），
// 电量文字另由 hideLockScreenExtras 的 matchesBatteryPercentText 兜底隐藏。
%hook CSBatteryChargingView
- (void)setHidden:(BOOL)hidden {
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

%hook CSBatteryChargingRingView
- (void)setHidden:(BOOL)hidden {
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

// ===================== hook：系统原生锁屏小组件承载视图 =====================
// 参考插件实证：锁屏 widget/封面卡片承载于 CSProminentEmptyElementView；
// 先 %orig 让系统完成原始布局，再基于系统原始 frame 叠加当前垂直偏移。
// 本插件自定义的时间/日期/星期/文本标签不在此视图内，保持不动。
%hook CSProminentEmptyElementView
// 防闪回核心（参考 AXS Widget）：系统/动画会把 widget 自身 frame 的 y 复位到“无偏移基准”，
// 若我们不做处理，那一帧会先按原生位置渲染、下一轮布局/定时器再拉回修改位置，肉眼可见闪一下。
// 这里在 setFrame: 入口拦截：当系统把 y 设回基准 y 而我们要求偏移时，立即改为 基准 y + offset
// 再交给原实现；只改 y、不碰 x/w/h（X 与宽高始终跟随系统布局），带重入标志防递归。
- (void)setFrame:(CGRect)frame {
    if (ltApplyingWidgetFrame || !prefEnabled() || gWidgetOffset == 0) {
        %orig;
        return;
    }
    NSValue *cached = objc_getAssociatedObject(self, kWidgetOriginalFrameKey);
    if ([cached isKindOfClass:[NSValue class]]) {
        CGRect orig = cached.CGRectValue;
        if (orig.size.width >= 1 && orig.size.height >= 1 &&
            fabs(frame.origin.y - orig.origin.y) < 0.5) {
            CGRect nf = frame;
            nf.origin.y = orig.origin.y + gWidgetOffset;
            ltApplyingWidgetFrame = YES;
            %orig;
            ltApplyingWidgetFrame = NO;
            return;
        }
    }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
- (void)willMoveToSuperview:(UIView *)newSuperview {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
- (void)layoutSubviews {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
// 视图挂载到窗口（亮屏/重建新实例）时立即套用偏移，避免先按系统原位渲染一帧再被 sweep 拉回
- (void)didMoveToWindow {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
%end

// ===================== hook：原生锁头 SBUIProudLockIconView（BigTime(5).log 实证） =====================
// 该视图自身就是锁头宽条容器（内部图形自绘、无子视图），系统每次 layoutSubviews 会按原始约束
// 重置 center/transform；在其自身布局回调内立即重放位置与缩放，避免解锁动画期间闪回原位。
// 高频布局回调内不重读磁盘偏好（参数已由 applyStyles / prefsChanged / 定时器刷新到全局）。
%hook SBUIProudLockIconView
- (void)layoutSubviews {
    %orig;
    if (!prefEnabled()) return;
    applyLockGlyph((UIView *)self);
}
- (void)didMoveToWindow {
    %orig;
    if (!prefEnabled()) return;
    applyLockGlyph((UIView *)self);
}
%end

// ===================== hook：锁屏解锁状态（修复大 X/Y 偏移解锁飞走） =====================
// iOS17 SpringBoard 私有类 SBLockScreenManager 的 setLocked: 在解锁/锁定瞬间调用。
// 解锁（locked=NO）：系统随后播放锁头飞散动画。进入约 1.2s 锁定期并把锁头还原到系统原位
// （期间 layout/sweep 不再套用位置），让飞散动画从原位开始。重新锁定（locked=YES）立即解除锁定期。
// （v52 恢复 v48：已移除 SBUIProudLockIconView setAlpha: 兜底通道，锁头位置恢复 center 移动）
%hook SBLockScreenManager
- (void)setLocked:(BOOL)locked {
    %orig;
    if (!locked) {
        gLockUnlockAnimLockout = YES;
        for (UIView *v in gTrackedLocks) restoreLockGlyph(v);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            gLockUnlockAnimLockout = NO;
        });
    } else {
        gLockUnlockAnimLockout = NO;
    }
}
%end

// ===================== hook：锁屏真实层级容器布局回调 =====================
// 旧四个控制器类在 iOS17 未触发（日志 APPEAR 全是启动兜底）；改用真实视图自身 layoutSubviews
// 作为高频重放时机。回调内只重放已缓存指针（轻量），全树新实例发现交给 0.25s 定时器 sweep，
// 避免每帧遍历整棵窗口树造成掉帧。
%hook CSCoverSheetView
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) replayCachedTracks();
}
%end

%hook SBCoverSheetPositionView
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) replayCachedTracks();
}
%end

%hook CSCoverSheetViewBase
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) replayCachedTracks();
}
%end

// ===================== hook：锁屏控制器布局回调 =====================
// 系统每次布局（亮屏、解锁失败状态切换、通知出现/消失）前后都即时重放已移动视图的位置，
// 避免系统重排把 widget / 锁头先复位到原生位置再被定时器拉回而闪一下。
%hook SBDashBoardViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    lockScreenDidAppear(@"hook:SBDashBoardViewController.viewDidAppear");
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    lockScreenDidDisappear(@"hook:SBDashBoardViewController.viewDidDisappear");
}
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
%end

%hook SBFLockScreenController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    lockScreenDidAppear(@"hook:SBFLockScreenController.viewDidAppear");
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    lockScreenDidDisappear(@"hook:SBFLockScreenController.viewDidDisappear");
}
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
%end

// 参考插件实证的锁屏组合列表 / 通知结构列表控制器，借用其布局回调时机扩大重放覆盖面
// （只触发全局重放，不移动通知列表与计数指示器）
%hook CSCombinedListViewController
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
%end

%hook NCNotificationStructuredListViewController
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) { reapplyTrackedWidgets(); BTShrinkSchedulePoll(); }
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) { reapplyTrackedWidgets(); BTShrinkSchedulePoll(); }
}
%end

// 拖动通知时通知列表自身布局重排（真机日志父链实证 NCNotificationListView 存在）；
// 仅轻量重放已缓存 widget / 锁头指针，不在此移动通知列表与计数指示器。
%hook NCNotificationListView
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) { replayCachedTracks(); BTShrinkSchedulePoll(); }
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) { replayCachedTracks(); BTShrinkSchedulePoll(); }
}
%end

// ===================== 加载入口 =====================
// ===================== 进程级单例锁（双目录防重复注入） =====================
// deb 实体放 /var/jb/Library/MobileSubstrate/DynamicLibraries（dpkg 登记），
// postinst 再复制一份到 NathanLR/ElleKit 实际扫描的 /var/jb/usr/lib/TweakInject。
// 若注入器两个目录都扫描，同一 dylib 会在 SpringBoard 被加载两次，产生两套标签/重复 hook。
// 用 flock 排他锁保证只有第一个实例装配：
//   >=0 已持锁（fd 故意不 close，进程存活期间一直持有，退出时内核自动释放）；
//   -1  锁机制不可用（fail-open，绝不因此阻止加载）；
//   -2  已有另一镜像实例持锁（本实例为重复加载，应直接退出）。
static int ltAcquireSingletonLock(void) {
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

%ctor {
    // 注入铁证：ctor 一进来就用 Foundation 独立写标记文件（不依赖日志句柄/单例锁）。
    // 面板“查看诊断日志”读它判断 dylib 是否真的被 SpringBoard 加载。
    @try {
        NSString *ctorPath = @"/var/mobile/BigTime.ctor";
        NSString *selfPath = @"(unknown)";
        Dl_info info;
        // 取本 dylib 内一个静态函数的地址，dladdr 即可返回该镜像的实际加载路径
        // （不能用 &ctor：%ctor 是 Logos 关键字，源码层无此 C 符号）。
        if (dladdr((void *)&BTFindBuiltinFont, &info) && info.dli_fname) {
            selfPath = [NSString stringWithUTF8String:info.dli_fname];
        }
        NSString *mark = [NSString stringWithFormat:
            @"time=%@\nproc=%@\npid=%d\nselfPath=%@\n",
            [NSDate date], [[NSProcessInfo processInfo] processName], getpid(), selfPath];
        [mark writeToFile:ctorPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        chmod("/var/mobile/BigTime.ctor", 0666);
    } @catch (__unused NSException *e) {}

    int ltLockState = ltAcquireSingletonLock();
    if (ltLockState == -2) {
        // 双目录重复加载：不写启动头、不装配，避免双标签/重复 hook。
        return;
    }
    writeLog(@"BigTime 已加载（iOS17 nathanlr rootless）");
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{ registerCustomFonts(); });
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                         NULL, &prefsChanged,
                                         (__bridge CFStringRef)kPrefsChangedNotification,
                                         NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        // 候选锁屏通知（真机诊断后按实际可用名称裁剪）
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
        for (NSString *n in appearNames)
            [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil
                                                                queue:[NSOperationQueue mainQueue]
                                                           usingBlock:^(NSNotification *note) { lockScreenDidAppear([NSString stringWithFormat:@"notify:%@", n]); }];
        for (NSString *n in disappearNames)
            [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil
                                                                queue:[NSOperationQueue mainQueue]
                                                           usingBlock:^(NSNotification *note) { lockScreenDidDisappear([NSString stringWithFormat:@"notify:%@", n]); }];

        // 启动兜底：SpringBoard 视图树就绪后多次尝试挂载
        for (NSNumber *d in @[@1.0, @2.5, @5.0, @9.0]) {
            NSString *src = [NSString stringWithFormat:@"boot-%.1fs", d.doubleValue];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ lockScreenDidAppear(src); });
        }
    }
}
