# 在线 AutoMix 共享音源实现手册

本文依据 Carbon 的仓内调研和本次实现整理。适用于网易云在线普通歌曲。用户下载、本地资料库、跟唱伴奏和第三方节拍分析算法维持原有路径。

## 验收目标与边界

当前曲 A 与待播曲 B 的播放资源各有自己的 HTTP 数据源。每首歌的播放器与分析器共用该数据源的完整结果。一次正常顺播中，分析不得再启动整曲请求。允许播放器因探测、跳转、重试或重新加载发起多个 Range 请求。不同播放实例之间没有按歌曲 ID 合并网络连接。

首播只依赖解码缓冲。AutoMix 只消费完整文件。无可用文件、分析失败或错过切入点时继续常规播放。未引入后台补洞、跨实例下载池或对第三方分析器的改造。

## 接入顺序

1. [OnlineMusicIntegration](../NeoMusic/App/OnlineMusicIntegration.swift) 先查询现有缓存。命中时继续用本地 URL。未命中时一次调用 `playbackAttachments`，将返回的缓存计划与分析入口装入同一个 `PlaybackResource`。两个字段必须随音源一起替换。
2. [NeteaseMusicStore](../NeoMusic/Core/Netease/NeteaseMusicStore+MediaAndPlaylists.swift) 按账号、实际音质、版本、网络和设置决策。每次解析创建独立的 [OnlineTrackCompletion](../NeoMusic/Core/Netease/OnlineTrackCompletion.swift)。不按可能过期的 CDN URL 或裸歌曲 ID 跨资源查找等待者。
3. [StreamingPlaybackDeck](../NeoMusic/Core/Playback/StreamingPlaybackDeck.swift) 将缓存计划传给 [ChunkedHTTPMediaSource](../Packages/FFmpegAudio/Sources/FFmpegAudio/ChunkedHTTPMediaSource.swift)。播放器拥有唯一的下载控制权，待播曲仍由既有缓冲余量检查触发。每次打开分配唯一的部分文件。只有已写入区间连续覆盖整曲后，播放器才发出完成回调。
4. [OnlineAudioCacheStore](../NeoMusic/Core/Netease/OnlineAudioCacheStore.swift) 串行处理文件，核对实际字节数、回调长度、已知源长度、容量上限和服务端提供的 MD5。持久缓存先原子替换并执行淘汰，再发布结果。临时模式通过相同验证后直接交付，并删除部分文件路径。
5. [NeteaseAutoMixFiles](../NeoMusic/Core/Netease/NeteaseAutoMixFiles.swift) 在账号目录的 Pending 下创建带正确扩展名的唯一硬链接。两条路径共享一个文件，缓存被替换或清除时，已取得的引用仍可读。无服务端摘要时在后台计算 SHA-256，结合音质得到分析版本。有摘要时直接使用已校验的版本。特征目录保留 BitChord-BeatThis-v1。链接失败即放弃本次分析。
6. [PlaybackAudioBackend](../NeoMusic/Core/Playback/PlaybackAudioBackend+Transitions.swift) 等两路解码器就绪并检查时长。超过 15 分钟或时长未知时跳过分析。先取待播曲，再取当前曲。两个下载此前已由播放器驱动。已有混音文件可直接复用。计划完成后再次检查播放序号、版本、账号访问权限和切入时间，通过后才装载待播节点。

## 配置与降级

| 条件 | 播放路径 | 未命中缓存时的分析路径 |
| --- | --- | --- |
| Wi-Fi，缓存开启 | 原有整曲预取 | 等待校验后的播放文件 |
| 蜂窝，缓存开启且允许提前预缓存 | 原有整曲预取 | 同上 |
| 蜂窝，禁止预取或关闭缓存 | 原有按需读取 | 常规衔接，无独立下载 |
| Wi-Fi，缓存关闭，AutoMix 已开启且长度已知 | 临时磁盘预取 | 校验后仅在播放资源和使用者持有期间保留 |
| Wi-Fi，缓存关闭，AutoMix 关闭或长度未知 | 原有内存分段播放 | 常规衔接 |
| 伴奏、不支持的格式或已知超过 96 MiB | 原有播放策略 | 不创建在线分析入口 |

