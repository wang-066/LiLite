# LiLite 1.0.26 公开源码优化方案（第一轮）

- 基线：公开源码快照 `main`（upstream `9005fe3`），并保留 fork 里的 Codemagic 配置
- 目标：先修 AVPlayer 后台自动连播，再做一处低风险解析优化；其余后置
- 约束：不引入新框架、不改 UI 行为、不改版本号、不冒充 1.0.80；每项改动可单独回滚

## 本轮改动

### 1. AVPlayer 后台自动连播：补音频会话激活

**现状**

- `PlayerModel.startClock()` 只调用了 `AVAudioSession.setCategory(.playback, mode: .moviePlayback)`，没有 `setActive(true)`（`Sources/PiliNative/Playback/PlayerModel.swift:556`）
- AVPlayer 的 `.readyToPlay` 回调使用 `self.player.play()`（同文件 `:1061`）
- MPV 路径在 `MPVPlayer.activateAudio()` 里显式执行 `setCategory` + `setActive(true)`（`Sources/PiliNative/Playback/MPVPlayer.swift:206-208`）
- 现象：视频在后台/锁屏播完，`queueEnd` 切到下一集后不自动起播；这是待验证的高概率根因，不是已证实的结论

**改动**

1. 在 `VideoTransport` 增加 `activateAudioSession()`，只执行 `AVAudioSession.sharedInstance().setActive(true)`。`PlayerModel.startClock()` 现有的 `setCategory` 保留不动，避免改掉其他 AVPlayer 入口依赖的类别设置语义
2. `PlayerModel` 增加一个私有起播入口（例如 `startPlayback()`）：先调用 `VideoTransport.activateAudioSession()`，再调用 `engine.play()`；仅在真正起播时使用：
   - `observe(_:autoplay:)` 的 `.readyToPlay` 分支，且必须在 `if autoplay && self.wantsStart` 成立时调用
   - `toggle()` 的起播分支，且必须放在 `ListenQueue.shared.stop()` 之后（`ListenQueue.stop()` 会关闭会话）
   - `seekThenPlay` 的完成分支
   - 播完自动下一集 / 单曲循环后的 restart 分支
3. 预加载、暂停时的 `.readyToPlay`（`autoplay == false` 或 `wantsStart == false`）不调用激活，避免抢占听视频/直播或其他 App 的音频
4. 暂时保留现有 `player.play()` 调用，不改成 `playImmediately(atRate:)`；先验证 `setActive(true)` 是否解决问题，若真机仍不自动起播，再在自动切集分支单独评估
5. 不改 `VideoTransport.background` 的后台策略，不改 `MPVPlayer` 的播放逻辑

**验证**

- 构建：Codemagic 当前只产出 unsigned IPA；真机安装由景用现有的 Sideloadly / AltStore 个人签名完成（本机没有 macOS/Xcode，无法在本地安装）
- 先复现：用上一版 22.48 MiB 的 IPA 复现“后台当前集播完、下一集不播”
- 新包真机手测（景负责，iPhone）：
  1. AVPlayer 线路后台/锁屏播放，当前集结束后确认自动下一集出声
  2. 单曲循环、暂停/继续、锁屏控制各一次
  3. 音频中断（来电/其他 App 抢占）恢复
  4. MPV 线路后台连播回归
- 若新包仍失败：记录 `queueEnd` 是否被调用、切集后 `wantsStart` / `timeControlStatus` / `player.rate`、`setActive(true)` 是否抛错，再决定下一步；不把“缺 setActive”当成既成事实
- 如果景无法进行真机验证：本轮只能确认构建通过，AVPlayer 修复标记为“未验收”，不进入后续重构

**风险**

- 音频会话与听视频 `ListenQueue`、直播、MPV 共享，激活只能发生在真正起播瞬间，不能放到预加载阶段
- `toggle()` 必须先停止 `ListenQueue` 再激活并播放，顺序反了会互相抵消
- 若真机仍有问题，回滚本项只涉及一个新增 helper 和几个起播调用点，不影响其他播放状态

### 2. BiliAPI 成功响应只解码一次

**现状**

`BiliAPI.read` 先解码 `Status` 检查 `code`，再解码 `Envelope<T>`（`Sources/PiliNative/Network/BiliAPI.swift:97-109`）。成功路径对同一份 `Data` 做两次 JSON 解析；首页推荐、评论、空间等大响应会多扫一遍。

**改动**

1. 成功路径先只解码一次 `Envelope<T>`，在同一个解码结果里检查 `code`、`data`、`result`
2. 仅当 `Envelope<T>` 解码失败时，再用同一个 `JSONDecoder` 解码 `Status` 获取服务端错误码/错误文案
3. 错误行为保持：
   - `code != 0` 时仍调用 `DiagnosticJournal.network`，抛出相同的 `ServiceError.readFailure`
   - `Envelope<T>` 解码失败且 `Status.code != 0`：抛服务端错误
   - `Envelope<T>` 解码失败且 `Status.code == 0`（或 `Status` 也解码失败）：重抛原 Envelope 的 `DecodingError`，不退化成“没有返回数据”
   - `code == 0` 但 `data` 和 `result` 都为空：仍抛“没有返回数据”
4. 每次 `read` 调用内只创建一个 `JSONDecoder`，不新增跨请求共享的解码器
5. 不修改 `fetch` 的重试、账号校验、代理和缓存逻辑

**验证**

- Codemagic build 通过
- 真机 smoke：首页、评论区、空间/视频详情加载正常；断网或接口返回错误时仍显示原错误文案
- 本机没有 Swift 工具链、App target 没有测试 target，本轮不加解码单测；风险控制以“只调整解码顺序、错误分支逐条对照”+ 构建 + 手工 smoke 为准
- 如果烟测发现错误文案或空数据行为变化，优先回滚本项，不把它和 AVPlayer 修复绑在一起发布

### 3. 暂缓：视图生命周期任务

`Discover/PGCHome.swift:155` 和 `Social/FeedPeoplePanel.swift:104` 的 `.onAppear { Task ... }` 确实会脱离视图生命周期，但直接改成 `.task` 会踩一个坑：

- 这些 Task 挂在 `busy` 为真时会从视图树消失的 `Color.clear` / `Button` 上
- `more()` / `loadMore()` 一开始就设 `busy = true`，SwiftUI 移除承载任务的条件视图，任务随即被取消
- 请求结果被丢弃、分页不前进，随后任务再次出现，形成同一页无限重试

因此本轮不改；后续如需优化，必须把 `.task` 挂在 `busy` 切换时不会消失的稳定祖先视图，并用明确的分页 token 驱动；不能简单替换。

## 暂缓（不在本轮）

1. **统一 PlayerModel 的 MPV/AVPlayer 结束状态机**：改动面大，需要真机回归所有重复模式、队列、睡眠定时和中断分支
2. **首页 `NavigationChrome.fraction` / `HomeSearchMotion` 重绘优化**：需要先在真机/模拟器用 Instruments 确认；不能只凭源码推测改整个 feed 容器
3. **Swift 6 并发迁移、全局 JSONDecoder 复用、全量图片/网络缓存重构**：长期技术债

## 交付顺序

1. 先实现第 1 项并构建；交付 unsigned IPA，景用 Sideloadly/AltStore 签名安装验证
2. 再实现第 2 项并构建，做首页/评论/错误提示 smoke
3. 两项验收后再决定是否进入“结束状态机统一”和首页性能专项
