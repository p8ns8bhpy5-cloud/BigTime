//
//  BigTimePrefsRootListController.m
//  面板唯一写入方：写 /var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist
//  后发 Darwin 通知，SB 端主线程实时生效。
//  字体导入（文件 App）+ 选择（自动枚举 /var/mobile/BigTime/Fonts）。
//

#import "BigTimePrefsRootListController.h"
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSListController.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist";
static NSString *const kFontsDir = @"/var/mobile/BigTime/Fonts";
static NSString *const kPrefsChangedNotification = @"com.xiaoyu.bigtime.prefschanged";
static NSString *const kLogPath = @"/var/mobile/BigTime.log";

@interface BigTimePrefsRootListController () <UIDocumentPickerDelegate>
@end

@implementation BigTimePrefsRootListController

- (NSMutableArray *)specifiers {
    _specifiers = [self loadSpecifiersFromPlistName:@"BigTimeRoot" target:self];

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    [self bt_bindFontActions];
    [self bt_refreshFontButtonTitles];
    return _specifiers;
}

#pragma mark - 偏好读写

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
    if (![prefs writeToFile:kPrefsPath atomically:YES]) {
        [self bt_showAlertWithTitle:@"保存失败" message:@"无法写入偏好文件，请检查 /var/mobile/Library/Preferences 权限。"];
        return;
    }
    [self bt_postChanged];
}

- (void)bt_postChanged {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kPrefsChangedNotification,
                                         NULL, NULL, YES);
}

#pragma mark - 按钮绑定 / 字体标题

