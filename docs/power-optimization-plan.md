# LiLite 2.0 功耗优化方案（音频会话、直播轮询、自定义音频时钟、15Hz 业务时钟）

- 基线：当前 `main`（已包含 AVPlayer 后台连播修复 `06778c9`）
- 范围：上一轮功耗审计编号 **1、5、6、7**（1=音频会话释放，5=直播间尺寸轮询）
- 约束：不引入新框架；不改 UI 行为、播放格式支持、版本号；每项独立提交、可单独回滚
- 说明：若“1 5”是指 1–5 全部，请补上 2（5 秒历史心跳）、3（全局强制 120Hz）、4（在线人数 10 秒轮询）

## 1. 统一音频会话生命周期

### 现状

`AVAudioSession` 激活/关闭散落在多个播放器：

- `PlayerModel` 起播时 `setActive(true)`，暂停/`stop()` 不释放
- `MPVPlayer.load()` 无条件 `activateAudio()`，包括 `autoplay=false` 的预加载；`pause()` 不释放
- `ListenQueue` 自己 `setActive(true/false)`；暂停不释放，只有 `resetPlayer` 释放
- `NativeLivePlayback`、`DownloadViews`、`ArchiveSourceEditor` 等 AVPlayer 入口直接 `play()`
- 只有 `ListenQueue` 和 `SleepTimer` 有 `setActive(false)`

结果：暂停后音频会话可能保持 active，影响其他 App 输出并保持音频硬件工作；后台自动暂停 (`VideoScenePause`) 也绕过了释放逻辑。

### Coordinator 设计

新增 `Playback/AudioSessionCoordinator.swift`（`@MainActor final class`，单例）：

- 维护：
  - `observed`：`ObjectIdentifier -> (weak engine, observation)`；AVPlayer 用 `NSKeyValueObservation` 观察 `timeControlStatus`（避免 `publisher(for:)` 长期持有 AVPlayer），MPVPlayer 用 `statePublisher` 的弱捕获订阅
  - `starting`：`ObjectIdentifier -> 1.5 秒启动租约`
  - `active`、`forcedOff`、一个关闭宽限 Task
- `wantsActive` 为真当且仅当：有未过期 `starting` 租约，或任一已观察 engine 的 `timeControlStatus != .paused`（`.playing` / `.waitingToPlayAtSpecifiedRate` 都算），且当前没有系统音频中断
- **状态机双向闭合**：`reconcile()` 在 `wantsActive` 从假变真**以及**每个状态事件后都执行 `setActive(true)`；`willPlay()` 只是提前建立启动租约，不是唯一激活入口
- 启动租约在 engine 真正进入非 paused 后移除；1.5 秒内未起播则租约过期，重新读 live 的 `wantsActive` 后决定是否关闭
- 关闭宽限：`wantsActive` 变假后等待约 350ms，到期时**重新计算** `wantsActive`（不是按旧采样关闭）；有新的 `willPlay` 或 engine 起播就取消
- `willPlay` 必须在 `setCategory` 之后、真正 `play()` 之前调用；`setCategory` 仍由各入口负责，不改变听视频的 `.default` 和视频的 `.moviePlayback`
- 处理 `AVAudioSession.interruptionNotification`：开始中断时设置 `interrupted` 并禁止 `reconcile` 激活；结束时只清除标记，不自动恢复播放，由现有 `PlaybackSessionEvents` 的恢复逻辑调用 `willPlay`
- `forceDeactivate()`：给 `SleepTimer` 退出使用；设置 `forcedOff`，清空租约并关闭会话，直到下一次显式 `willPlay` 或所有观测引擎停止
- `setActive(true)` 失败时移除本次启动租约并记录诊断，不偷偷继续；engine 状态/失败由状态观察处理
- 所有观察、状态变化、`@Published` 更新都在 MainActor；KVO/Publisher 回调不直接改状态，统一 `Task { @MainActor in }` / `receive(on: RunLoop.main)`
- `observe(_:)` 按 engine `ObjectIdentifier` 幂等；重复 observe 不叠加订阅；`unobserve(_:)` 取消观察并清理 `starting`；所有弱引用为 nil 的条目在 reconcile 时清理（不把旧的 AVPlayer/MPVPlayer 留在内存里）

### MPV 自动起播和失败路径（必须闭合）

