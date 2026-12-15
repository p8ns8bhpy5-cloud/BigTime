# 刘海大字时钟 BigTime（com.xiaoyu.bigtime）

锁屏大时钟可变字体增强：**拉长 / 拉宽（收窄）/ 粗细**，以及**通知上滑时字体平滑回缩**。
无玻璃、无模糊、无染色、无渐变——只做字体形态与回缩动画。

> 独立插件，与参考包 `com.axs.bigtime` 可共存（类名/全局符号/偏好域均使用 `XYBT` / `com.xiaoyu.bigtime` 唯一前缀，避免同进程冲突）。

## 功能

- **拉长（HGHT 轴 100–500）**：axs66.otf（SF Adaptive Soft Numeric）高度轴，数字纵向拉长。
- **宽度（wdth 轴 60–100）**：该字体 wdth 物理上限为 100（默认最宽），数值越小越窄；不使用 transform 拉扁字形。
- **粗细（wght 轴 1–1000）**：字重轴。
- **通知上滑回缩**：hook 通知列表/锁屏控制器布局，遍历通知卡片几何，CADisplayLink 驱动高度轴平滑回缩，通知消失后恢复；可在面板设置回缩后的高度。
- **字体文件**：默认内置 axs66.otf；支持从“文件”App 导入 ttf/otf/ttc，自动枚举 `/var/mobile/BigTime/Fonts` 选择。
- 改设置即时生效（Darwin 通知 + 主线程刷新），无需注销。

## 目标环境

- iPhone 13（iPhone14,5 刘海屏）/ iOS 17.0 / NathanLR（Serotonin rootless）+ ElleKit。
- 仅注入 `com.apple.springboard`，普通 SB tweak。
- **纯 runtime**：全部 `method_setImplementation` 手写 IMP 替换，不链接 `CydiaSubstrate.framework`、不引用 `MSHookMessageEx`，适配进程内只有 libellekit 的环境。

## 安装布局

- deb 实体：`/var/jb/Library/MobileSubstrate/DynamicLibraries/`（dylib + filter plist + axs66.otf）。
- postinst 运行时复制 dylib/plist/字体到 NathanLR 实际扫描的 `/var/jb/usr/lib/TweakInject/`（双目录 + dylib 内 flock 单例锁）。
- 字体库：`/var/mobile/BigTime/Fonts`（postinst 建目录并把内置字体复制进去）。
- 日志：`/var/mobile/Library/BigTime.log`。
- 偏好：`/var/mobile/Library/Preferences/com.xiaoyu.bigtime.plist`。

## 构建

```sh
sh build.sh rootless
```

CI：推送到 `main/master` 或手动触发 GitHub Actions（macos-15 / Xcode 16.4 / roothide-theos / iPhoneOS16.5.sdk），
版本号 `1.0.0-${{ github.run_number }}`，产物在 `packages/` 并发布 Release。

## 逆向参考

实现方法参考 `com.axs.bigtime_5.2.0-81`：
- 宿主：`CSProminentTimeView` / `SBFLockScreenDateView` / `_UIAnimatingLabel`；
- 通知回缩：`NCNotificationListView` / `NCNotificationStructuredListViewController` / `CSCoverSheetViewController`；
- 可变字体：运行时 `CTFontCopyVariationAxes` 读轴 → `CTFontDescriptorCreateWithAttributes(kCTFontVariationAttribute)` → `CTFontCreateWithGraphicsFont`，按 `CTLineGetTypographicBounds` / `CTLineGetBoundsWithOptions` 度量撑 frame，不用 transform。

本插件不包含参考包的玻璃/折射/染色/渐变/背光（backboardd）等任何效果。