- (void)bt_bindFontActions {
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

- (NSArray<NSString *> *)bt_listFontFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:kFontsDir error:nil] ?: @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in files) {
        NSString *lower = name.lowercaseString;
        if ([lower hasSuffix:@".ttf"] || [lower hasSuffix:@".otf"] || [lower hasSuffix:@".ttc"])
            [out addObject:name];
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

- (void)bt_refreshFontButtonTitles {
    for (PSSpecifier *spec in _specifiers) {
        if (![[spec propertyForKey:@"fontKey"] isEqualToString:@"FontFile"]) continue;
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
        NSString *cur = prefs[@"FontFile"];
        if (![cur isKindOfClass:[NSString class]] || cur.length == 0) cur = @"内置 axs66";
        [spec setProperty:[NSString stringWithFormat:@"选择字体（当前：%@）", cur] forKey:@"label"];
    }
}

- (PSSpecifier *)bt_specifierFromSender:(id)sender {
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

#pragma mark - 选择字体

- (void)bt_pickFont:(id)sender {
    NSArray<NSString *> *fonts = [self bt_listFontFiles];
    UIAlertController *ac =
        [UIAlertController alertControllerWithTitle:@"选择字体"
                                            message:[NSString stringWithFormat:@"字体库共 %lu 个字体",
                                                     (unsigned long)fonts.count]
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    [ac addAction:[UIAlertAction actionWithTitle:@"内置 axs66（默认）"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        [self bt_writeFontValue:@""];
        [self bt_postChanged];
        [self reloadSpecifiers];
    }]];

    for (NSString *name in fonts) {
        NSString *title = [name stringByDeletingPathExtension];
        [ac addAction:[UIAlertAction actionWithTitle:title
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
            [self bt_writeFontValue:name];
            [self bt_postChanged];
            [self reloadSpecifiers];
        }]];
    }
    if (fonts.count == 0) {
        [ac addAction:[UIAlertAction actionWithTitle:@"（字体库为空，请先导入）"
                                              style:UIAlertActionStyleDestructive handler:nil]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    UIPopoverPresentationController *pop = ac.popoverPresentationController;
    if (pop) {
        UIView *anchor = nil;
        if ([sender isKindOfClass:[UIView class]]) anchor = (UIView *)sender;
        if (!anchor) {
            PSSpecifier *spec = [self bt_specifierFromSender:sender];
            NSIndexPath *ip = spec ? [self indexPathForSpecifier:spec] : nil;
            if (ip) anchor = [self.table cellForRowAtIndexPath:ip];
        }
        pop.sourceView = anchor ?: self.view;
        pop.sourceRect = anchor ? anchor.bounds : CGRectMake(0, 0, 1, 1);
        pop.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)bt_writeFontValue:(NSString *)value {
    NSMutableDictionary *prefs =
        [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];
    prefs[@"FontFile"] = value ?: @"";
    [prefs writeToFile:kPrefsPath atomically:YES];
}

#pragma mark - 导入字体（文件 App）

- (void)bt_importFont:(id)sender {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    UTType *fontType = [UTType typeWithIdentifier:@"public.font"];
    if (fontType) [types addObject:fontType];
    UTType *itemType = [UTType typeWithIdentifier:@"public.item"];
    if (itemType) [types addObject:itemType];

    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSURL *url in urls) {
        if (![url startAccessingSecurityScopedResource]) continue;
        NSString *name = url.lastPathComponent;
        NSString *dst = [kFontsDir stringByAppendingPathComponent:name];
        NSError *err = nil;
        if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
        [fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:dst] error:&err];
        [url stopAccessingSecurityScopedResource];
        if (!err) chmod(dst.fileSystemRepresentation, 0666);
    }
    [self bt_postChanged];
    [self reloadSpecifiers];
    [self bt_showAlertWithTitle:@"导入完成" message:[NSString stringWithFormat:@"已导入 %lu 个字体到 %@",
                                                     (unsigned long)urls.count, kFontsDir]];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [controller dismissViewControllerAnimated:YES completion:nil];
}

- (void)bt_refreshFonts:(id)sender {
    [self reloadSpecifiers];
    NSArray *fonts = [self bt_listFontFiles];
    [self bt_showAlertWithTitle:@"字体库" message:[NSString stringWithFormat:@"当前共 %lu 个字体\n%@",
                                                 (unsigned long)fonts.count,
                                                 fonts.count ? [fonts componentsJoinedByString:@"\n"] : @"（空）"]];
}

#pragma mark - 日志

static NSString *const kInstallLogPath = @"/var/mobile/BigTime.install.log";
static NSString *const kCtorMarkPath = @"/var/mobile/BigTime.ctor";

- (void)bt_copyLogPath:(id)sender {
    [UIPasteboard generalPasteboard].string = kLogPath;
    [self bt_showAlertWithTitle:@"已复制日志路径" message:kLogPath];
}

- (void)bt_clearLog:(id)sender {
    [@"" writeToFile:kLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [self bt_showAlertWithTitle:@"已清空" message:@"BigTime.log 已清空。"];
}

// 真机文件系统自检：检查所有候选注入路径的 dylib/plist 状态
- (NSString *)bt_fsSelfCheck {
    NSMutableString *s = [NSMutableString string];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *candidates = @[
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries/BigTime.dylib",
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries/BigTime.plist",
        @"/var/jb/usr/lib/TweakInject/BigTime.dylib",
        @"/var/jb/usr/lib/TweakInject/BigTime.plist",
        @"/Library/MobileSubstrate/DynamicLibraries/BigTime.dylib",
        @"/Library/MobileSubstrate/DynamicLibraries/BigTime.plist",
    ];
    for (NSString *p in candidates) {
        NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
        if (attr) {
            BOOL isDir = [attr[NSFileType] isEqualToString:NSFileTypeDirectory];
            NSString *type = isDir ? @"目录" : @"文件";
            NSNumber *size = attr[NSFileSize] ?: @0;
            NSString *perm = [NSString stringWithFormat:@"%o", [attr[NSFilePosixPermissions] unsignedShortValue]];
            NSString *link = @"";
            if ([fm fileExistsAtPath:p]) {
                NSDictionary *la = [fm attributesOfItemAtPath:p error:nil];
                if ([la[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
                    NSString *target = [fm destinationOfSymbolicLinkAtPath:p error:nil];
                    link = [NSString stringWithFormat:@" -> %@", target ?: @"?"];
                }
            }
            [s appendFormat:@"✓ %@ %@ (%@B, perm=%@)%@\n", type, p, size, perm, link];
        } else {
            [s appendFormat:@"✗ 缺失 %@\n", p];
        }
    }
    // 检查两个注入目录是否为符号链接
    for (NSString *d in @[@"/var/jb/usr/lib/TweakInject",
                          @"/var/jb/Library/MobileSubstrate/DynamicLibraries"]) {
        NSDictionary *a = [fm attributesOfItemAtPath:d error:nil];
        if ([a[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
            NSString *t = [fm destinationOfSymbolicLinkAtPath:d error:nil];
            [s appendFormat:@"⇄ 目录 %@ 是符号链接 -> %@\n", d, t ?: @"?"];
        } else if (a) {
            [s appendFormat:@"• 目录 %@ 是真实目录\n", d];
        } else {
            [s appendFormat:@"✗ 目录不存在 %@\n", d];
        }
    }
    return s;
}

// 直接在面板里查看诊断日志（ctor 注入标记 + 安装日志 + 运行日志），方便截图/复制反馈
- (void)bt_viewLog:(id)sender {
    @try {
        NSMutableString *all = [NSMutableString string];
        NSString *ctor = [NSString stringWithContentsOfFile:kCtorMarkPath
                                                  encoding:NSUTF8StringEncoding error:nil];
        NSString *install = [NSString stringWithContentsOfFile:kInstallLogPath
                                                    encoding:NSUTF8StringEncoding error:nil];
        NSString *run = [NSString stringWithContentsOfFile:kLogPath
                                                encoding:NSUTF8StringEncoding error:nil];
        NSString *fs = [self bt_fsSelfCheck];
        [all appendString:@"===== ① 注入标记 BigTime.ctor（最关键）=====\n"];
        [all appendString:ctor.length ? ctor : @"（无：dylib 从未被 SpringBoard 加载！）\n"];
        [all appendString:@"\n===== ② 真机文件自检 =====\n"];
        [all appendString:fs];
        [all appendString:@"\n===== ③ 安装日志 BigTime.install.log =====\n"];
        [all appendString:install.length ? install : @"（无）\n"];
        [all appendString:@"\n===== ④ 运行日志 BigTime.log =====\n"];
        [all appendString:run.length ? run : @"（无）\n"];

        // 弹窗只显示精简摘要（UIAlertController 的 message 有长度限制，长文本用复制）
        NSMutableString *summary = [NSMutableString string];
        [summary appendFormat:@"① 注入标记：%@\n", ctor.length ? @"有（dylib 已加载）" : @"无（dylib 未注入）"];
        if (ctor.length) {
            for (NSString *line in [ctor componentsSeparatedByString:@"\n"]) {
                if ([line hasPrefix:@"selfPath="] || [line hasPrefix:@"proc="]) {
                    [summary appendFormat:@"   %@\n", line];
                }
            }
        }
        [summary appendFormat:@"② 文件自检：\n%@", fs];
        [summary appendFormat:@"③ 安装日志：%@\n", install.length ? @"有" : @"无"];
        [summary appendFormat:@"④ 运行日志：%@\n", run.length ? @"有" : @"无"];
        [summary appendString:@"\n点「复制全部」把完整日志发给开发者。"];

        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"诊断日志"
                                                                   message:summary
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"复制全部"
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = all;
            [self bt_showAlertWithTitle:@"已复制完整日志" message:@"可直接粘贴发送给开发者。"];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    } @catch (NSException *e) {
        [self bt_showAlertWithTitle:@"诊断读取失败" message:e.reason ?: @"未知错误，请改用 Filza 查看 /var/mobile/BigTime.ctor"];
    }
}

#pragma mark - 提示

- (void)bt_showAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:message
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
