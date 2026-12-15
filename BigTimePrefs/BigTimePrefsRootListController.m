//
//  BigTimePrefsRootListController.m
//  面板唯一写入方：写 /var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist
//  后发 Darwin 通知 com.xiaoyu.bigtime.prefschanged，SB 端主线程实时生效。
//  字体导入（文件 App）+ 选择（自动枚举 /var/mobile/BigTime/Fonts）。
//

#import "BigTimePrefsRootListController.h"
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSListController.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// 滑条 cell 运行时类名在不同 iOS 版本为 PSSliderCell / PSSliderTableCell，
// 这里不硬 import 私有头，统一用 NSClassFromString 判定，避免头文件缺失导致编译失败。
static BOOL BTIsSliderCell(id cell) {
    static Class sliderCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sliderCls = NSClassFromString(@"PSSliderCell") ?: NSClassFromString(@"PSSliderTableCell");
    });
    return sliderCls && [cell isKindOfClass:sliderCls];
}

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist";
static NSString *const kFontsDir = @"/var/mobile/BigTime/Fonts";
static NSString *const kPrefsChangedNotification = @"com.xiaoyu.bigtime.prefschanged";
static NSString *const kLogPath = @"/var/mobile/Library/BigTime.log";

// 滑条 key -> 显示格式
static NSDictionary *SliderFormatMap(void) {
    static NSDictionary *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        m = @{
            @"Height": @{@"fmt": @"%.0f", @"unit": @""},
            @"Width":  @{@"fmt": @"%.0f", @"unit": @""},
            @"Weight": @{@"fmt": @"%.0f", @"unit": @""},
            @"ShrinkHeight": @{@"fmt": @"%.0f", @"unit": @""},
        };
    });
    return m;
}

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
    // 注意：plist 里的 action 字符串已由 loadSpecifiersFromPlistName:target:self
    // 自动绑定到本控制器，不要再直接读 spec->action 私有 ivar（arm64e/iOS17 布局风险）。
    [self bt_refreshFontButtonTitles];
    return _specifiers;
}

#pragma mark - 偏好读写（单写入方）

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
    // 滑条拖动时不整表 reload（会打断手势），只更新数值标签；开关/字体变化才 reload。
    if (![SliderFormatMap() objectForKey:key]) {
        [self reloadSpecifiers];
    } else {
        [self bt_updateSliderValueLabels];
    }
}

- (void)bt_postChanged {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kPrefsChangedNotification,
                                         NULL, NULL, YES);
}

#pragma mark - 滑条数值显示

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
    NSString *key = [spec propertyForKey:@"key"];
    if (!key || !SliderFormatMap()[key]) return;
    if (BTIsSliderCell(cell)) {
        [self bt_attachValueLabelToSliderCell:cell specifier:spec];
    }
}

- (void)bt_attachValueLabelToSliderCell:(id)cell specifier:(PSSpecifier *)spec {
    UITableViewCell *tableCell = (UITableViewCell *)cell;
    // PSSliderCell 内部有 slider；在其右侧加一个数值 label（用关联对象复用）。
    UILabel *valueLabel = objc_getAssociatedObject(tableCell, @selector(bt_attachValueLabelToSliderCell:specifier:));
    if (!valueLabel) {
        valueLabel = [[UILabel alloc] init];
        valueLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        valueLabel.textColor = [UIColor secondaryLabelColor];
        valueLabel.textAlignment = NSTextAlignmentRight;
        valueLabel.tag = 9527;
        [tableCell.contentView addSubview:valueLabel];
        objc_setAssociatedObject(tableCell, @selector(bt_attachValueLabelToSliderCell:specifier:),
                                 valueLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id v = [self readPreferenceValue:spec];
    double dv = [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0;
    NSString *key = [spec propertyForKey:@"key"];
    NSDictionary *fmt = SliderFormatMap()[key];
    valueLabel.text = [NSString stringWithFormat:fmt[@"fmt"] ?: @"%.0f", dv];
    [valueLabel sizeToFit];
    CGRect b = tableCell.contentView.bounds;
    valueLabel.frame = CGRectMake(b.size.width - valueLabel.frame.size.width - 16,
                                 (b.size.height - valueLabel.frame.size.height) / 2.0,
                                 valueLabel.frame.size.width, valueLabel.frame.size.height);
    // 让 slider 给数值留空间：PSSliderCell 的 slider 通常铺满，这里把 label 置于最上层即可。
    [tableCell.contentView bringSubviewToFront:valueLabel];
}

- (void)bt_updateSliderValueLabels {
    for (UITableViewCell *cell in self.table.visibleCells) {
        if (BTIsSliderCell(cell)) {
            NSIndexPath *ip = [self.table indexPathForCell:cell];
            PSSpecifier *spec = [self specifierAtIndexPath:ip];
            if (spec) [self bt_attachValueLabelToSliderCell:cell specifier:spec];
        }
    }
}

#pragma mark - 字体库枚举 / 导入 / 选择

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
        [self bt_showAlertWithTitle:@"不是字体文件" message:@"请选择 .ttf / .otf / .ttc 字体文件。"];
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dst = [kFontsDir stringByAppendingPathComponent:name];
    NSError *err = nil;
    if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
    [fm copyItemAtURL:src toURL:[NSURL fileURLWithPath:dst] error:&err];
    [src stopAccessingSecurityScopedResource];
    if (err) {
        [self bt_showAlertWithTitle:@"导入失败" message:err.localizedDescription ?: @"未知错误"];
        return;
    }
    chmod(dst.fileSystemRepresentation, 0666);
    [self reloadSpecifiers];
    [self bt_showAlertWithTitle:@"导入成功"
                        message:[NSString stringWithFormat:@"已导入 %@，可点“选择字体”生效。", name]];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {}

- (void)bt_refreshFonts:(id)sender {
    NSArray *fonts = [self bt_listFontFiles];
    [self reloadSpecifiers];
    [self bt_showAlertWithTitle:@"字体列表已刷新"
                        message:[NSString stringWithFormat:@"字体库共 %lu 个字体。", (unsigned long)fonts.count]];
}

#pragma mark - 日志

- (void)bt_copyLogPath:(id)sender {
    [UIPasteboard generalPasteboard].string = kLogPath;
    [self bt_showAlertWithTitle:@"已复制" message:kLogPath];
}

- (void)bt_clearLog:(id)sender {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:kLogPath]) {
        [fm removeItemAtPath:kLogPath error:nil];
    }
    [self bt_showAlertWithTitle:@"日志已清空" message:@"下次插件运行会重新生成。"];
}

- (void)bt_showAlertWithTitle:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    });
}

@end
