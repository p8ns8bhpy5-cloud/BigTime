# 锁屏时间 (BigTime)

隐藏系统锁屏时间、日期、星期，替换为**时钟 / 分钟 / 日期 / 星期 / 自定义文本**五个自定义标签；时间中间不显示冒号，时钟与分钟各自独立位置、字号、粗细、颜色、字体，改动实时生效，无需注销。

## 环境

- rootless Tweak：nathanlr（Serotonin 系）半越狱，iOS 17.0；ElleKit / Substrate 兼容注入
- 注入进程：仅 `com.apple.springboard`（见 `BigTime.plist`）
- 偏好域：`com.xiaoyu.bigtime`；日志：`/var/mobile/BigTime.log`

## 功能

- 双保险隐藏系统锁屏时间、日期、星期：候选私有类 hook + 视图树文本特征遍历兜底；日期 / 星期仅在组开关开启时隐藏（关闭开关恢复原生，不会被时间隐藏链连带隐藏）
- **双时间（v57）**：时间功能拆为**时间1 / 时间2** 两套独立配置，各自单独开关且**互斥**（打开时间1 自动关闭时间2，打开时间2 自动关闭时间1，设置面板开关自动写回联动）；都关闭则锁屏不显示自定义时间。拉伸滑杆作用于当前激活的时间组
- 时间**拆分开关**（`TimeSplit`，仅时间1）：打开=拆成**时钟 / 分钟**两个独立标签（中间不显示冒号），分钟默认位于时钟右侧 +25pt、Y 与时钟相同，也可用 `/` 手动指定；关闭=合并为完整时间（带冒号），输入框 `/` 后的数值不生效
- 时间位置 / 字号 / 粗细 / 颜色 / 字体可分别设置（时间1 用 `/` 分成两段，前段时钟、后段分钟；时间2 为单段）；时间粗细 6 档（细体 / 常规 / 中等 / 半粗 / 粗体(默认) / 特粗）
- **玻璃时钟（v58，BigTime 式，仅时间2）**：`Time2GlassEnabled` 开启后，时间文字背后用 CABackdropLayer+CAFilter 渲染真毛玻璃，7 项参数可调：边缘宽度 / 模糊强度 / 浅色染色 / 深色染色 / 玻璃厚度 / 折射系数 / 折射强度（折射为近似映射）
- **预设字体（v58，BigTime 式，仅时间2）**：`Time2VFEnabled` + **选择字体 / 导入字体**（枚举 `/var/mobile/BigTime/Fonts`、文件 App 导入）+ 可变字体 5 轴滑杆（粗细 1–1000 / 大小 0.5–3.0 / 宽度 60–100 / 高度 100–500 / 柔和 0–100，对应 fvar 的 wght/wdth/HGHT/SOFT）；普通字体宽度高度回退几何拉伸
- **选择 / 导入字体（v58，全部换字体处）**：时间1 / 时间2 / 日期 / 星期 / 自定义文本的字体均改为“选择字体 / 导入字体”入口，选择列表实时刷新并写回生效，导入自动拷贝到字体目录并选中
- 日期、星期合并为同一设置组：组内总开关**开启时隐藏原生日历（日期 / 星期）并显示自定义日期星期**，关闭则恢复系统原生日期和星期（时间标签、自定义文本、widget、锁头照常工作）；日期 / 星期共用一个英文开关；日期 / 星期 / 自定义文本仍为 1–4 四档粗细
- 自定义文本标签：位置 / 字号 / 粗细 / 颜色 / 字体独立
- 系统原生锁屏小组件（widget）与锁头图标合并为同一设置组：widget 单一垂直偏移（正下移 / 负上移 / 0 原位）；锁头位置合并为 `X,Y` 输入（0,0 原位）并整体缩放；只移动原生 widget 卡片与锁头，不碰通知列表与计数指示器
- 锁头（v52 恢复 v48 方案）：布局回调内按 `X,Y` 直接移动 center、transform 只做缩放；解锁瞬间经 `SBLockScreenManager setLocked:` 进入约 1.2s 锁定期并还原原位，飞散动画从原位开始（已移除 SBUIProudLockIconView setAlpha 兜底通道，避免与系统动画争夺）
- 无条件隐藏原生解锁提示词（向上轻扫以解锁 / 向下看以解锁 / 向上轻扫以打开 / 编辑等，两个专用容器在挂载早期即强制隐藏并每轮兜底）；**隐藏充电大图标（v57 加回，hook CSBatteryChargingView / CSBatteryChargingRingView 全回调强制隐藏，参考 lynxtwo 电池视图隐藏）+ 自动隐藏底部电量百分比文字**；通知列表 / 通知卡片内文本一律不参与提示词与电量规则
- **功能设置（v58）**：锁屏快捷键三项——隐藏背景保留功能（`QuickHideBg`，去掉圆形毛玻璃底、图标与点击仍可用）/ 隐藏手电筒背景+图标（`HideFlashlight`）/ 隐藏相机背景+图标（`HideCamera`），基于 CSQuickActionsButton 内部 UIVisualEffectView 背景 + UIImageView 图标实证结构
- **农历替换运营商（`LunarCarrierEnabled`，仅锁屏）**：开启后把锁屏状态栏运营商文字替换为农历月日（不含生肖年，白色粗体，沿用原农历插件默认外观）；只替换锁屏（状态栏内、局部 y>10），桌面顶部任务栏不替换；关闭或总开关关闭即恢复原生运营商。插件加载即读缓存，启动短时机主动补扫状态栏标签，注销 / 重启后立即生效，无需等待延迟兜底。换算模块见 `Sources/lunar.h/.m`（1900–2100 农历表，闰月加「闰」前缀）
- 跟随锁屏动作：锁屏出现时挂载、置顶、刷新样式并启动定时器；锁屏消失时停止定时器；视图重建后自动重挂；高频缓存指针重放位置 + `setFrame:` 拦截，避免亮屏 / 拖动通知 / 解锁失败状态切换时闪回原生位置
- 设置改动经 Darwin 通知切主线程实时刷新，无需 respring

