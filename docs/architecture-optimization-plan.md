# NeoMusic 架构公理优化路线图（四阶段执行文档）

- **创建日期**：2027-01-01
- **基线分支**：`develop`（基线提交 `6b62e58`）
- **评审依据**：Carbon 全模块 MIT 公理设计评审报告（`.gemini-task/20270101-193438/result.md`）与仓库规范 `AGENTS.md`
- **产品目标**：解决真实用户反馈的离线下载/混合歌单状态异常、降低后续密集迭代新功能的回归风险、降低开源社区 fork 后的架构理解与维护心智负担。

---

## 核心工程纪律（全程不可违反）

1. **严禁混改底座与上层音频特性**：遵循 `AGENTS.md`，阶段 3a（`FFmpegStreamPlayer` 48 kHz 底座对齐）与阶段 3b（`PlaybackAudioBackend` 子状态收敛）必须拆为独立提交并分别验证，绝不同批混改。
2. **老用户数据零损失**：阶段 2（统一逻辑歌曲 ID）必须 100% 兼容旧版持久化数据（收藏、混合歌单、已下载文件记录、持久化播放队列），升级后不丢歌、不乱序、不产生重复曲目。
3. **单模拟器约束**：遵循 `AGENTS.md`，全流程只使用本机现有的 1 台常用 iOS 模拟器，禁止擅自新建模拟器；同一时间只允许一个验证流程占用模拟器。
4. **Do Not Touch 红线（不折腾已稳定核心与第三方豁免区）**：
   - 不将 `CFFmpegAudio`、`SpatialAudioOutputRenderer.m`、`AudioSpectrumAnalyzer.m` 重写为纯 Swift；
   - 不重构 `AutoMix` 算法规划器与 CoreML 推理内部逻辑；
   - 不对 `Core/Netease` 的 EAPI/WEAPI 协议加解密、防御性解析、NCM 解密与 WebKit 登录脚本做破坏兼容性的强类型改写；
   - 不引入 CoreData/SwiftData/Combine/第三方 DI 框架替换现有原生 SQLite 与 `@Observable`；
   - 不把混合歌单的 `PlaylistLocalTrack` 双邻居锚点机制复杂化。
5. **分支与发布守卫**：全程在 `develop` 演进，每个阶段单独验证并形成独立、可回滚的本地提交；未经用户单独授权不执行 `git push` 或远端发布；应用功能/界面/音频改动验证通过后执行 `bash scripts/deploy-device.sh` 原位覆盖安装到已连接真机。

---

## 四阶段执行计划

### 阶段 1：收敛跨模块“30+ 可变闭包袋”为显式领域协议（P0）

- **目标**：消除系统级矩阵中的**耦合环 C**（`App` 组装层通过 30 余个运行期晚绑定可变闭包反向耦合 `Core/Library`、`Features/Player`，以及 `didSet` 隐式重建索引、依赖 `AppRuntime.start()` 顺序的隐式契约）。
- **核心设计参数（DP）改造**：
  1. 在 `Core/Library` 与 `Features/Player` 定义职责内聚、编译期可校验的领域服务协议（而非零散可选 `var` 闭包），包括但不限于：
     - `PlaybackResourceResolving`（统一封装本地文件、在线流、离线缓存降级与四声道跟唱探测/解析）；
     - `PlaybackContinuationProviding`（封装心动/漫游/相似推荐拉取与队列补给）；
     - `ManagedDownloadQuerying`（只读查询托管下载状态、本地路径与在线身份关联）；
     - 将 `OnlineBridge` 从松散可变闭包袋升级为一次性装配的不可变/原子绑定依赖对象，移除分散在各属性 `didSet` 中的隐式索引重建副作用。
  2. 保持静态模块边界零违规（`Core/Library`、`Features/Player` 仍不 `import` `Core/Netease`），确保 `scripts/check-module-boundaries.py` 与 `scripts/check-vendor-notices.py` 全绿。
