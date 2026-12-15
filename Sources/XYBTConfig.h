//
//  XYBTConfig.h
//  刘海大字时钟（com.xiaoyu.bigtime）
//
//  配置快照：Tweak 侧只读。面板是唯一写入方，写入 /var/mobile/Library/Preferences/
//  com.xiaoyu.bigtime.plist 后发 Darwin 通知，本类在串行队列重新读取并替换不可变快照。
//  高频 hook 只访问 snapshot，不读文件、不建 NSUserDefaults。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 偏好域 / 配置文件 / Darwin 通知（与面板、postinst 保持一致）
extern NSString *const XYBTPreferencesDomain;
extern NSString *const XYBTPreferencesPath;
extern NSString *const XYBTPreferencesChangedNotification;

/// 字体库目录（面板导入 + 选择；内置 axs66.otf 作为默认字体）
extern NSString *const XYBTFontsDir;
/// 内置可变字体文件名（随 deb 安装到 DynamicLibraries 旁的 Resources，运行时复制到字体库）
extern NSString *const XYBTBuiltinFontName;

/// 配置键（面板 specifier 与消费端共用，新增键必须同时给默认值）
extern NSString *const XYBTKeyEnabled;            // 总开关
extern NSString *const XYBTKeyHeight;              // 拉长 HGHT 轴 100..500（默认 100）
extern NSString *const XYBTKeyWidth;              // 拉宽 wdth 轴 60..100（默认 100，>100 用 scaleX 补偿）
extern NSString *const XYBTKeyWeight;              // 粗细 wght 轴 1..1000（默认 400）
extern NSString *const XYBTKeySizeScale;          // 整体字号缩放 0.8..1.6（默认 1.0）
extern NSString *const XYBTKeyShrinkEnabled;      // 通知上滑回缩开关
extern NSString *const XYBTKeyShrinkHeight;        // 回缩到的高度轴值（默认 100，即回缩到原始高度）
extern NSString *const XYBTKeyFontFile;           // 选中的字体文件名（空=内置 axs66.otf）
extern NSString *const XYBTKeyVerticalOffset;      // 垂直位置微调（pt，默认 0）

@interface XYBTConfig : NSObject

/// 最新不可变快照（线程安全）。首次访问时同步读一次文件。
@property (class, readonly, nonnull) NSDictionary *snapshot;

/// 启动时调用一次：注册 Darwin 通知，通知到达后在串行队列重读。
+ (void)startObserving;

/// 供 hook 高频调用的类型化读取（内部走 snapshot，带缺省/越界夹紧）。
+ (BOOL)enabled;
+ (double)heightAxis;
+ (double)widthAxis;
+ (double)weightAxis;
+ (double)sizeScale;
+ (BOOL)shrinkEnabled;
+ (double)shrinkHeightAxis;
+ (NSString *)fontFileName;
+ (double)verticalOffset;

@end

NS_ASSUME_NONNULL_END