## 偏好键（域 `com.xiaoyu.bigtime`）

- 总开关：`Enable`（`1` 开启，`0` 关闭；关闭后插件完全不生效并恢复系统原生锁屏）

### 时间1（拆分开关 `TimeSplit`；`/` 分隔可选，前段时钟、后段分钟；与时间2 互斥）

- `Time1Enabled`：时间1 开关（默认 1）；打开时自动关闭时间2
- `TimeSplit`：`1` 拆分时钟 / 分钟（中间不显示冒号）；`0`（默认）合并为完整时间，`/` 后的数值不生效
- `TimeXY`：`时钟X,时钟Y`；拆分时若只填一段，分钟自动 `X+25`、Y 相同；也可填 `时钟X,时钟Y/分钟X,分钟Y` 手动指定分钟位置（逗号前水平中心点、逗号后顶部）
- `TimeSizeWeight`：`时钟大小,时钟粗细/分钟大小,分钟粗细`（粗细 1 细体 / 2 常规 / 3 中等 / 4 半粗 / 5 粗体[默认] / 6 特粗）
- `TimeColorHex`：`时钟色号,时钟透明度/分钟色号,分钟透明度`（透明度 0–100）
- `TimeFont`：时间1 字体（“选择字体”写入；`/` 分隔时钟/分钟）
- `TimeStretchH`：纵向拉伸 / 拉长系数，滑杆 0.5–2.0，默认 1.0；作用于当前激活的时间组

### 时间2（与时间1 互斥；合并完整时间显示）

- `Time2Enabled`：时间2 开关（默认 0）；打开时自动关闭时间1
- `Time2XY`：位置 `X,Y`（默认 40,150）
- `Time2SizeWeight`：`大小,粗细`（默认 56,5）
- `Time2ColorHex`：`色号,透明度`（默认 FFFFFF,100）
- `Time2Font`：字体文件，留空系统字体
- `Time2Glass`：`1` 时间2 开启毛玻璃背景（参考 BigTime）

### 日期与星期（同一组，共用总开关与英文开关）

