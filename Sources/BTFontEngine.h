//
//  BTFontEngine.h
//  锁屏大时间拉长 —— 可变字体引擎
//  用 axs66.otf（SFAdaptiveSoftNumeric-VF）的 HGHT/wdth/wght 轴构造变体 UIFont。
//

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>

NS_ASSUME_NONNULL_BEGIN

@interface BTFontEngine : NSObject

+ (instancetype)shared;

/// 注册字体库目录下所有 ttf/otf/ttc（含内置 axs66），返回 文件名 -> PostScript名 映射。
- (NSDictionary<NSString *, NSString *> *)registerAllFonts;

/// 构造指定变体的 UIFont。
/// @param fileName 字体文件名（空则用内置 axs66.otf）
/// @param size 字号（pt）
/// @param heightAxis HGHT 轴（100=默认，越大越修长，范围 100..500）
/// @param widthAxis  wdth 轴（60=最窄，100=默认，范围 60..100）
/// @param weightAxis wght 轴（1..1000，默认 400）
- (nullable UIFont *)fontForFile:(NSString *)fileName
                             size:(CGFloat)size
                       heightAxis:(double)heightAxis
                        widthAxis:(double)widthAxis
                       weightAxis:(double)weightAxis;

/// 内置字体文件名
@property (nonatomic, copy, readonly) NSString *builtinFontName;
/// 字体库目录
@property (nonatomic, copy, readonly) NSString *fontsDir;

@end

NS_ASSUME_NONNULL_END
