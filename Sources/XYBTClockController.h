//
//  XYBTClockController.h
//  时钟标签挂接与变体字体应用。
//
//  参考 BigTime 的做法：hook 系统大时钟宿主（CSProminentTimeView / SBFLockScreenDateView）
//  与时钟标签（_UIAnimatingLabel / UILabel），在标签上直接应用可变轴 CTFont，
//  按 CTLine 度量重新布局，不替换视图、不使用 transform 拉伸字形。
//
//  回缩状态机通过 setDynamicHeightAxis: 平滑改变 HGHT 轴，所有已挂接标签同步刷新。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface XYBTClockController : NSObject

+ (instancetype)shared;

/// 对一个时钟标签执行挂接（幂等）。由 hook 回调在 didMoveToWindow/layoutSubviews/setText 时调用。
- (void)attachLabel:(UILabel *)label host:(nullable UIView *)host;

/// 重新应用当前配置到所有已挂接标签（配置变更 / 回缩动画每帧调用）。
- (void)refreshAllLabels;

/// 回缩动画驱动：设置当前动态高度轴（HGHT），并立即刷新标签字体。
/// 传入的是“当前动画值”，由 XYBTNotificationShrink 用 CADisplayLink 插值后调用。
- (void)setDynamicHeightAxis:(double)axis;

/// 当前动态高度轴（未开始回缩时等于配置的默认高度轴）。
- (double)currentHeightAxis;

/// 配置变更/通知消失后：清除动态轴，恢复为配置的默认高度并刷新。
- (void)resetDynamicHeightAxis;

/// 标签是否已挂接（供 hook 去重/日志）。
- (BOOL)isAttached:(UILabel *)label;

/// 标签是否正处于插件程序化改字体过程中（防止 setFont hook 递归）。
- (BOOL)isApplyingLabel:(UILabel *)label;

@end

NS_ASSUME_NONNULL_END
