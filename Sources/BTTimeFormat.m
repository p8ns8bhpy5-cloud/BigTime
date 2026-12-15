//
//  BTTimeFormat.m
//

#import "BTTimeFormat.h"

static BOOL BTSystemUses24HourClock(void) {
    NSLocale *locale = [NSLocale currentLocale];
    NSString *tpl = [NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:locale];
    return [tpl containsString:@"H"];
}

NSString *BTTimeString(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [NSLocale currentLocale];
    f.dateFormat = BTSystemUses24HourClock() ? @"HH:mm" : @"h:mm";
    return [f stringFromDate:[NSDate date]];
}
