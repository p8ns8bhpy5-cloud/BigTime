//
//  BTFontEngine.m
//

#import "BTFontEngine.h"
#import <objc/runtime.h>
#import <sys/stat.h>

static NSString *const kBTFontsDir = @"/var/mobile/BigTime/Fonts";
static NSString *const kBTBuiltinFontName = @"axs66.otf";

@interface BTFontEngine ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *psNameMap; // 文件名 -> PS名
@property (nonatomic, strong) NSMutableSet<NSString *> *registeredPaths;
@property (nonatomic, strong) NSCache<NSString *, UIFont *> *fontCache;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation BTFontEngine

+ (instancetype)shared {
    static BTFontEngine *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[BTFontEngine alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _fontsDir = kBTFontsDir;
        _builtinFontName = kBTBuiltinFontName;
        _psNameMap = [NSMutableDictionary dictionary];
        _registeredPaths = [NSMutableSet set];
        _fontCache = [[NSCache alloc] init];
        _queue = dispatch_queue_create("com.xiaoyu.bigtime.font", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

#pragma mark - 路径

- (NSString *)pathForFontFile:(NSString *)fileName {
    NSString *name = fileName.length ? fileName : kBTBuiltinFontName;
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1) 用户字体库
    NSString *user = [kBTFontsDir stringByAppendingPathComponent:name];
    if ([fm fileExistsAtPath:user]) return user;

    // 2) 内置字体：deb 安装在 DynamicLibraries，与 dylib 同目录；兼容 /var/jb 前缀
    NSArray<NSString *> *candidates = @[
        [@"/var/jb/Library/MobileSubstrate/DynamicLibraries" stringByAppendingPathComponent:name],
        [@"/Library/MobileSubstrate/DynamicLibraries" stringByAppendingPathComponent:name],
        [@"/var/jb/Library/PreferenceBundles/BigTimePrefs.bundle" stringByAppendingPathComponent:name],
        [@"/Library/PreferenceBundles/BigTimePrefs.bundle" stringByAppendingPathComponent:name],
    ];
    for (NSString *p in candidates) {
        if ([fm fileExistsAtPath:p]) return p;
    }
    return nil;
}

#pragma mark - 注册（CTFontManager，进程内一次）

- (NSDictionary<NSString *, NSString *> *)registerAllFonts {
    __block NSDictionary *result = nil;
    dispatch_sync(self.queue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:kBTFontsDir]) {
            [fm createDirectoryAtPath:kBTFontsDir withIntermediateDirectories:YES
                          attributes:@{NSFilePosixPermissions: @0777} error:nil];
        }

        // 先确保内置字体已复制到字体库（面板可见、可选择）
        NSString *builtinDst = [kBTFontsDir stringByAppendingPathComponent:kBTBuiltinFontName];
        if (![fm fileExistsAtPath:builtinDst]) {
            NSString *src = [self pathForFontFile:kBTBuiltinFontName];
            if (src) {
                NSError *err = nil;
                [fm copyItemAtPath:src toPath:builtinDst error:&err];
                if (!err) chmod(builtinDst.fileSystemRepresentation, 0666);
            }
        }

        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:kBTFontsDir error:nil] ?: @[];
        NSMutableDictionary *map = [NSMutableDictionary dictionary];
        for (NSString *name in files) {
            NSString *lower = name.lowercaseString;
            if (!([lower hasSuffix:@".ttf"] || [lower hasSuffix:@".otf"] || [lower hasSuffix:@".ttc"])) continue;
            NSString *path = [kBTFontsDir stringByAppendingPathComponent:name];
            NSURL *url = [NSURL fileURLWithPath:path];

            if (![self.registeredPaths containsObject:path]) {
                CFErrorRef err = NULL;
                Boolean ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url,
                                                             kCTFontManagerScopeProcess, &err);
                if (ok) {
                    [self.registeredPaths addObject:path];
                } else if (err) {
                    CFRelease(err);
                }
            }

            // 读 PostScript 名（用于 fontWithName 兜底）
            NSDictionary *attrs = @{(__bridge NSString *)kCTFontURLAttribute: url};
            CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
            if (desc) {
                CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
                if (ct) {
                    CFStringRef ps = CTFontCopyPostScriptName(ct);
                    if (ps) {
                        map[name] = (__bridge NSString *)ps;
                        CFRelease(ps);
                    }
                    CFRelease(ct);
                }
                CFRelease(desc);
            }
        }
        self.psNameMap = map;
        result = [map copy];
    });
    return result;
}

#pragma mark - 可变字体变体

