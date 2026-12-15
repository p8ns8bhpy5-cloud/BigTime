//
//  XYBTFontEngine.h
//  可变轴字体引擎：运行时读 fvar 轴（HGHT/wdth/wght），构造变体 CTFont，按度量布局。
//  严格遵循 skill《可变轴字体与液态玻璃》：
//   - 轴 identifier 运行时从 CTFontCopyVariationAxes 动态读取，不硬编码十进制 tag；
//   - 每个轴值按字体实测 min/max 夹紧，缺轴省略；
//   - CTFontCreateWithGraphicsFont + descriptor 直接用 CGFontRef，不依赖 PS 名注册；
//   - 时钟标签本体不使用 CGAffineTransformMakeScale（避免字形被拉扁），只走可变轴 + pointSize。
//

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>

NS_ASSUME_NONNULL_BEGIN

/// 一次字体请求的参数（全部已夹紧到字体物理范围）
@interface XYBTFontRequest : NSObject
@property (nonatomic, assign) CGFloat pointSize;
@property (nonatomic, assign) double heightAxis;   // HGHT
@property (nonatomic, assign) double widthAxis;   // wdth
@property (nonatomic, assign) double weightAxis;  // wght
@property (nonatomic, copy) NSString *fontFileName; // 空=内置
@end

@interface XYBTFontMetrics : NSObject
@property (nonatomic, assign) CGFloat ascent;
@property (nonatomic, assign) CGFloat descent;
@property (nonatomic, assign) CGFloat leading;
@property (nonatomic, assign) CGFloat width;       // 整行宽度（含加粗补偿）
@property (nonatomic, assign) CGFloat glyphDescent; // 实际字形 descent（可能大于度量 descent）
@end

@interface XYBTFontEngine : NSObject

+ (instancetype)shared;

/// 字体文件的绝对路径（优先用户字体库，其次内置 Resources）。找不到返回 nil。
- (nullable NSString *)resolvedFontPathForFileName:(NSString *)fileName;

/// 加载（并缓存）某字体文件的 CGFontRef。
- (nullable CGFontRef)cgFontForFileName:(NSString *)fileName;

/// 该字体支持的轴信息：@{内部键: @{@"id":NSNumber, @"min":, @"max":, @"name":}}。
- (NSDictionary<NSString *, NSDictionary *> *)axesForFileName:(NSString *)fileName;

/// 构造变体 CTFont（带 NSCache，key 含文件名/字号/各轴值，高度轴按 step 取整）。
- (nullable CTFontRef)fontForRequest:(XYBTFontRequest *)request CF_RETURNS_RETAINED;

/// 计算某段文本在指定字体下的度量（含实际字形 descent 补偿）。
- (XYBTFontMetrics *)metricsForText:(NSString *)text font:(CTFontRef)font;

/// 把内置 axs66.otf 从 deb 资源目录复制到用户字体库（仅当字体库不存在该文件）。
- (void)ensureBuiltinFontInstalled;

@end

NS_ASSUME_NONNULL_END