- **主要涉及范围**：`NeoMusic/App/AppContainer.swift`、`AppRuntime.swift`、`OnlineMusicIntegration.swift`、`DownloadMusicIntegration.swift`、`Home/HomeMusicIntegration.swift`、`ArtistMusicIntegration.swift`、`SearchMusicIntegration.swift`、`NeoMusic/Core/Library/LocalLibrary.swift`、`LocalLibraryRuntime.swift`、`PlaylistLibrary.swift`、`NeoMusic/Features/Player/NowPlayingModel.swift` 及相关扩展与单测。
- **不触碰**：底层音频渲染管线、网络协议、数据持久化格式。
- **验收标准**：
  - `python3 scripts/check-module-boundaries.py && python3 scripts/check-vendor-notices.py` 通过；
  - `bash scripts/verify.sh app` 与 `bash scripts/verify.sh ui` 通过；
  - 核对冷启动队列恢复、游客态起播、切号后推荐续播、已下载曲目离线起播均正常。

---

### 阶段 2：拆分“歌曲逻辑身份（Logical ID）”与“物理播放载体（Backing File）”（P1）

- **目标**：消除系统级矩阵中的**耦合环 B**（云音乐歌曲下载完成或移除下载时，`LibrarySongItem.id` 在 `netease:<owner>:<songID>` 与本地相对路径 `NeteaseDownloads/...` 之间跳变，引发四层 `remapSongReferences` 对账风暴、重复曲目闪现与封面/歌单异常）。
- **前置条件**：阶段 1 已验收合入，且完成独立的旧数据兼容设计审查。
- **核心设计参数（DP）改造**：
  1. **稳定逻辑主键**：具备明确云音乐归属的曲目（含托管下载文件解析出 `NEOMUSIC_SOURCE=netease` + `NEOMUSIC_OWNER_ID` + `NEOMUSIC_SONG_ID` 的曲目），逻辑 `id` 始终维持 canonical online ID；纯用户手动拷入的本地音频继续保持相对路径主键。
  2. **正交物理载体属性**：将本机已下载文件路径作为正交属性（如 `localBackingPath: String?` 或独立载体映射）维护；下载完成仅补充本机载体与音质元数据，删除下载仅清空本机载体，收藏夹、混合歌单、播放队列均无需批量重写主键。
  3. **历史存档无痛迁移**：在 `PlaylistLibrary`、收藏夹与 `NowPlayingQueuePersistence` 读取端保留向后兼容的旧路径归一化层，自动把老版本存盘的 `NeteaseDownloads/...` ID 识别并归并到 canonical online ID，不破坏已有用户数据。
- **主要涉及范围**：`NeoMusic/Core/Library/LibraryIdentity.swift`、`LocalLibrary.swift`、`PlaylistLibrary.swift`、`NeoMusic/App/DownloadMusicIntegration.swift`、`OnlineAccountPlaylistWriter.swift`、`NeoMusic/Features/Player/NowPlayingQueuePersistence.swift` 及对应单测。
- **验收标准**：
  - 新增并跑通“播放中途下载完成 → 断网切歌 → 删除下载 → 恢复联网继续播放 → 编辑包含已下载歌曲的网易云混合歌单”及“旧版 `NeteaseDownloads/...` 存档读取兼容”自动化回归测试；
  - `bash scripts/verify.sh` 全量通过。

---

### 阶段 3a：对齐 `FFmpegStreamPlayer` 采样率至 48 kHz 底座（P1-音频底座）

- **目标**：消除 `FFmpegStreamPlayer` 硬编码 `44,100 Hz` 与 `SharedAudioGraph` 固定 `48,000 Hz` 之间的双重重采样（`48k/96k → 44.1k → 48k`）与跨栈时钟折算偏差。
- **核心设计参数（DP）改造**：
  - 将 `FFmpegStreamPlayer` 默认输出采样率参数化，并对齐至 `SharedAudioGraph.renderSampleRate`（`48_000 Hz`），覆盖普通在线流与四声道伴奏流路径。
  - **严格限定范围**：只改采样率对齐与配套时钟/单测，不修改任何 AutoMix、Crossfade、Gapless 或暂停保持的状态机逻辑。