// 读取某字体的可变轴：返回 轴tag(4字符) -> @{min,max,def,id}
- (NSDictionary<NSString *, NSDictionary *> *)axesForFontPath:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGDataProviderRef provider = CGDataProviderCreateWithURL((__bridge CFURLRef)url);
    if (!provider) return @{};
    CGFontRef cg = CGFontCreateWithDataProvider(provider);
    CGDataProviderRelease(provider);
    if (!cg) return @{};

    CTFontRef base = CTFontCreateWithGraphicsFont(cg, 40.0, NULL, NULL);
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (base) {
        CFArrayRef axes = CTFontCopyVariationAxes(base);
        if (axes) {
            for (CFIndex i = 0; i < CFArrayGetCount(axes); i++) {
                CFDictionaryRef axis = CFArrayGetValueAtIndex(axes, i);
                if (!axis) continue;
                NSNumber *ident = CFDictionaryGetValue(axis, kCTFontVariationAxisIdentifierKey);
                NSNumber *minV = CFDictionaryGetValue(axis, kCTFontVariationAxisMinimumValueKey);
                NSNumber *maxV = CFDictionaryGetValue(axis, kCTFontVariationAxisMaximumValueKey);
                NSNumber *defV = CFDictionaryGetValue(axis, kCTFontVariationAxisDefaultValueKey);
                CFStringRef nameRef = CFDictionaryGetValue(axis, kCTFontVariationAxisNameKey);
                NSString *axisName = nameRef ? (__bridge NSString *)nameRef : @"";

                // 优先按轴名匹配，其次按 identifier 解 4 字符 tag
                NSString *key = nil;
                NSString *lower = axisName.lowercaseString;
                if ([lower containsString:@"height"] || [lower containsString:@"hght"]) key = @"height";
                else if ([lower containsString:@"width"] || [lower containsString:@"wdth"]) key = @"width";
                else if ([lower containsString:@"weight"] || [lower containsString:@"wght"]) key = @"weight";
                else if ([lower containsString:@"soft"]) key = @"softness";

                if (!key && ident) {
                    uint32_t tag = (uint32_t)ident.unsignedIntValue;
                    char be[5] = { (tag >> 24) & 0xff, (tag >> 16) & 0xff, (tag >> 8) & 0xff, tag & 0xff, 0 };
                    NSString *t = [NSString stringWithUTF8String:be].lowercaseString;
                    if ([t isEqualToString:@"hght"]) key = @"height";
                    else if ([t isEqualToString:@"wdth"]) key = @"width";
                    else if ([t isEqualToString:@"wght"]) key = @"weight";
                    else if ([t isEqualToString:@"soft"]) key = @"softness";
                }
                if (key && ident) {
                    out[key] = @{
                        @"id": ident,
                        @"min": minV ?: @0,
                        @"max": maxV ?: @100,
                        @"def": defV ?: @100,
                    };
                }
            }
            CFRelease(axes);
        }
        CFRelease(base);
    }
    CGFontRelease(cg);
    return [out copy];
}

- (UIFont *)fontForFile:(NSString *)fileName
                   size:(CGFloat)size
             heightAxis:(double)heightAxis
              widthAxis:(double)widthAxis
             weightAxis:(double)weightAxis {
    if (size <= 0) size = 84.0;
    NSString *name = fileName.length ? fileName : kBTBuiltinFontName;

    // 缓存 key（轴取整，避免动画高频产生大量实例）
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%.1f|%.0f|%.0f|%.0f",
                          name, size, round(heightAxis), round(widthAxis), round(weightAxis)];
    UIFont *cached = [self.fontCache objectForKey:cacheKey];
    if (cached) return cached;

    NSString *path = [self pathForFontFile:name];
    if (!path) {
        // 字体文件找不到：回退系统粗体，保证不崩
        UIFont *fb = [UIFont systemFontOfSize:size weight:UIFontWeightBold];
        return fb;
    }

    NSDictionary *axes = [self axesForFontPath:path];

    // 用 CGFont + 变体 descriptor 构造 CTFont，再桥接 UIFont
    CGDataProviderRef provider = CGDataProviderCreateWithFilename(path.fileSystemRepresentation);
    if (!provider) return [UIFont systemFontOfSize:size weight:UIFontWeightBold];
    CGFontRef cg = CGFontCreateWithDataProvider(provider);
    CGDataProviderRelease(provider);
    if (!cg) return [UIFont systemFontOfSize:size weight:UIFontWeightBold];

    NSMutableDictionary *variations = [NSMutableDictionary dictionary];
    void (^addAxis)(NSString *, double) = ^(NSString *key, double value) {
        NSDictionary *info = axes[key];
        if (!info) return;
        NSNumber *ident = info[@"id"];
        double lo = [info[@"min"] doubleValue];
        double hi = [info[@"max"] doubleValue];
        double v = value;
        if (v < lo) v = lo;
        if (v > hi) v = hi;
        variations[ident] = @(v);
    };
    addAxis(@"height", heightAxis);
    addAxis(@"width", widthAxis);
    addAxis(@"weight", weightAxis);

    CTFontRef ct = NULL;
    if (variations.count) {
        NSDictionary *descAttrs = @{ (id)kCTFontVariationAttribute: variations };
        CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)descAttrs);
        if (desc) {
            ct = CTFontCreateWithGraphicsFont(cg, size, NULL, desc);
            CFRelease(desc);
        }
    }
    if (!ct) ct = CTFontCreateWithGraphicsFont(cg, size, NULL, NULL);
    CGFontRelease(cg);

    UIFont *uiFont = nil;
    if (ct) {
        CTFontDescriptorRef fd = CTFontCopyFontDescriptor(ct);
        if (fd) {
            uiFont = [UIFont fontWithDescriptor:(__bridge UIFontDescriptor *)fd size:size];
            CFRelease(fd);
        }
        if (!uiFont) {
            NSString *ps = (__bridge_transfer NSString *)CTFontCopyPostScriptName(ct);
            if (ps) uiFont = [UIFont fontWithName:ps size:size];
        }
        CFRelease(ct);
    }
    if (!uiFont) uiFont = [UIFont systemFontOfSize:size weight:UIFontWeightBold];

    [self.fontCache setObject:uiFont forKey:cacheKey];
    return uiFont;
}

@end