- `MPVPlayer.load()` 只设置 category，不再无条件 `activateAudio()`
- `MPVPlayer.load(autoplay: true)` 在 `core.load` 前调用 `willPlay(self)`；`autoplay: false` 不激活
- `MPVPlayer.load` 更新 `state` 后主动 `changes.send()`，让协调器看到 paused/loaded/failure 变化
- `MPVPlayer.timeControlStatus` 把 `state.failure != nil` 视为 `.paused`（或 onFailure 时 pause），否则失败等待会让 `wantsActive` 永远为真
- `MPVPlayer.play()` 也调用 `willPlay(self)`，覆盖手动恢复和内部 `playImmediately` 恢复路径
- 切清晰度/线路时：旧 `stop()` 可安排关闭，但新 `load(autoplay: true)` 的 `willPlay` 必须取消它；如果新流加载期间已关闭，加载后的 `willPlay` 负责重新激活。关闭宽限到期必须读 live `wantsActive`

### 需要接入的起播/恢复入口（全部走 willPlay）

| 入口 | 改动 |
|---|---|
| `PlayerModel` | `init`/加载 `observe(engine)`；`startPlayback()` 调 `willPlay(engine)`；暂停/停止由状态监听收敛；`deinit`/`leavePlaybackPage` 清理 observer |
| `VideoTransport` | `prepare` 只做幂等 `observe(player)`，删除 `activateAudioSession()` 直调；不重复注册 |
| `MPVPlayer` | 如上，`load`/`play` 和失败语义一起改 |
| `ListenQueue` | `observe(player)`；**willPlay 放在实际 `playImmediately` 前**（item ready 的 629-632、resume 的 320-333、start 的 461-468 建桥后不要在准备阶段提前建立长租约）；删除 `setActive(true/false)` 直调；暂停由状态监听释放 |
| `NativeLivePlayback` | `willPlay(p)` 放在 `p.play()` 前；`clearPlayer`/`stop` unobserve |
| `DownloadViews` | 每个 `p.play`/`player.play` 前 willPlay；页面退出 unobserve |
| `ArchiveSourceEditor` | 两个独立 AVPlayer 创建后 observe，`p.play()` 与 resume 的 `playImmediately` 前 willPlay；dismiss 时 unobserve |
| `SponsorDraftEditor` | 独立预览不论底层是 AVPlayer 还是 `MPVPlayer.previewCopy()`，创建/恢复时都 observe+willPlay；取消/关闭时 unobserve（MPV 引擎的 previewCopy 也要注册，不能只依赖 willPlay 租约） |
| `PlayerGestures`（model=nil 分支）、`PlayerKeyboard` 的默认 play、`PlayerViewport`、`SystemMediaControls` 默认 play 等 | 用统一 `AudioSessionCoordinator.shared.play(player)`-风格封装，替换裸 `player.play()` / `playImmediately`；`SystemMediaControls` 默认闭包必须调用 willPlay |
| `Cast`、`OfflineDecoderItem` 等直接恢复点 | 裸 `playImmediately` 前补 willPlay |
| `PlaybackSessionEvents` | 中断恢复的 `setActive(true)` 改为 `willPlay(player)` 再 `playImmediately` |
| `VideoScenePause` | 后台自动暂停后由状态监听释放；回前台恢复、PiP 恢复前 willPlay |
| `SleepTimer` | 退出改用 `forceDeactivate()` |

### 验证

- Codemagic 构建通过
- 真机：
  1. 视频播放中暂停，其他 App/系统音乐应恢复可播；继续播放恢复音频
  2. 离开详情页、切集、播完结束不残留 active 会话
  3. 默认 MPV 自动起播、切清晰度/线路、自动下一集不静音
  4. 听视频取流超过 1.5 秒仍能起播（租约过期后能重新激活）
  5. 后台自动暂停回前台、PiP、锁屏/控制中心恢复
  6. 来电/耳机拔出中断后恢复
- 观察者释放：退出页面后协调器记录中的 engine 数量回到预期；不出现重复回调
- 失败回滚：只回退 coordinator 和各入口成对 commit

## 5. 直播间 1 秒轮询尺寸改为 KVO

- `NativeLivePlayback` 增加 `@Published private(set) var pictureSize = CGSize.zero`
- 监听当前 `AVPlayer` 的 `currentItem` 和 `AVPlayerItem.presentationSize`（`.initial`/`.new`）；回调统一切 MainActor 再写
- **切清晰度/线路/重连时保留上一个非零 size**，直到新 item 首个非零尺寸到达，避免竖屏直播切线路闪回横屏
- `stop()` 不负责清零；只有打开不同房间（room/identity 变化）或离开直播间页面时才清零。`LiveViews` 的 qn/reload task 先 `stop()` 再 `open` 同一房间时必须保留旧 size；可在 `open` 里检测房间身份变化后清零，或增加 `stop(clearSize:)` 供页面退出调用
- `LiveViews` 删除 1 秒 Task 和 `@State streamSize`，直接读 `transport.pictureSize`
- 新 item 替换时 invalidate 旧尺寸观察；stop/deinit 清理，但不在同房间重连时清 `pictureSize`

