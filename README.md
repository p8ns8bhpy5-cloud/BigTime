# 锁屏大时间拉长 BigTime（com.xiaoyu.bigtime）

仿 iOS 26 锁屏大时间拉长：用 axs66.otf（SF Adaptive Soft Numeric 可变字体）的
**HGHT 高度轴拉长 / wdth 宽度轴 / wght 粗细轴**，把锁屏居中大时间做成修长形态。
**无玻璃、无模糊、无染色、无渐变**——只做字体形态。

> 本版（v1.0.0-6）改用与真机稳定的 LockTime 同一套架构：
> 不替换系统 `_UIAnimatingLabel` 的字体（那条路在 iOS17 会崩），而是隐藏原生
> `CSProminentTimeView`，在共同父容器 `CSProminentDisplayView` 上自建大 UILabel，
> 跟随父容器继承锁屏上滑/视差 transform；GCD 定时器高频重放对抗系统重置。
> 纯 runtime（Logos internal generator，`method_setImplementation`），不链接 CydiaSubstrate。

## 功能

- **拉长（HGHT 轴 100–500）**：数字纵向拉长，默认 100，建议 150–300。
- **宽度（wdth 轴 60–100）**：该字体 wdth 物理上限为 100（默认最宽），数值越小越窄。
- **粗细（wght 轴 1–1000）**：字重轴，默认 400。
- **字号 / 水平中心 / 顶部 Y / 颜色**：面板直接填数值，默认对齐原生大时钟。
- **字体文件**：默认内置 axs66.otf；支持从“文件”App 导入 ttf/otf/ttc 到
  `/var/mobile/BigTime/Fonts`，自动枚举选择。
- 改设置即时生效（Darwin 通知 + 主线程刷新），无需注销。
- 通知上滑回缩为预留项，本版默认关闭，待拉长稳定后再以安全方式补回。

## 目标环境

- iPhone 13（iPhone14,5 刘海屏）/ iOS 17.0 / NathanLR（Serotonin rootless）+ ElleKit。
- 仅注入 `com.apple.springboard`，普通 SB tweak。
- 安装路径：deb 实体放 `/var/jb/Library/MobileSubstrate/DynamicLibraries/`，
  postinst 运行时复制一份到 `/var/jb/usr/lib/TweakInject`（双目录扫描兼容）。

## 面板

设置 → 锁屏大时间。全部使用文本输入框（PSEditTextCell）直接填数值，
与 LockTime 面板一致；字体导入走系统“文件”App 选择器。

## 日志

`/var/mobile/Library/BigTime.log`（面板可复制路径 / 清空）。
