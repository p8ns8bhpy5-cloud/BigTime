//
//  BigTimePrefsRootListController.m
//  设置面板：写入偏好 plist 后发 Darwin 通知，SpringBoard 端主线程实时生效
//  v110：
//   - 移除锁屏快捷键（手电筒/相机/背景）与“农历替换运营商”
//   - 农历并入日期日历组，独立位置/字号/粗细/颜色/字体（Lunar* 键）
//   - 字体改为“导入字体（文件 App）+ 选择字体（自动枚举 /var/mobile/BigTime/Fonts）”
//

#import "BigTimePrefsRootListController.h"
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSListController.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist";
static NSString *const kFontsDir  = @"/var/mobile/BigTime/Fonts";
static NSString *const kPrefsChangedNotification = @"com.xiaoyu.bigtime.prefschanged";

// —— 双值编辑框分隔符保护（swizzle UITextField 编辑路径）——
// 位置/字号/颜色等输入框中的 “,” 与 “/” 可以复制但不能删除，
// 防止改数值时误删分隔符；全选整体替换仍允许（用户主动重填）。

static BOOL LTIsSepChar(unichar c) {
    return c == ',' || c == '/' || c == 0xFF0C;   // 半角/全角逗号、斜杠
}

static BOOL LTRangeContainsSep(NSString *text, NSRange range) {
    NSUInteger loc = range.location;
    NSUInteger len = range.length;
    if (loc + len > text.length) return NO;
    for (NSUInteger i = loc; i < loc + len; i++) {
        if (LTIsSepChar([text characterAtIndex:i])) return YES;
    }
    return NO;
}

static BOOL LTIsGuardedField(UITextField *tf) {
    UIView *v = tf;
    while (v) {
        if ([NSStringFromClass([v class]) isEqualToString:@"PSEditTextCell"]) return YES;
        v = v.superview;
    }
    NSString *t = tf.text ?: @"";
    return t.length >= 2 && ([t containsString:@","] || [t containsString:@"/"]);
}

static void LTTSwizzle(Class cls, SEL orig, SEL repl) {
    Method m1 = class_getInstanceMethod(cls, orig);
    Method m2 = class_getInstanceMethod(cls, repl);
    if (m1 && m2) method_exchangeImplementations(m1, m2);
}

@interface UITextField (BigTimeSepGuard)
@end

@implementation UITextField (BigTimeSepGuard)

- (void)LTT_deleteBackward {
    if (LTIsGuardedField(self)) {
        UITextRange *sel = self.selectedTextRange;
        NSString *text = self.text ?: @"";
        NSInteger pos = sel ? [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start] : 0;
        NSInteger len = sel ? [self offsetFromPosition:sel.start toPosition:sel.end] : 0;
        if (len > 0) {
            NSRange r = NSMakeRange(pos, len);
            if (!(pos == 0 && len == (NSInteger)text.length) && LTRangeContainsSep(text, r)) return;
        } else {
            if (pos > 0 && pos <= (NSInteger)text.length && LTIsSepChar([text characterAtIndex:pos - 1])) return;
        }
    }
    [self LTT_deleteBackward];
}

- (void)LTT_replaceRange:(UITextRange *)range withText:(NSString *)text {
    if (LTIsGuardedField(self)) {
        NSString *full = self.text ?: @"";
        NSInteger loc = [self offsetFromPosition:self.beginningOfDocument toPosition:range.start];
        NSInteger len = [self offsetFromPosition:range.start toPosition:range.end];
        NSRange r = NSMakeRange(loc, len);
        BOOL fullReplace = (loc == 0 && len == (NSInteger)full.length && text.length > 0);
        if (!fullReplace && LTRangeContainsSep(full, r)) return;
    }
    [self LTT_replaceRange:range withText:text];
}

