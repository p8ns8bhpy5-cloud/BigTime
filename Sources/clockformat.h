//
//  clockformat.h
//  BigTime 锁屏时间 / 日期 / 星期 格式化接口
//

#ifndef CLOCKFORMAT_H
#define CLOCKFORMAT_H

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// 当前小时字符串：跟随系统 12/24 小时制；24 小时制补零（09），12 小时制不补零（9）；不带 AM/PM
NSString *ltHourString(void);

// 当前完整时间字符串（合并模式）：跟随系统 12/24 小时制，带冒号，例如 12:04 / 9:05
NSString *ltTimeString(void);

// 当前分钟字符串：固定两位补零，例如 04 / 59
NSString *ltMinuteString(void);

// 当前日期字符串：english=YES 英文 "Sep 22"（只月份+日，星期由星期标签单独显示）；english=NO 中文
// "9月17日"；english=NO 且 compact=YES 时简写 "9/17"（去"月/日"，中间用 /）
NSString *ltDateString(BOOL english, BOOL compact);

// 当前星期字符串：english=YES 英文缩写 Mon.…Sun.；english=NO 中文，prefix 为前缀，
// 例如 prefix=@"周" → 周四；prefix=@"星期" → 星期四；prefix 为空时兜底 @"周"
NSString *ltWeekdayString(NSString *prefix, BOOL english);

#ifdef __cplusplus
}
#endif

#endif
