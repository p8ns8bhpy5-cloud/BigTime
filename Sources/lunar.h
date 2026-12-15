//
//  lunar.h
//  BigTime 公历 → 农历 月日 换算接口（不含生肖年）
//

#ifndef LUNAR_H
#define LUNAR_H

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// 返回当前公历日期对应的农历月日字符串（不含生肖年），例如 "九月十六"、"闰二月十五"。
// 日期超出 1900–2100 数据表范围时返回空串，由调用方兜底。
NSString *ltLunarCarrierDateString(void);

#ifdef __cplusplus
}
#endif

#endif
