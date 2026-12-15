//
//  clockformat.m
//  BigTime 锁屏时间 / 日期 / 星期 格式化实现
//

#import "clockformat.h"

// 系统当前是否 24 小时制
static BOOL systemUses24HourClock(void) {
    NSLocale *locale = [NSLocale currentLocale];
    // 公开模板 j 展开为当前 locale 的小时格式：24 小时制含大写 H，12 小时制为小写 h
    NSString *tpl = [NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:locale];
    return [tpl containsString:@"H"];
}

NSString *ltHourString(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [NSLocale currentLocale];
    // 跟随系统 12/24；24 小时制 HH 补零，12 小时制 h 不补零；不附带 AM/PM
    f.dateFormat = systemUses24HourClock() ? @"HH" : @"h";
    return [f stringFromDate:[NSDate date]];
}

// 合并模式完整时间：跟随系统 12/24，带冒号（12 小时制不带 AM/PM）
NSString *ltTimeString(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [NSLocale currentLocale];
    f.dateFormat = systemUses24HourClock() ? @"HH:mm" : @"h:mm";
    return [f stringFromDate:[NSDate date]];
}

NSString *ltMinuteString(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [NSLocale currentLocale];
    f.dateFormat = @"mm";  // 固定两位补零
    return [f stringFromDate:[NSDate date]];
}

NSString *ltDateString(BOOL english, BOOL compact) {
    NSDate *now = [NSDate date];
    if (!english) {
        NSDateFormatter *f = [[NSDateFormatter alloc] init];
        f.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"zh_CN"];
        if (compact) {
            f.dateFormat = @"M/d";          // 去月日：例如 9/17
        } else {
            f.dateFormat = @"M月d日";       // 例如 9月17日
        }
        return [f stringFromDate:now];
    }
    // 英文：只显示月份缩写 + 日（如 Sep 22）；星期由星期标签独立显示，不拼进日期
    // 月份 1..12：Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec，硬缩写不依赖系统 locale
    static NSArray<NSString *> *kEnMonths = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kEnMonths = @[@"Jan", @"Feb", @"Mar", @"Apr", @"May", @"Jun",
                      @"Jul", @"Aug", @"Sep", @"Oct", @"Nov", @"Dec"];
    });
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *c = [cal components:NSCalendarUnitMonth | NSCalendarUnitDay fromDate:now];
    NSInteger month = c.month; if (month < 1 || month > 12) month = 1;
    return [NSString stringWithFormat:@"%@ %ld", kEnMonths[month - 1], (long)c.day];
}

NSString *ltWeekdayString(NSString *prefix, BOOL english) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *comps = [cal components:NSCalendarUnitWeekday fromDate:[NSDate date]];
    // weekday: 1=周日, 2=周一 ... 7=周六
    static NSArray<NSString *> *kZhNames = nil;
    static NSArray<NSString *> *kEnNames = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kZhNames = @[@"日", @"一", @"二", @"三", @"四", @"五", @"六"];
        kEnNames = @[@"Sun.", @"Mon.", @"Tue.", @"Wed.", @"Thu.", @"Fri.", @"Sat."];
    });
    NSInteger idx = comps.weekday - 1;
    if (idx < 0 || idx > 6) idx = 0;
    if (english) return kEnNames[idx];
    // 前缀为空时兜底“周”；用户填什么前缀就拼什么，后面的天字符固定不变
    NSString *pf = (prefix.length ? prefix : @"周");
    return [NSString stringWithFormat:@"%@%@", pf, kZhNames[idx]];
}