策略在解析资源时确定。切换网络或设置后，新解析的资源使用新策略。已发出的请求不会被强制中断。缓存关闭时，播放中途开启 AutoMix 可能要等后续资源重新解析。96 MiB 是分析文件上限，播放器仍按自己的缓存上限工作。在线音频文件与分析特征分开管理。

## 生命周期与失败处理

- **等待**。每个消费者独立注册，完成先于订阅时直接返回。单次等待上限 60 秒，单个任务取消或超时只移除自己的等待。最终结果只发布一次。FFmpeg 没有发出完成回调时，由超时或切歌结束等待。
- **拖动与弱网**。播放器优先响应跳转。缺少字节区间时即使磁盘文件长度看似完整也不可发布。保留常规衔接，不为追赶切入点额外下载。对缺口发起后台请求会与播放争用连接，当前没有为此修改底层调度。
- **清缓存与关缓存**。废止旧的缓存代次，取消未完成的等待，拒绝迟到回调。已交付的硬链接随最后一个播放资源或租约释放。缓存统计可先归零，磁盘空间在最后一个链接和文件描述符释放后回收。
- **退出与重登录**。会话访问令牌失效，旧计划不得装载。账号目录按原有登出策略移除。重新打开时清理遗留 Pending 和旧版独立音频缓存，保留当前账号的分析特征。旧版独立下载器和专用网络门控已移除。
- **格式或校验失败**。不把失败文件交给分析器，不启动第二次整曲下载。远程 URL 过期后的恢复仍由在线播放负责。

## MIT 公理设计复核

DP1 为播放下载和预取策略，DP2 为文件完整性和提交条件，DP3 为会话、等待和租约，DP4 为混音准入和切入时机。按下表从上到下验收。

| 需求与通过条件 | DP1 | DP2 | DP3 | DP4 |
| --- | --- | --- | --- | --- |
| FR1 首播无需等待分析，受限蜂窝不强拉整曲 | X | 0 | 0 | 0 |
| FR2 每份播放资源只交付校验成功的完整数据 | X | X | 0 | 0 |
| FR3 分析不额外发起整曲下载，取消消费者不打断播放 | X | X | X | 0 |
| FR4 可用时交接，失败或过期时不中断当前播放 | X | X | X | X |

矩阵描述控制依赖。CPU、磁盘与网络共享带来的首播延迟仍需真机测量。选用现成完成回调和文件系统硬链接，减少第二套 HTTP 重试、锁和缓存淘汰状态。没有根据矩阵推断真机性能。

## 验证与维护

本机执行 `bash scripts/verify.sh`，使用开发工作区的本地 FrontAM。定向复验可选 `bash scripts/verify.sh app`。测试入口如下。

- [播放器回环测试](../NeoMusicTests/PlayerEngineTests+Streaming.swift) 使用两台本地 HTTP 服务，统计非探测的完整响应，逐字节核对分析输入。持久缓存路径强制规划失败，验证播放继续。临时路径注入确定性计划并等待实际交接。
- [共享生命周期测试](../NeoMusicTests/OnlineAutoMixTransferTests.swift) 验证超时、取消、重复获取、同一 inode、校验、清理、账号和流量策略。
- [缓存测试](../NeoMusicTests/OnlineAudioCacheStoreTests.swift) 验证音质隔离、缓存提交、统计、容量和账号切换。FFmpegAudio 包测试覆盖 Range、拖动、截断、流式失败及恢复。

真机验收见[发版检查清单](release-checklist.md)。回环测试使用静音 WAV 与可控规划结果，不能代替真实 CDN、锁屏听感、弱网或首播耗时测量。
