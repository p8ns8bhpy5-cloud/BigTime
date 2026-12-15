//
//  lunar.m
//  BigTime 公历 → 农历 月日 换算（标准农历数据表 + 算法，移植自 LunarCarrier v1.0.0-42，
//  去除生肖年输出；仅保留月/日，闰月加「闰」前缀；不改变原有换算结果）
//

#import "lunar.h"

// 农历 1900-2100 年数据表：每个元素为当年农历参数
//  bit16(0x10000) = 闰月为30天(否则29)
//  bit4..bit15    = 12个平月的天数，置1为30天(否则29)
//  bit0..bit3     = 闰月月份(0 表示无闰月)
static const unsigned int lunarInfo[] = {
    0x04bd8,0x04ae0,0x0a570,0x054d5,0x0d260,0x0d950,0x16554,0x056a0,0x09ad0,0x055d2,
    0x04ae0,0x0a5b6,0x0a4d0,0x0d250,0x1d255,0x0b540,0x0d6a0,0x0ada2,0x095b0,0x14977,
    0x04970,0x0a4b0,0x0b4b5,0x06a50,0x06d40,0x1ab54,0x02b60,0x09570,0x052f2,0x04970,
    0x06566,0x0d4a0,0x0ea50,0x06e95,0x05ad0,0x02b60,0x186e3,0x092e0,0x1c8d7,0x0c950,
    0x0d4a0,0x1d8a6,0x0b550,0x056a0,0x1a5b4,0x025d0,0x092d0,0x0d2b2,0x0a950,0x0b557,
    0x06ca0,0x0b550,0x15355,0x04da0,0x0a5d0,0x14573,0x052d0,0x0a9a8,0x0e950,0x06aa0,
    0x0aea6,0x0ab50,0x04b60,0x0aae4,0x0a570,0x05260,0x0f263,0x0d950,0x05b57,0x056a0,
    0x096d0,0x04dd5,0x04ad0,0x0a4d0,0x0d4d4,0x0d250,0x0d558,0x0b540,0x0b5a0,0x195a6,
    0x095b0,0x049b0,0x0a974,0x0a4b0,0x0b27a,0x06a50,0x06d40,0x0af46,0x0ab60,0x09570,
    0x04af5,0x04970,0x064b0,0x074a3,0x0ea50,0x06b58,0x05ac0,0x0ab60,0x096d5,0x092e0,
    0x0c960,0x0d954,0x0d4a0,0x0da50,0x07552,0x056a0,0x0abb7,0x025d0,0x092d0,0x0cab5,
    0x0a950,0x0b4a0,0x0baa4,0x0ad50,0x055d9,0x04ba0,0x0a5b0,0x15176,0x052b0,0x0a930,
    0x07954,0x06aa0,0x0ad50,0x05b52,0x04b60,0x0a6e6,0x0a4e0,0x0d260,0x0ea65,0x0d530,
    0x05aa0,0x076a3,0x096d0,0x04afb,0x04ad0,0x0a4d0,0x1d0b6,0x0d250,0x0d520,0x0dd45,
    0x0b5a0,0x056d0,0x055b2,0x049b0,0x0a577,0x0a4b0,0x0aa50,0x1b255,0x06d20,0x0ada0,
    0x14b63,0x09370,0x049f8,0x04970,0x064b0,0x168a6,0x0ea50,0x06b20,0x1a6c4,0x0aae0,
    0x092e0,0x0d2e3,0x0c960,0x0d557,0x0d4a0,0x0da50,0x05d55,0x056a0,0x0a6d0,0x055d4,
    0x052d0,0x0a9b8,0x0a950,0x0b4a0,0x0b6a6,0x0ad50,0x055a0,0x0aba4,0x0a5b0,0x052b0,
    0x0b273,0x06930,0x07337,0x06aa0,0x0ad50,0x14b55,0x04b60,0x0a570,0x054e4,0x0d160,
    0x0e968,0x0d520,0x0daa0,0x16aa6,0x056d0,0x04ae0,0x0a9d4,0x0a2d0,0x0d150,0x0f252,
    0x0d520
};

#define LUNAR_TABLE_BASE_YEAR 1900
#define LUNAR_TABLE_END_YEAR 2100

static BOOL isLeapYear(int y) {
    return ((y % 4 == 0 && y % 100 != 0) || y % 400 == 0);
}

static int leapMonth(int y) {
    return lunarInfo[y - LUNAR_TABLE_BASE_YEAR] & 0xf;
}

static int leapDays(int y) {
    if (leapMonth(y))
        return (lunarInfo[y - LUNAR_TABLE_BASE_YEAR] & 0x10000) ? 30 : 29;
    return 0;
}