- `DateWeekEnabled`（`1` 开启自定义日期星期 / `0` 恢复原生日期星期，默认 1）
- `DateWeekEnglish`（`1` 英文 / `0` 中文；兼容旧 `DateEnglish` / `WeekEnglish`，任一为 1 视为开启）
- 日期前缀 `Date`：`DateXY`、`DateSizeWeight`（粗细 1–4）、`DateColorHex`、`DateFont`
- 星期前缀 `Week`：`WeekPrefix`（中文前缀，默认“周”）、`WeekXY`、`WeekSizeWeight`（粗细 1–4）、`WeekColorHex`、`WeekFont`

### 自定义文本（前缀 `Custom`）

- `CustomText`（留空不显示）、`CustomXY`、`CustomSizeWeight`（粗细 1–4）、`CustomColorHex`、`CustomFont`

### 小组件与锁头（合并一组）

- `WidgetOffset`：小组件垂直叠加偏移，正下移 / 负上移 / 0 原位
- `LockXY`：锁头 `X,Y`（0,0 保持系统原位；兼容旧独立 `LockX` / `LockY` 单键）
- `LockScale`：锁头缩放，1 原始大小

### 功能设置

- `QuickHideBg`：隐藏快捷键圆形毛玻璃背景，保留图标与点击功能
- `HideFlashlight`：隐藏手电筒快捷键（背景 + 图标）
- `HideCamera`：隐藏相机快捷键（背景 + 图标）
- `LunarCarrierEnabled`：`1` 把锁屏状态栏运营商替换为农历月日（不含生肖年、白色粗体）；`0`（默认）保持原生运营商；仅作用于锁屏，桌面任务栏不替换

坐标以屏幕左上角为 (0,0)，向右 X 增加、向下 Y 增加；颜色格式 `六位十六进制,透明度`（`#` 可省略），透明度 0 全透明、100 不透明。

## 目录

- `Hooks/BigTime.xm` —— 主 tweak：隐藏原生视图、容器与标签、生命周期、定时器、小组件/锁头移动、附加元素隐藏、偏好实时刷新、诊断日志
- `Sources/clockformat.h/.m` —— 时间 / 日期 / 星期格式化纯函数
- `Sources/lunar.h/.m` —— 公历 → 农历月日换算纯函数（不含生肖年，供运营商替换使用）
- `BigTimePrefs/` —— 设置 bundle（PSListController + specifier plist）
- `BigTime.plist` —— 注入 Filter（仅 SpringBoard）
- `layout/.../BigTimePrefs.plist` —— 设置入口注册

## 编译出 deb

Linux 本机编不出 arm64e，必须用 GitHub Mac runner：

1. 新建 GitHub 仓库（private 也可）；
2. 把本目录全部文件上传到仓库根目录 `main` 分支；
3. Actions 自动运行 `.github/workflows/build.yml`（macos-15 + Xcode 16.4，`sh build.sh rootless`）；
4. 在 Actions artifact 或 Releases 下载 `*.deb`；
5. Sileo 安装后 respring。

## 调试

- 日志：`/var/mobile/BigTime.log`（Filza / SSH / Sileo 终端查看）
- 首次安装后先看 `[DIAG]` 行，确认被隐藏原生标签的真实类名与层级路径；把结果回填工程上下文后，可裁剪 `Hooks/BigTime.xm` 里的候选 hook 类与候选通知名。

## 真机待核对项（首版诊断后收敛）

- iOS 17.0 锁屏时间 / 日期 / 星期标签与容器的真实私有类名（当前为候选 hook + 文本遍历兜底）
- 锁屏出现 / 消失的真实通知名与控制器生命周期方法
- 默认坐标在具体机型上的初始位置，首次进设置按实测微调 X/Y
- 充电大电池图标隐藏需插电真机验证：日志 `[CHARGE-DIAG]` / `[HIDE-CHARGE-ICON]` 行确认插电时大图标确在提示容器内（当前按容器隐藏 + 提示容器内大 UIImageView 叶子兜底隐藏双保险实现）
