//
//  XYBTFontEngine.m
//

#import "XYBTFontEngine.h"
#import "XYBTConfig.h"
#import <sys/stat.h>

@interface XYBTFontRequest ()
@end

@implementation XYBTFontRequest
@end

@interface XYBTFontMetrics ()
@end

@implementation XYBTFontMetrics
@end

@interface XYBTFontEngine ()
@property (nonatomic, strong) NSCache<NSString *, id> *cgFontCache;   // fileName -> CGFontRef(包装)
@property (nonatomic, strong) NSCache<NSString *, id> *ctFontCache;   // key -> CTFontRef(包装)
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *axesCache;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation XYBTFontEngine

+ (instancetype)shared {
    static XYBTFontEngine *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[XYBTFontEngine alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _cgFontCache = [[NSCache alloc] init];
        _ctFontCache = [[NSCache alloc] init];
        _axesCache = [NSMutableDictionary dictionary];
        _queue = dispatch_queue_create("com.xiaoyu.bigtime.fontengine", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

#pragma mark - 路径解析

- (NSString *)resolvedFontPathForFileName:(NSString *)fileName {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *name = fileName.length ? fileName : XYBTBuiltinFontName;

    // 1) 用户字体库（面板导入）
    NSString *userPath = [XYBTFontsDir stringByAppendingPathComponent:name];
    if ([fm fileExistsAtPath:userPath]) return userPath;

    // 2) 内置字体：deb 安装在 DynamicLibraries 目录，资源与 dylib 同目录；
    //    同时兼容 /Library/PreferenceBundles 与 /var/jb 前缀。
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

- (void)ensureBuiltinFontInstalled {
    // 首次启动把内置 axs66.otf 复制到用户字体库，方便用户在面板里直接看到/选择，
    // 也保证字体库目录存在（postinst 已建目录，这里兜底）。
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:XYBTFontsDir]) {
        [fm createDirectoryAtPath:XYBTFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    NSString *dst = [XYBTFontsDir stringByAppendingPathComponent:XYBTBuiltinFontName];
    if ([fm fileExistsAtPath:dst]) return;
    NSString *src = [self resolvedFontPathForFileName:XYBTBuiltinFontName];
    if (!src) return;
    NSError *err = nil;
    [fm copyItemAtPath:src toPath:dst error:&err];
    if (!err) chmod(dst.fileSystemRepresentation, 0666);
}

#pragma mark - CGFont 加载

- (CGFontRef)cgFontForFileName:(NSString *)fileName {
    NSString *name = fileName.length ? fileName : XYBTBuiltinFontName;
    __block CGFontRef result = NULL;
    dispatch_sync(self.queue, ^{
        CGFontRef cached = (__bridge CGFontRef)[self.cgFontCache objectForKey:name];
        if (cached) { result = cached; return; }

        NSString *path = [self resolvedFontPathForFileName:name];
        if (!path) return;
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) return;
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        if (!provider) return;
        CGFontRef font = CGFontCreateWithDataProvider(provider);
        CGDataProviderRelease(provider);
        if (font) {
            // NSCache 持有 bridged 对象；CGFontRef 是 CFType，用 CFBriding 让 ARC 管理。
            [self.cgFontCache setObject:(__bridge id)font forKey:name];
            result = font; // 调用方通过返回值获得，调用方不 release（CF_RETURNS_NOT_RETAINED 语义）
        }
    });
    return result;
}

#pragma mark - 轴发现（运行时动态读，不硬编码 tag）

- (NSDictionary<NSString *, NSDictionary *> *)axesForFileName:(NSString *)fileName {
    NSString *name = fileName.length ? fileName : XYBTBuiltinFontName;
    @synchronized (self.axesCache) {
        NSDictionary *cached = self.axesCache[name];
        if (cached) return cached;
    }

    CGFontRef cg = [self cgFontForFileName:name];
    if (!cg) return @{};
    CTFontRef base = CTFontCreateWithGraphicsFont(cg, 40.0, NULL, NULL);
    if (!base) return @{};

    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    CFArrayRef axes = CTFontCopyVariationAxes(base);
    if (axes) {
        for (CFIndex i = 0; i < CFArrayGetCount(axes); i++) {
            CFDictionaryRef axis = CFArrayGetValueAtIndex(axes, i);
            if (!axis) continue;
            NSNumber *ident = CFDictionaryGetValue(axis, kCTFontVariationAxisIdentifierKey);
            NSNumber *minV = CFDictionaryGetValue(axis, kCTFontVariationAxisMinimumValueKey);
            NSNumber *maxV = CFDictionaryGetValue(axis, kCTFontVariationAxisMaximumValueKey);
            CFStringRef nameRef = CFDictionaryGetValue(axis, kCTFontVariationAxisNameKey);
            NSString *axisName = nameRef ? (__bridge NSString *)nameRef : @"";

            // 先按轴名匹配（weight/wght、width/wdth、height/hght、soft），
            // 匹配不到再把 identifier 解成 4 字符标签兜底。
            NSString *key = nil;
            NSString *lower = axisName.lowercaseString;
            if ([lower containsString:@"weight"] || [lower containsString:@"wght"]) key = @"weight";
            else if ([lower containsString:@"width"] || [lower containsString:@"wdth"]) key = @"width";
            else if ([lower containsString:@"height"] || [lower containsString:@"hght"]) key = @"height";
            else if ([lower containsString:@"soft"] || [lower containsString:@"sftn"]) key = @"softness";

            if (!key && ident) {
                uint32_t tag = (uint32_t)ident.unsignedIntValue;
                // identifier 通常是 4 字符标签的大端打包；尝试大端/小端两种解码。
                char be[5] = { (tag >> 24) & 0xff, (tag >> 16) & 0xff, (tag >> 8) & 0xff, tag & 0xff, 0 };
                char le[5] = { tag & 0xff, (tag >> 8) & 0xff, (tag >> 16) & 0xff, (tag >> 24) & 0xff, 0 };
                NSString *beStr = [NSString stringWithUTF8String:be];
                NSString *leStr = [NSString stringWithUTF8String:le];
                NSString *tagStr = nil;
                if ([beStr respondsToSelector:@selector(length)] &&
                    [[beStr stringByTrimmingCharactersInSet:[NSCharacterSet controlCharacterSet]] length] == 4)
                    tagStr = beStr;
                else if ([[leStr stringByTrimmingCharactersInSet:[NSCharacterSet controlCharacterSet]] length] == 4)
                    tagStr = leStr;
                if (tagStr) {
                    NSString *t = tagStr.lowercaseString;
                    if ([t isEqualToString:@"wght"]) key = @"weight";
                    else if ([t isEqualToString:@"wdth"]) key = @"width";
                    else if ([t isEqualToString:@"hght"] || [t isEqualToString:@"hght"]) key = @"height";
                    else if ([t isEqualToString:@"sftn"] || [t isEqualToString:@"soft"]) key = @"softness";
                }
            }

            if (key && ident) {
                out[key] = @{
                    @"id": ident,
                    @"min": minV ?: @0,
                    @"max": maxV ?: @100,
                    @"name": axisName ?: @"",
                };
            }
        }
        CFRelease(axes);
    }
    CFRelease(base);

    @synchronized (self.axesCache) {
        self.axesCache[name] = [out copy];
    }
    return [out copy];
}

#pragma mark - 变体字体构造 + 缓存

- (CTFontRef)fontForRequest:(XYBTFontRequest *)request {
    NSString *name = request.fontFileName.length ? request.fontFileName : XYBTBuiltinFontName;
    CGFloat size = request.pointSize > 0 ? request.pointSize : 40.0;

    // 高度轴按 1 取整（该轴是动画高频变化轴，取整减少变体实例数量）。
    double h = round(request.heightAxis);
    double w = request.widthAxis;
    double wt = request.weightAxis;

    NSString *cacheKey = [NSString stringWithFormat:@"%@|%.2f|%.0f|%.1f|%.0f",
                          name, size, h, w, wt];
    CTFontRef cached = (__bridge CTFontRef)[self.ctFontCache objectForKey:cacheKey];
    if (cached) return cached;

    CGFontRef cg = [self cgFontForFileName:name];
    if (!cg) return NULL;

    NSDictionary *axes = [self axesForFileName:name];
    NSMutableDictionary *variations = [NSMutableDictionary dictionary];

    void (^addAxis)(NSString *, double) = ^(NSString *key, double value) {
        NSDictionary *info = axes[key];
        if (!info) return; // 缺轴直接省略
        NSNumber *ident = info[@"id"];
        double lo = [info[@"min"] doubleValue];
        double hi = [info[@"max"] doubleValue];
        double v = value;
        if (v < lo) v = lo;
        if (v > hi) v = hi;
        variations[ident] = @(v);
    };
    addAxis(@"height", h);
    addAxis(@"width", w);
    addAxis(@"weight", wt);

    CTFontRef font = NULL;
    if (variations.count) {
        NSDictionary *descAttrs = @{
            (id)kCTFontVariationAttribute: variations,
        };
        CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)descAttrs);
        if (desc) {
            font = CTFontCreateWithGraphicsFont(cg, size, NULL, desc);
            CFRelease(desc);
        }
    }
    if (!font) {
        // 回退：无变体或 descriptor 失败时用基础字体。
        font = CTFontCreateWithGraphicsFont(cg, size, NULL, NULL);
    }
    if (font) {
        [self.ctFontCache setObject:(__bridge id)font forKey:cacheKey];
    }
    return font; // 调用方不 release（缓存持有）；若需独立持有请 CFRetain。
}

#pragma mark - 度量

- (XYBTFontMetrics *)metricsForText:(NSString *)text font:(CTFontRef)font {
    XYBTFontMetrics *m = [[XYBTFontMetrics alloc] init];
    if (!font || text.length == 0) return m;

    CFAttributedStringRef attr = CFAttributedStringCreate(
        NULL, (__bridge CFStringRef)text,
        (__bridge CFDictionaryRef)@{(id)kCTFontAttributeName: (__bridge id)font});
    if (!attr) return m;
    CTLineRef line = CTLineCreateWithAttributedString(attr);
    if (line) {
        CGFloat ascent = 0, descent = 0, leading = 0;
        m.width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        m.ascent = ascent;
        m.descent = descent;
        m.leading = leading;

        // 实际字形 descent（部分可变字体字形下伸超过度量 descent，避免 baseline 为负被裁剪）。
        CGRect glyphBounds = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
        if (glyphBounds.size.height > 0) {
            CGFloat glyphDescent = -glyphBounds.origin.y;
            if (glyphDescent > m.descent) m.glyphDescent = glyphDescent;
        }
        CFRelease(line);
    }
    CFRelease(attr);
    return m;
}

@end