- (void)LTT_insertText:(NSString *)text {
    if (LTIsGuardedField(self)) {
        UITextRange *sel = self.selectedTextRange;
        if (sel) {
            NSString *full = self.text ?: @"";
            NSInteger loc = [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start];
            NSInteger len = [self offsetFromPosition:sel.start toPosition:sel.end];
            if (len > 0) {
                NSRange r = NSMakeRange(loc, len);
                BOOL fullReplace = (loc == 0 && len == (NSInteger)full.length);
                if (!fullReplace && LTRangeContainsSep(full, r)) return;
            }
        }
    }
    [self LTT_insertText:text];
}

- (void)LTT_cut:(id)sender {
    if (LTIsGuardedField(self)) {
        UITextRange *sel = self.selectedTextRange;
        if (sel) {
            NSString *full = self.text ?: @"";
            NSInteger loc = [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start];
            NSInteger len = [self offsetFromPosition:sel.start toPosition:sel.end];
            if (len > 0) {
                NSRange r = NSMakeRange(loc, len);
                if (!(loc == 0 && len == (NSInteger)full.length) && LTRangeContainsSep(full, r)) return;
            }
        }
    }
    [self LTT_cut:sender];
}

@end

@interface BigTimePrefsRootListController () <UIDocumentPickerDelegate>
@end

@implementation BigTimePrefsRootListController

+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [UITextField class];
        LTTSwizzle(cls, @selector(deleteBackward), @selector(LTT_deleteBackward));
        LTTSwizzle(cls, @selector(replaceRange:withText:), @selector(LTT_replaceRange:withText:));
        LTTSwizzle(cls, @selector(insertText:), @selector(LTT_insertText:));
        LTTSwizzle(cls, @selector(cut:), @selector(LTT_cut:));
    });
}

#pragma mark - 偏好读写

- (NSMutableArray *)specifiers {
    _specifiers = [self loadSpecifiersFromPlistName:@"BigTimeRoot" target:self];
    // 确保自定义字体目录存在，用户可直接用 Filza 放入 ttf/otf/ttc
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    // 显式绑定按钮 target/action（兜底：不依赖 plist 解析差异，保证“选择/导入/刷新”可点）
    [self lt_bindFontActions];
    // 给“选择字体”按钮动态追加当前已选字体名
    [self lt_refreshFontButtonTitles];
    return _specifiers;
}

// 遍历所有带 action 的按钮 specifier，确保 target=self 且 action 已正确绑定
- (void)lt_bindFontActions {
    for (PSSpecifier *spec in _specifiers) {
        SEL sel = spec->action;
        if (!sel) {
            NSString *name = [spec propertyForKey:@"action"];
            if ([name isKindOfClass:[NSString class]] && name.length)
                sel = NSSelectorFromString(name);
        }
        if (sel && [self respondsToSelector:sel]) {
            spec.target = self;
            spec->action = sel;
        }
    }
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    id v = prefs[key];
    if (v == nil) v = [specifier propertyForKey:@"default"];
    return v;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];

    NSMutableDictionary *prefs =
        [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];
    [prefs setObject:value forKey:key];

    // 时间1 拆分联动：打开开关 → 位置/字号/颜色/字体自动补双值；关闭 → 去掉 / 后面的分钟段
    if ([key isEqualToString:@"TimeSplit"]) {
        if ([value boolValue]) {
            [self linkSplitPairXY:prefs];
            [self linkSplitPairSame:prefs key:@"TimeSizeWeight"];
            [self linkSplitPairSame:prefs key:@"TimeColorHex"];
            [self linkSplitFont:prefs];
        } else {
            [self unlinkSplitPair:prefs key:@"TimeXY"];
            [self unlinkSplitPair:prefs key:@"TimeSizeWeight"];
            [self unlinkSplitPair:prefs key:@"TimeColorHex"];
            [self unlinkSplitPair:prefs key:@"TimeFont"];
        }
    }

    [prefs writeToFile:kPrefsPath atomically:YES];
    [self lt_postChanged];
    [self reloadSpecifiers];
}