static int monthDays(int y, int m) {
    return (lunarInfo[y - LUNAR_TABLE_BASE_YEAR] & (0x10000 >> m)) ? 30 : 29;
}

// 某农历年的总天数
static int lYearDays(int y) {
    int sum = 348;
    for (int i = 0x8000; i > 0x8; i >>= 1)
        sum += (lunarInfo[y - LUNAR_TABLE_BASE_YEAR] & i) ? 1 : 0;
    return (sum + leapDays(y));
}

// 从 1900-01-31（农历 1900-01-01，偏移0）起经过的天数
static int daysFromBase(int y, int m, int d) {
    const int mon[13] = {0,31,28,31,30,31,30,31,31,30,31,30,31};
    int days = 0;
    for (int i = 1900; i < y; i++)
        days += isLeapYear(i) ? 366 : 365;
    for (int i = 1; i < m; i++)
        days += mon[i];
    if (m > 2 && isLeapYear(y)) days += 1;
    days += d - 1;
    return days - 30;   // 1900-01-31 相对 1900-01-01 为第30天
}

// 公历(y,m,d) → 农历(ly,lm,ld,leap)；返回 NO 表示日期超出数据表范围
static BOOL solar2lunar(int y, int m, int d, int *ly, int *lm, int *ld, int *leap) {
    if (y < LUNAR_TABLE_BASE_YEAR || y > LUNAR_TABLE_END_YEAR) return NO;

    int offset = daysFromBase(y, m, d);
    int temp = 0;
    int i;

    // —— 定位农历年（沿用母框架年份递减循环）——
    for (i = 1900; i < 2101 && offset > 0; i++) {
        temp = lYearDays(i);
        offset -= temp;
    }
    if (offset < 0) { offset += temp; i--; }
    *ly = i;

    int lyYear = i;
    int lLeapMonth = leapMonth(lyYear);

    // —— 年内月份分配：平月 1..12，闰月紧插在其平月之后；按月序列依次扣减天数，
    //    offset 落入哪一项即该月/闰月，避免旧状态机在「闰月初一」边界错位。 ——
    int monthIndex[13];      // 序列中每项对应的农历平月号
    int monthIsLeap[13];     // 序列中该项是否为闰月
    int seqCount = 0;
    for (int mm = 1; mm <= 12; mm++) {
        monthIndex[seqCount] = mm;
        monthIsLeap[seqCount] = 0;
        seqCount++;
        if (mm == lLeapMonth) {
            monthIndex[seqCount] = mm;
            monthIsLeap[seqCount] = 1;
            seqCount++;
        }
    }

    for (int k = 0; k < seqCount; k++) {
        int days = monthIsLeap[k] ? leapDays(lyYear) : monthDays(lyYear, monthIndex[k]);
        if (offset < days) {
            *lm = monthIndex[k];
            *ld = offset + 1;
            *leap = monthIsLeap[k];
            return YES;
        }
        offset -= days;
    }

    // 理论上不会到达：落在最后一月
    *lm = 12;
    *ld = offset + 1;
    *leap = 0;
    return YES;
}

// 农历月名：十一月=冬月、十二月=腊月（数据表本身已用冬/腊，无需运行时替换）
static const char *cnMonth[] = {"正","二","三","四","五","六","七","八","九","十","冬","腊"};
static const char *cnDay1[]  = {"初一","初二","初三","初四","初五","初六","初七","初八","初九","初十"};
static const char *cnDay2[]  = {"十一","十二","十三","十四","十五","十六","十七","十八","十九","二十"};
static const char *cnDay3[]  = {"廿一","廿二","廿三","廿四","廿五","廿六","廿七","廿八","廿九","三十"};

static const char *cnDayName(int ld) {
    if (ld >= 1 && ld <= 10)  return cnDay1[ld - 1];
    if (ld >= 11 && ld <= 20) return cnDay2[ld - 11];
    if (ld >= 21 && ld <= 30) return cnDay3[ld - 21];
    return cnDay3[9];   // 越界兜底三十
}

NSString *ltLunarCarrierDateString(void) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *c = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay)
                                fromDate:[NSDate date]];

    int ly, lm, ld, leap;
    if (!solar2lunar((int)c.year, (int)c.month, (int)c.day, &ly, &lm, &ld, &leap))
        return @"";
    if (lm < 1 || lm > 12) return @"";

    NSString *mS = [NSString stringWithUTF8String:cnMonth[lm - 1]];
    NSString *dS = [NSString stringWithUTF8String:cnDayName(ld)];

    // 不含生肖年：如「九月十六」；闰月加「闰」字，如「闰二月十五」
    if (leap)
        return [NSString stringWithFormat:@"闰%@月%@", mS, dS];
    return [NSString stringWithFormat:@"%@月%@", mS, dS];
}
