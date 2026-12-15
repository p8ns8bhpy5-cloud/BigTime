//
//  XYBTNotificationShrink.h
//  通知上滑 / 出现时，锁屏大时钟的高度轴平滑回缩；通知消失后恢复。
//
//  参考 BigTime 的实现方法：
//   - hook NCNotificationListView / NCNotificationStructuredListViewController /
//     CSCoverSheetViewController 的布局与生命周期方法，在主线程读取通知列表几何；
//   - 遍历通知卡片视图，取“最靠上的通知顶部 y”作为 cachedNearestNotificationTop；
//   - 结合锁屏顶部 inset 计算目标高度轴 targetDynamicHeightAxis；
//   - CADisplayLink 驱动 animatedDynamicHeightAxis 平滑插值，再交给 XYBTClockController 应用；
//   - 带 idle/relaxed 时间戳节流，通知消失后自动恢复默认高度。
//
//  本实现不依赖通知数据模型（不读 NCNotificationRequest），只做视图几何遍历，
//  对 iOS17 私有类结构变化更健壮；所有私有类/选择子均动态解析 + @try 兜底。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface XYBTNotificationShrink : NSObject

+ (instancetype)shared;

/// 安装全部通知/锁屏相关 hook（幂等，延迟到 SB 启动后主线程调用）。
- (void)install;

/// 由 hook 回调在通知列表/锁屏布局变化时调用：重新计算最近通知顶部并更新目标轴。
- (void)scheduleRecalculate;

/// 锁屏控制器出现/消失时调用（viewWillAppear/viewDidDisappear）。
- (void)coverSheetDidAppear:(BOOL)appeared;

@end

NS_ASSUME_NONNULL_END
