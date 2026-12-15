//
//  BTConfig.h
//  偏好读取（唯一写入方是设置面板，SB 端只读快照）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const BTPreferencesDomain;
extern NSString *const BTPreferencesPath;
extern NSString *const BTPreferencesChangedNotification;

@interface BTConfig : NSObject

+ (instancetype)shared;
+ (void)startObserving;
- (void)reload;

+ (BOOL)enabled;
+ (double)heightAxis;   // HGHT 100..500
+ (double)widthAxis;    // wdth 60..100
+ (double)weightAxis;    // wght 1..1000
+ (double)fontSize;     // 字号 pt，默认 84
+ (double)centerX;       // 水平中心（屏幕宽度比例 0..1，默认 0.5）
+ (double)topY;         // 顶部 Y（pt，默认对齐原生大时钟）
+ (NSString *)fontFile; // 字体文件名，空=内置 axs66
+ (NSString *)colorHex; // 文字颜色，默认 FFFFFF
+ (BOOL)shrinkEnabled;  // 通知上滑回缩（第一版预留，默认关）
+ (double)shrinkHeight; // 回缩后 HGHT

@end

NS_ASSUME_NONNULL_END