- (void)linkSplitPairXY:(NSMutableDictionary *)prefs {
    NSString *raw = [prefs objectForKey:@"TimeXY"];
    if (![raw isKindOfClass:[NSString class]] || !raw.length) raw = @"100,60";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;
    NSString *clock = [parts.firstObject stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *xy = [clock componentsSeparatedByString:@","];
    CGFloat x = 100, y = 60;
    if (xy.count >= 1) x = [xy[0] doubleValue];
    if (xy.count >= 2) y = [xy[1] doubleValue];
    NSString *min = [NSString stringWithFormat:@"%.0f,%.0f", x + 25, y];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", clock, min] forKey:@"TimeXY"];
}

- (void)linkSplitPairSame:(NSMutableDictionary *)prefs key:(NSString *)key {
    NSString *raw = [prefs objectForKey:key];
    if (![raw isKindOfClass:[NSString class]] || !raw.length)
        raw = ([key isEqualToString:@"TimeSizeWeight"]) ? @"18,4" : @"FFFFFF,100";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;
    NSString *v = [parts.firstObject stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", v, v] forKey:key];
}

- (void)linkSplitFont:(NSMutableDictionary *)prefs {
    NSString *raw = [prefs objectForKey:@"TimeFont"];
    if (![raw isKindOfClass:[NSString class]]) raw = @"";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;
    NSString *v = [parts.firstObject stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", v, v] forKey:@"TimeFont"];
}

- (void)unlinkSplitPair:(NSMutableDictionary *)prefs key:(NSString *)key {
    NSString *raw = [prefs objectForKey:key];
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return;
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count < 2) return;
    [prefs setObject:parts.firstObject forKey:key];
}

#pragma mark - 字体库枚举 / 导入 / 选择

// 枚举字体目录下全部 ttf/otf/ttc（按文件名排序）
- (NSArray<NSString *> *)lt_listFontFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:kFontsDir error:nil] ?: @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in files) {
        NSString *lower = name.lowercaseString;
        if ([lower hasSuffix:@".ttf"] || [lower hasSuffix:@".otf"] || [lower hasSuffix:@".ttc"]) {
            [out addObject:name];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

// 读取某字体 key 某一段当前值（segment<0 表示单段 key）
- (NSString *)lt_fontValueForKey:(NSString *)key segment:(NSInteger)segment {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    NSString *raw = prefs[key];
    if (![raw isKindOfClass:[NSString class]]) raw = @"";
    if (segment < 0) return raw;
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (segment < (NSInteger)parts.count) {
        return [parts[segment] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return @"";
}

// 写回某字体 key 的某一段（segment<0 整键覆盖；否则保留其它段）
- (void)lt_writeFontValue:(NSString *)value forKey:(NSString *)key segment:(NSInteger)segment {
    NSMutableDictionary *prefs =
        [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];
    if (segment < 0) {
        prefs[key] = value ?: @"";
    } else {
        NSString *raw = [prefs[key] isKindOfClass:[NSString class]] ? prefs[key] : @"";
        NSMutableArray<NSString *> *parts =
            [[raw componentsSeparatedByString:@"/"] mutableCopy] ?: [NSMutableArray array];
        while ((NSInteger)parts.count <= segment) [parts addObject:@""];
        parts[segment] = value ?: @"";
        prefs[key] = [parts componentsJoinedByString:@"/"];
    }
    [prefs writeToFile:kPrefsPath atomically:YES];
}

- (void)lt_postChanged {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kPrefsChangedNotification,
                                         NULL, NULL, YES);
}

// 给所有“选择字体”按钮的标题追加当前值，便于一眼看到生效字体
- (void)lt_refreshFontButtonTitles {
    for (PSSpecifier *spec in _specifiers) {
        NSString *key = [spec propertyForKey:@"fontKey"];
        if (!key.length) continue;
        NSInteger seg = [[spec propertyForKey:@"fontSegment"] integerValue];
        NSString *cur = [self lt_fontValueForKey:key segment:seg];
        NSString *base = [spec propertyForKey:@"label"] ?: @"选择字体";
        NSRange r = [base rangeOfString:@"（当前："];
        if (r.location != NSNotFound) base = [base substringToIndex:r.location];
        NSString *shown = cur.length ? cur : @"系统默认";
        [spec setProperty:[NSString stringWithFormat:@"%@（当前：%@）", base, shown]
                   forKey:@"label"];
    }
}

// 从 action sender（PSSpecifier 或 PSButtonCell）解析出 specifier
- (PSSpecifier *)lt_specifierFromSender:(id)sender {
    if ([sender isKindOfClass:[PSSpecifier class]]) return sender;
    if ([sender isKindOfClass:[UIView class]]) {
        UIView *cell = (UIView *)sender;
        while (cell && ![cell isKindOfClass:[UITableViewCell class]]) cell = cell.superview;
        if (cell) {
            NSIndexPath *ip = [self.table indexPathForCell:(UITableViewCell *)cell];
            if (ip) return [self specifierAtIndexPath:ip];
        }
    }
    return nil;
}

#pragma mark - 选择字体（actionSheet 枚举字体目录）

- (void)lt_pickFont:(id)sender {
    PSSpecifier *spec = [self lt_specifierFromSender:sender];
    NSString *key = [spec propertyForKey:@"fontKey"];
    if (!key.length) return;
    NSInteger seg = [[spec propertyForKey:@"fontSegment"] integerValue];

    NSArray<NSString *> *fonts = [self lt_listFontFiles];
    UIAlertController *ac =
        [UIAlertController alertControllerWithTitle:@"选择字体"
                                            message:[NSString stringWithFormat:@"字体库共 %lu 个字体",
                                                     (unsigned long)fonts.count]
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    [ac addAction:[UIAlertAction actionWithTitle:@"系统默认字体"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        [self lt_writeFontValue:@"" forKey:key segment:seg];
        [self lt_postChanged];
        [self reloadSpecifiers];
    }]];

    for (NSString *name in fonts) {
        NSString *title = [name stringByDeletingPathExtension];
        [ac addAction:[UIAlertAction actionWithTitle:title
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
            [self lt_writeFontValue:name forKey:key segment:seg];
            [self lt_postChanged];
            [self reloadSpecifiers];
        }]];
    }

    if (fonts.count == 0) {
        [ac addAction:[UIAlertAction actionWithTitle:@"（字体库为空，请先导入）"
                                              style:UIAlertActionStyleDestructive
                                            handler:nil]];
    }

    [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];

    UIPopoverPresentationController *pop = ac.popoverPresentationController;
    if (pop) {
        UIView *anchor = nil;
        if ([sender isKindOfClass:[UIView class]]) anchor = (UIView *)sender;
        if (!anchor && spec) {
            NSIndexPath *ip = [self indexPathForSpecifier:spec];
            if (ip) anchor = [self.table cellForRowAtIndexPath:ip];
        }
        pop.sourceView = anchor ?: self.view;
        pop.sourceRect = anchor ? anchor.bounds : CGRectMake(0, 0, 1, 1);
        pop.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 导入字体（文件 App）

- (void)lt_importFont:(id)sender {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }

    // public.font 覆盖 ttf/otf/ttc；同时允许 public.item 兜底（部分文件 App 对字体标注为通用项），
    // 拷贝时再按扩展名严格校验。
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    UTType *fontType = [UTType typeWithIdentifier:@"public.font"];
    if (fontType) [types addObject:fontType];
    UTType *itemType = [UTType typeWithIdentifier:@"public.item"];
    if (itemType) [types addObject:itemType];

    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    picker.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *src = urls.firstObject;
    if (!src) return;

    [src startAccessingSecurityScopedResource];
    NSString *name = src.lastPathComponent ?: @"";
    NSString *lower = name.lowercaseString;
    BOOL isFont = [lower hasSuffix:@".ttf"] || [lower hasSuffix:@".otf"] || [lower hasSuffix:@".ttc"];

    if (!isFont) {
        [src stopAccessingSecurityScopedResource];
        [self lt_showAlertWithTitle:@"不是字体文件"
                            message:@"请选择 .ttf / .otf / .ttc 字体文件。"];
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dst = [kFontsDir stringByAppendingPathComponent:name];
    NSError *err = nil;
    if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
    [fm copyItemAtURL:src toURL:[NSURL fileURLWithPath:dst] error:&err];
    [src stopAccessingSecurityScopedResource];

    if (err) {
        [self lt_showAlertWithTitle:@"导入失败" message:err.localizedDescription ?: @"未知错误"];
        return;
    }
    chmod(dst.fileSystemRepresentation, 0666);

    NSArray<NSString *> *fonts = [self lt_listFontFiles];
    [self reloadSpecifiers];
    [self lt_showAlertWithTitle:@"导入成功"
                        message:[NSString stringWithFormat:@"已导入 %@\n字体库现有 %lu 个字体，可点“选择字体”生效。",
                                 name, (unsigned long)fonts.count]];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    // 用户取消，无需处理
}

- (void)lt_refreshFonts:(id)sender {
    NSArray<NSString *> *fonts = [self lt_listFontFiles];
    [self reloadSpecifiers];
    [self lt_showAlertWithTitle:@"字体列表已刷新"
                        message:[NSString stringWithFormat:@"字体库共 %lu 个字体。", (unsigned long)fonts.count]];
}

- (void)lt_showAlertWithTitle:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    });
}

#pragma mark - BigTime 诊断（安全弹窗：只用 message，绝不用 KVC 塞 textView，避免 iOS17 崩溃）

static NSString *const kBTLogPath      = @"/var/mobile/BigTime.log";
static NSString *const kBTArtworkLogPath = @"/var/mobile/BigTime.artwork.log";
static NSString *const kBTCtorPath     = @"/var/mobile/BigTime.ctor";
static NSString *const kBTInstallPath  = @"/var/mobile/BigTime.install.log";

- (NSString *)bt_readFile:(NSString *)path maxBytes:(NSUInteger)maxBytes {
    @try {
        NSData *d = [NSData dataWithContentsOfFile:path];
        if (!d) return nil;
        if (d.length > maxBytes) d = [d subdataWithRange:NSMakeRange(d.length - maxBytes, maxBytes)];
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        return s;
    } @catch (__unused NSException *e) { return nil; }
}

- (NSString *)bt_diagSummary {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    // ① 注入标记（ctor 最前用 Foundation 独立写，dylib 一旦被加载就存在）
    BOOL ctorExists = [fm fileExistsAtPath:kBTCtorPath];
    NSDictionary *ctorAttrs = ctorExists ? [fm attributesOfItemAtPath:kBTCtorPath error:nil] : nil;
    [lines addObject:[NSString stringWithFormat:@"① 注入标记：%@%@",
                      ctorExists ? @"有（dylib 已加载）" : @"无（dylib 未注入）",
                      ctorAttrs ? [NSString stringWithFormat:@"  %@", ctorAttrs[NSFileModificationDate]] : @""]];

    // ② 安装日志
    BOOL installExists = [fm fileExistsAtPath:kBTInstallPath];
    [lines addObject:[NSString stringWithFormat:@"② 安装日志：%@", installExists ? @"有" : @"无"]];

    // ③ 运行日志（取最后 1200 字节判断是否有内容）
    NSString *runTail = [self bt_readFile:kBTLogPath maxBytes:1200];
    BOOL runHas = runTail.length > 0;
    [lines addObject:[NSString stringWithFormat:@"③ 运行日志：%@", runHas ? @"有" : @"无"]];

    // ④ 关键注入目录文件自检（NathanLR 实际扫描 TweakInject；deb 实体在 DynamicLibraries）
    NSArray<NSString *> *dirs = @[
        @"/var/jb/usr/lib/TweakInject",
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries",
        @"/var/jb/Library/PreferenceBundles/BigTimePrefs.bundle",
        @"/var/jb/Library/PreferenceLoader/Preferences/BigTimePrefs.plist"
    ];
    [lines addObject:@"④ 路径自检："];
    for (NSString *p in dirs) {
        BOOL isDir = NO;
        BOOL ex = [fm fileExistsAtPath:p isDirectory:&isDir];
        if (!ex) {
            [lines addObject:[NSString stringWithFormat:@"   ✗ %@ 不存在", p]];
        } else if (isDir) {
            NSArray *items = [fm contentsOfDirectoryAtPath:p error:nil] ?: @[];
            NSMutableArray *hit = [NSMutableArray array];
            for (NSString *n in items) if ([n.lowercaseString containsString:@"bigtime"]) [hit addObject:n];
            [lines addObject:[NSString stringWithFormat:@"   %@ %@ 内 BigTime 文件：%@",
                               @"✓", p, hit.count ? [hit componentsJoinedByString:@", "] : @"（无）"]];
        } else {
            NSDictionary *a = [fm attributesOfItemAtPath:p error:nil];
            [lines addObject:[NSString stringWithFormat:@"   ✓ %@ (%@ 字节)", p, a[NSFileSize]]];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)bt_fullDiagnosticText {
    NSMutableString *full = [NSMutableString string];
    [full appendString:@"===== BigTime 诊断 =====\n"];
    [full appendString:[self bt_diagSummary]];
    [full appendString:@"\n\n----- 运行日志（末尾 40000 字节）-----\n"];
    NSString *run = [self bt_readFile:kBTLogPath maxBytes:40000] ?: @"（无）";
    [full appendString:run];
    [full appendString:@"\n\n----- 安装日志（末尾 4000 字节）-----\n"];
    NSString *inst = [self bt_readFile:kBTInstallPath maxBytes:4000] ?: @"（无）";
    [full appendString:inst];
    [full appendString:@"\n\n----- 注入标记内容 -----\n"];
    NSString *ctor = [self bt_readFile:kBTCtorPath maxBytes:1000] ?: @"（无）";
    [full appendString:ctor];
    [full appendString:@"\n\n----- 封面/音乐诊断（末尾 30000 字节，点封面放大后自动记录）-----\n"];
    NSString *art = [self bt_readFile:kBTArtworkLogPath maxBytes:30000] ?: @"（无；请在锁屏播放音乐并点封面放大后再复制）";
    [full appendString:art];
    return full;
}

- (void)bt_showDiagnostics:(id)sender {
    @try {
        NSString *summary = [self bt_diagSummary];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"诊断日志"
                                                                   message:summary
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"复制全部" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) {
            @try {
                [UIPasteboard generalPasteboard].string = [self bt_fullDiagnosticText];
                [self lt_showAlertWithTitle:@"已复制" message:@"完整诊断日志已复制到剪贴板，可粘贴发给开发者。"];
            } @catch (__unused NSException *e) {}
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    } @catch (NSException *e) {
        [self lt_showAlertWithTitle:@"诊断失败" message:e.reason ?: @"未知异常"];
    }
}

- (void)bt_copyLogPath:(id)sender {
    @try {
        [UIPasteboard generalPasteboard].string = kBTLogPath;
        [self lt_showAlertWithTitle:@"已复制日志路径" message:kBTLogPath];
    } @catch (__unused NSException *e) {}
}

- (void)bt_clearLog:(id)sender {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *p in @[kBTLogPath, kBTArtworkLogPath, kBTCtorPath]) {
            if ([fm fileExistsAtPath:p]) [fm removeItemAtPath:p error:nil];
        }
        [self lt_showAlertWithTitle:@"已清空" message:@"运行日志、封面诊断与注入标记已清空。请注销后重新打开锁屏，播放音乐并点封面放大，再点“查看诊断日志”。"];
    } @catch (NSException *e) {
        [self lt_showAlertWithTitle:@"清空失败" message:e.reason ?: @"未知异常"];
    }
}

@end