验证：横屏/竖屏直播、切清晰度/线路/重连布局不闪；退出房间无 observer 泄漏。

## 6. `ClockAudioFeed` 自适应等待

### 现状

生产任务在 ring 满时仍固定 sleep 10ms/5ms，稳定期约 100～200 次唤醒/秒。`ClockAudioSupply.target` 目标水位至少约 3 秒音频，capacity 约 8 秒。

### 设计

- 定义 `waitForRoom(target:)`，只在 **`buffered > target`** 时等待：
  - `remaining = buffered - target`
  - `seconds = remaining / (rate * max(0.1, speed))`（当前 speed 由 `state.speed()` 取得）
  - `sleep = min(250ms, max(10ms, seconds))`，避免 0 忙等，也避免一次睡过目标水位
- 分支规则：
  - `queue.isEmpty` 且 `buffered >= target`：用 `waitForRoom`，醒来重新读 speed/buffer
  - `next < end`（ring 满，部分写入）：用 `waitForRoom`
  - `first > next` 的 gap 填充：ring 满且 `buffered > target` 用 `waitForRoom`；否则保留 5ms 保护等待
  - `buffered <= target`：不等待，继续取下一段/写入
- `prime` 的启动等待保持现状；`ClockPCM`、环形缓冲、设备时钟、underrun 判断不变
- 本轮不在实时音频回调里接 Swift 信号量/锁唤醒，避免 RT 线程风险；先把唤醒从约 100～200 次/秒降到稳定期最多约 4 次/秒，后续再看是否需要事件驱动
- 验证：
  - 播放 5 分钟以上，观察无 underrun、无音画漂移、弹幕同步正常
  - 0.5x/2x 切换、seek、切集
  - 诊断汇总中记录生产循环 wake 次数，确认从百次级降到个次级（不逐次写日志）

## 7. `startClock` 条件频率

- 默认业务时钟降到 **4Hz**（250ms），`setCategory` 从时钟安装路径移出，保持在加载阶段一次性设置
- 需要 **15Hz** 的条件（任一成立）：
  - `clips`（片头片尾）非空
  - `sponsor`（赞助片段）非空
  - `!cues.isEmpty`（存在字幕，保证 `captionSpan` 变更后 `progress.update(immediate: true)` 的字幕延迟不退化）
- `clips`、`sponsor`、字幕加载/清空后调用时钟重建：先 `removeTimeObserver` 再 `addPeriodicTimeObserver`，避免重复/漏 observer；observer 数量保持 1
- 4Hz 时：进度 UI 仍由 `PlaybackProgress` 限流，弹幕仍是 6 分钟分段加载，历史心跳仍是 5 秒阈值，播放记忆仍是 12 秒阈值
- 15Hz 时行为保持原样（跳过精度、字幕刷新）
- 验证：
  - 无字幕/无跳过：诊断显示 4Hz
  - 有字幕或有跳过：诊断显示 15Hz，字幕切换无肉眼延迟、自动跳过时机不延后
  - 切集、seek、暂停恢复、后台连播 observer 不重复

## 可观察的验证手段（不依赖本机 Xcode）

- 在现有 `DiagnosticJournal` 增加仅在诊断日志开启时写入的**每次播放汇总**（不是逐 tick 日志）：业务时钟频率、是否有字幕/跳过、`ClockAudioFeed` wake 计数、协调器当前 observed 数量/active 变化次数
- 用户真机操作后可在 App 内 `设置 → 诊断日志` 查看汇总；无需 Mac/Instruments
- 无法用真机观察的功耗数值仍不宣称省电百分比；后续有 Mac 时再用 Instruments/PerfDog 对照

## 交付顺序

1. 音频会话 coordinator + 全入口接入（最高风险，先构建并真机回归）
2. 直播间 KVO（小改动）
3. `ClockAudioFeed` 自适应等待（检查音频同步）
4. `startClock` 条件频率（检查字幕/跳过/弹幕分段）

每项单独提交；任一项真机回归失败只回滚该项。
