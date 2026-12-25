# 首页/底栏未读角标总开关方案

- 目标：在设置里增加一个独立开关，一次隐藏顶部铃铛、底部“动态”和“我的”三处未读红色角标
- 基线：当前工作区（包含尚未编译的功耗优化改动）
- 默认值：`false`，关闭时行为与当前完全一致
- 约束：不改消息入口、未读数据和后台轮询；不改 `ProfileView` 的角标；不引入新框架

## 现有能力说明

`设置 → 未读提醒` 已有“动态”和“消息”两个下拉，选项为“隐藏 / 红点 / 数字”。把两个都设为“隐藏”时，三处角标已经都会消失，并且 `PiliNativeApp` 会停止对应的未读轮询。

本方案新增的是一个 **总开关**：它不改变用户的“红点/数字”单选状态，只临时隐藏这三处显示；关掉总开关后恢复用户原来的红点/数字设置。这样和现有两个下拉不冲突，但功能上有重叠，属于便利性选项。

## 改动

### 1. 共享 key

在 `Sources/PiliNative/Social/UnreadTotals.swift` 增加：

```swift
static let hideHomeBadgesKey = "badge.hideHomeAndTabs"
```

`UnreadTotals` 是现有未读角标相关常量的集中位置，避免在多个视图里散落字符串。

### 2. 设置页开关

文件：`Sources/PiliNative/Social/UnreadIndicators.swift` 的 `BadgePreferences`

- 增加 `@AppStorage(UnreadTotals.hideHomeBadgesKey) private var hideHomeBadges = false`
- 在 `Section("角标")` 里，现有两个 picker 后面增加一个 `SettingToggle`：
  - 标题：`隐藏首页和底栏未读角标`
  - 符号：`bell.slash`
  - 颜色：`.red`
  - 绑定：`$hideHomeBadges`
- 不删除现有“动态/消息”两个 picker；不改变 `badge.periodic`、`badge.minutes` 等设置

### 3. 顶部铃铛

文件：`Sources/PiliNative/Library/Feed.swift` 的 `HomeBellItem`

- 增加 `@AppStorage(UnreadTotals.hideHomeBadgesKey) private var hideHomeBadges = false`
- 只在 `!hideHomeBadges` 时计算 `UnreadTotals.label(...)`
- 打开开关时 `unread` 为 nil，不显示红色胶囊/数字
- 保留铃铛图标和 `NavigationLink { Inbox() }`；未登录时不显示铃铛
- `@EnvironmentObject indicators` 保留（未读数据还被其他视图使用）

### 4. 底部 tab

文件：`Sources/PiliNative/PiliNativeApp.swift`

- 增加 `@AppStorage(UnreadTotals.hideHomeBadgesKey) private var hideHomeBadges = false`
- 在 `body` 里直接读取 `hideHomeBadges`，并把条件闭包传给 `MainNavShell`：
  - 打开时传 `{ _ in nil }`
  - 关闭时传原来的 `badge` 方法引用
  - 这样读取发生在 `PiliNativeApp.body` 的求值中，不依赖闭包内部读取 `@AppStorage` 来触发刷新
- `badge(_:)` 仍负责动态/消息两个 tab 的角标计算；保留 `MainNavShell` 的 `.badge(badge(tab))` 接线，保证关掉开关后恢复原来的数字/红点

### 5. 备份与设置值注册

文件：`Sources/PiliNative/Settings/PlaybackPreferences.swift`

- 把 `badge.hideHomeAndTabs` 加入 `PlayerPreferenceValues.flags` 列表（可使用 `UnreadTotals.hideHomeBadgesKey`，保证和 `@AppStorage` 同一个 key）。
- 这样 `PlayerPreferenceValues.current` 会把它导出到 `NativePrefs.controls`，`validate` 会把它当作合法 flag，`apply` 会写回或清除它；设置备份的 `piliNative` 字段会自动携带，无需修改 `BackupFormat.swift`。
- **不要**在 `BackupFormat.swift` 新增 `hideHomeBadges` 字段：这是本地新增设置，没有对应的上游备份 schema；只加字段会导致导出取不到值，且手工制造的字段会被 `validate` 拒绝。

## 明确不改

- `UnreadIndicators` 的 `track`、网络轮询和 `badge.*` 原有模式设置
- `ProfileView` 中“底部没有首页 tab 时”的消息中心角标
- `MainNavShell` 的 tab 结构、图标、命名
- 顶部头像的 `eye.slash.fill` 标记
- `BackupFormat.swift` 的字段映射
- 任何播放、功耗优化代码

## 验证

- 总开关默认关闭：顶部铃铛、动态、我的三处角标和现在一致
- 打开总开关：三处角标消失；铃铛仍在，能进消息中心；底部三 tab 可正常切换
- 关闭总开关：按原有“红点/数字”模式立即恢复
- 原有“动态/消息”下拉仍可单独控制各自角标
- App 重启后开关保持
- 用设置备份导出后，在全新 `UserDefaults` 或另一台设备导入，总开关状态恢复
- 修改设置的值时，底部 badge 不需要切 tab 或重启就刷新
- `ProfileView` 在无首页 tab 布局下仍有自己的消息角标（与本次三处屏蔽范围区分）