- **主要涉及范围**：`Packages/FFmpegAudio/Sources/FFmpegAudio/FFmpegStreamPlayer.swift`、`NeoMusic/Core/Playback/StreamingPlaybackDeck.swift`、`Packages/FFmpegAudio/Tests/`、`NeoMusicTests/` 相关音频测试。
- **验收标准**：
  - `swift test --package-path Packages/FFmpegAudio` 全通过；
  - `bash scripts/verify.sh audio` 全通过（覆盖跨采样率 44.1k/48k/96k、超短/超长曲、首尾静音、中途打断）；
  - 真机快速冒烟（蓝牙/空间音频路由切换、锁屏自动切歌、播放中途开关跟唱并拖动进度）确认无异常后再进入阶段 3b。

---

### 阶段 3b：收敛 `PlaybackAudioBackend` 正交子状态机（P1-播放控制结构整理）

- **目标**：在阶段 3a 底座稳定后，消除系统级矩阵中的**耦合环 A**（`PlaybackAudioBackend` 逾 2,000 行中散落的裸布尔/可选状态标志位互相干扰，降低维护与 fork 阅读成本）。
- **前置条件**：阶段 3a 已完成验证并合入。
- **核心设计参数（DP）改造**：
  - 将散落在 `PlaybackAudioBackend` 中的正交状态提炼为显式子状态值类型（如 `OutputHoldState`、`TransitionPhase`、`DeckReplacementState`），在类型和单一状态转移方法内固化清理不变量（Invariant），避免散点漏清布尔标志导致无声或进度卡死。
  - 同步补齐矩阵中关键边界回归测试（如 Gapless / 跟唱切换窗口期遇路由变更、AutoMix 变速窗口歌词时钟锚点校验）。
- **主要涉及范围**：`NeoMusic/Core/Playback/PlaybackAudioBackend.swift`、`PlaybackAudioBackend+Transitions.swift` 及 `NeoMusicTests/` 对应测试。
- **验收标准**：
  - `bash scripts/verify.sh audio` 与 `bash scripts/verify.sh app` 全通过；
  - 真机快速冒烟验证通过，并执行 `bash scripts/deploy-device.sh` 原位覆盖安装验证。

---

## 进度追踪

| 阶段 | 状态 | 备注 |
| :--- | :--- | :--- |
| 阶段 1：收敛跨模块可变闭包为显式领域协议 | 已完成（`6bf2331`） | 通过 614 项单元测试 + 8 项 UI 测试 + 全部边界检查，已合入 `develop` |
| 阶段 2：统一逻辑歌曲 ID 与物理载体分离 | 已完成（`ca244ec`） | 拆分稳定逻辑 ID 与 `OfflineBackingRegistry`、完成多账号隔离与旧存档零丢失迁移、彻底移除 `remapSongReferences`/`occupiedFiles`，通过 622 项单测 + 8 项 UI 测试，已合入 `develop` |
| 阶段 3a：`FFmpegStreamPlayer` 48 kHz 采样率底座对齐 | 已完成（`1ce25ad`） | 通过 20 项底层音频单测 + 210 项模拟器音频回归测试 + 边界检查，已合入 `develop` |
| 阶段 3b：`PlaybackAudioBackend` 子状态机收敛 | 已完成（`d23b1f4`） | 提炼三组正交子状态机、修复 `SharedAudioGraph` 重入锁隐患并新增 8 项边界回归测试，218 项模拟器音频测试全通过，已合入 `develop` |
| 最终全量联合验证 | 已通过（`ca244ec`） | `bash scripts/verify.sh`（本地 `FrontAM` + 单台现有 iPhone 17 模拟器）：**916 项测试全通过（0 失败 / 0 跳过）**（音频 20 + FrontAM 256 + 主工程单测 632 + UI 测试 8 + 全部模块边界与合规检查） |
| 审测补强与隐藏隐患修复 | 已完成（`aa51ab6` / `ce36502`） | 修复冷启动旧数据迁移顺序与飞行模式首屏、修复 AutoMix 变速后半段歌词时钟锚点、收窄 `OfflineBackingRegistry` 观察粒度、强化小组件切号清空；新增 9 项精准回归测试（主工程单测增至 641 项全绿，合并后零告警） |
| 真机覆盖安装与快速冒烟 | 已完成安装并验收 | 已使用一年期开发者证书将最新修复版原位覆盖安装并启动至 iPhone（仅冰）与 iPad（浮月），保留本地音乐、歌单、登录态与小组件数据 |
