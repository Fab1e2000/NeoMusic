<div align="center">

<!-- 背景由 Paper Shaders Mesh Gradient 离线渲染，樱花粉红配色。 -->
<img src="docs/neomusic-banner.webp" width="100%" alt="NeoMusic · 受 Apple Music 启发的流媒体&amp;本地音乐播放器">

<div align="center"><a href="https://github.com/Fab1e2000/NeoMusic/releases/latest"><img src="docs/cards/release.webp" width="24.25%" alt="下载 IPA"></a><img src="docs/cards/gap.svg" width="1%" alt=""><a href="https://n015.top/neomusic/apps.json"><img src="docs/cards/sidestore.webp" width="24.25%" alt="SideStore 软件源"></a><img src="docs/cards/gap.svg" width="1%" alt=""><a href="https://n015.top/neomusic/feedback"><img src="docs/cards/feedback.webp" width="24.25%" alt="问题反馈"></a><img src="docs/cards/gap.svg" width="1%" alt=""><a href="https://github.com/Fab1e2000/NeoMusic/releases"><img src="docs/cards/changelog.webp" width="24.25%" alt="更新记录"></a></div>

</div>

## 本地音乐与网易云音乐

NeoMusic 支持将本地歌曲加入自己创建的网易云歌单，与在线曲目混合播放。

<p align="center">
  <img src="docs/showcase/iphone.svg" width="100%" alt="iPhone 界面轮播 · 首页、每日推荐、私人雷达、艺人、播放页、双语歌词、资料库、专辑与播放队列">
</p>

**本地导入**　无需登录。首次启动后，在「文件」中打开「我的 iPhone」或「我的 iPad」，将音频拷入 `NeoMusic/音乐`。应用会自动扫描，按歌曲、专辑和艺人整理资料库。

**在线发现**　登录网易云音乐后，可浏览每日推荐、私人雷达、相似歌曲和艺人新作。

<details>
<summary>音频格式、歌单同步与播放权限</summary>

- 支持 MP3、AAC、M4A、ALAC、FLAC、WAV 和 AIFF。
- 混合歌单中本地歌曲的位置按账号保存在本机，不跨设备同步。
- 在线播放受账号和曲目权限限制。

</details>

## 歌词

<a href="docs/showcase/lyrics.mp4"><img src="docs/showcase/lyrics-card.webp" width="100%" alt="逐字歌词随歌声高亮，点击播放约 17 秒的完整有声录屏"></a>

<details>
<summary>逐词歌词来源</summary>

在「设置 → 播放器」开启 **AMLL 逐词歌词库** 后，NeoMusic 优先使用网易云逐词歌词，缺失时从 AMLL 社区词库匹配。两者均未提供时，显示普通歌词。

</details>

### 横屏双栏

在歌词页横置 iPhone，即可并排查看播放控制和歌词。

[![iPhone 横屏双栏歌词](docs/showcase/landscape.svg)](docs/screenshots/lyrics.jpg)

## iPad

横屏支持侧边栏和分栏歌单，竖屏歌词页将播放控制置于底部。

![iPad 横屏歌单与竖屏歌词并排展示](docs/showcase/ipad.svg)

<p align="center">
  <a href="docs/screenshots/ipad-home-landscape.jpg">横屏首页</a> · <a href="docs/screenshots/ipad-sidebar-playlist.jpg">歌单详情</a> · <a href="docs/screenshots/ipad-lyrics-landscape.jpg">双栏歌词</a> · <a href="docs/screenshots/ipad-home-portrait.jpg">竖屏首页</a> · <a href="docs/screenshots/ipad-lyrics-portrait.jpg">竖屏歌词</a>
</p>

## 播放设置

在「设置 → 播放器」中可配置歌词页控件自动收起、AMLL 逐词歌词库、自动连播，以及 **歌曲过渡**：

- **AutoMix 智能衔接**　根据曲目的节拍分析数据自动对拍。
- **交叉淡化**　淡化时长可设为 1–12 秒。连续播放同一专辑时保留原有衔接。

<details>
<summary>音质、沉浸模式与播放控制</summary>

- **音频质量**　在「音频质量」中可分别设置 Wi-Fi 和蜂窝网络的播放音质，支持离线下载。
- **沉浸模式**　在「外观与导航」中开启，封面将铺满播放页顶部。
- **播放控制**　支持锁屏和灵动岛控制。轻点主屏幕上的「正在播放」小组件可打开应用。

</details>

## 安装

系统要求为 **iOS / iPadOS 26.0 或更高版本**。真机安装需要可用于签名的 Apple ID 或开发者账号。

### 使用 SideStore

在 SideStore 中添加以下软件源即可安装和更新 NeoMusic。

```text
https://n015.top/neomusic/apps.json
```

### 手动安装 IPA

1. 从[最新发布页](https://github.com/Fab1e2000/NeoMusic/releases/latest)的 **Assets** 下载以 `-unsigned.ipa` 结尾的文件。
2. 使用 AltStore、Sideloadly 等工具签名安装。

<details>
<summary>小组件签名要求</summary>

签名时保留 `NeoMusicWidget` 扩展。主应用和扩展需使用同一开发团队和 App Group。未配置共享组时，主应用可正常使用，小组件仅显示占位图。

</details>

<details>
<summary>在 Mac 上校验安装包</summary>

将同一版本的 `SHA256SUMS.txt` 与 IPA 放在同一目录，在该目录运行以下命令。

```sh
shasum -a 256 -c SHA256SUMS.txt
```

</details>

## 问题反馈

[提交网页反馈](https://n015.top/neomusic/feedback)　·　[在 GitHub Issues 查看进度](https://github.com/Fab1e2000/NeoMusic/issues)

网页反馈无需登录 GitHub，也可从「设置 → 开发者留言板」进入。报告问题时请提供设备型号、系统版本、NeoMusic 版本和复现步骤。

> **反馈内容和附件将在 GitHub Issues 公开。** 请移除个人信息和账号凭据。每次最多上传 5 个文件，合计不超过 50 MB。

## 从源码构建

需要 Xcode 27.1 或更高版本、Swift 6 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。在仓库根目录运行以下命令。

```sh
brew install xcodegen
xcodegen generate
open NeoMusic.xcodeproj
```

选择 `NeoMusic` scheme 和 iPhone 或 iPad 模拟器即可运行。工程配置以 `project.yml` 为准。

<details>
<summary>FrontAM 联调与真机签名</summary>

独立工程使用 `Package.resolved` 锁定的 [FrontAM](https://github.com/Fab1e2000/FrontAM) 版本。联调时将 FrontAM 放在 `../FrontAM`，再打开开发工作区。

```sh
open NeoMusic-Development.xcworkspace
```

真机 Debug 时，在 Git 忽略的 `Config/Signing.local.xcconfig` 中填写本机开发团队 ID。

```xcconfig
DEVELOPMENT_TEAM[sdk=iphoneos*] = 你的团队 ID
```

主应用和 `NeoMusicWidget` 需使用同一开发团队并启用共享组 `group.com.elsterlee.NeoMusic`。在 Xcode 中选择已配对设备运行。

</details>

## 本机验证

在仓库根目录运行 `bash scripts/verify.sh` 完成常规联调验证。需要 Xcode、Python 3、iOS 26 或更高版本的 iPhone 模拟器，以及位于 `../FrontAM` 的本地仓库。iPad 专项单独选择 iPadOS 26 或更高版本的 iPad 模拟器。优先复用已启动的常用机型，也可设置 `SIMULATOR_UDID` 指定同类模拟器。平时只保留 1 台常用模拟器；如需为 iPad 专项或多 Agent 并行临时多开一台，须先征得用户许可，完成后立即删除以清理空间。

| 命令 | 验证范围 |
|---|---|
| `bash scripts/verify.sh` | 模块边界和许可、FFmpegAudio、FrontAM 全包、NeoMusic 单元与 iPhone 界面测试 |
| `bash scripts/verify.sh app` | 开发工作区的 NeoMusicTests |
| `bash scripts/verify.sh ui` | iPhone 资料库与搜索切换、设置多级导航和重复打开、本地歌曲播放与播放器展开收起 |
| `bash scripts/verify.sh ipad` | iPad 侧边栏头像打开设置、横竖屏切换、子页面交互、返回与重新打开 |
| `bash scripts/verify.sh front` | 相邻 FrontAM 包的 XCTest 和 Swift Testing |
| `bash scripts/verify.sh audio` | 本地 FFmpegAudio 包的 macOS 测试 |
| `bash scripts/verify.sh locked` | 独立工程的单元与 iPhone 界面测试，只使用工程锁定版本，不要求相邻仓库 |

涉及导航、设置、侧边栏或跨设备布局时，以及发版前，另跑 iPad 专项。常规命令不会自动运行 iPad。播放用例只在 Debug 模拟器通过 `-uiTestLocalPlayback` 创建临时资料库和静音 WAV，走正常的歌曲扫描和播放路径。它检查曲目及播放控件状态，音频输出仍需真机验收。

每次运行将日志和 iOS 测试结果包写到独立的 `build/verify/` 子目录。命令失败时返回非零状态，修复后可单跑失败范围。脚本不提交、不上传、不安装到真机。正式发版另按[发版检查清单](docs/release-checklist.md)复验锁定版本和发布产物。

<details>
<summary>界面检查、定向测试与依赖检查</summary>

在开发工作区构建受影响的 target。若问题仅出现在独立工程中，用 `NeoMusic.xcodeproj` 复验并记录锁定的 FrontAM 版本。仅修改文档时，核对内容和链接即可。

**界面检查**　按 Apple Music 参照复现相同的起始状态和手势，对比操作过程与结果，注明实测效果和待确认项。对照帧选取方法见[底栏配色记录](docs/tab-bar-contrast-check.md)。

**单元测试**　在 Xcode Test Navigator 中运行对应的 `NeoMusicTests` 测试类，或设置模拟器标识 `SIMULATOR_UDID`，按需替换示例中的测试类。

```sh
xcodebuild -workspace NeoMusic-Development.xcworkspace -scheme NeoMusic \
  -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
  -only-testing:NeoMusicTests/LocalMusicScanTests test
```

**模块边界与第三方来源**

```sh
python3 scripts/check-module-boundaries.py
python3 scripts/check-vendor-notices.py
```

更多协作约定见[项目规范](AGENTS.md)。

</details>

## 免责声明与许可

- NeoMusic 是个人独立开发的**非官方**第三方客户端，与网易云音乐及 Apple 没有任何隶属、合作或授权关系。
- 本项目**不托管、不转载、不分发**任何音乐内容，**不运行服务端**，不收集用户数据。
- 仅供个人学习与交流，免费提供，**不得用于商业用途**。
- 源代码采用 [GNU GPL v3.0](LICENSE) 许可。

<details>
<summary>第三方许可与来源声明</summary>

- [播放器来源声明](NeoMusic/Features/Player/Resources/PlayerSourceNotices.txt)、[导入清单](NeoMusic/Features/Player/Resources/PlayerSourceManifest.json)与[流媒体解码来源声明](NeoMusic/Features/Player/Resources/FFmpegAudioNotices.txt)
- [云音乐协议来源声明](NeoMusic/Resources/NeteaseSourceNotices.txt)与[下载音频处理来源声明](NeoMusic/Resources/DownloadSourceNotices.txt)
- [第三方许可](NeoMusic/Features/Player/ThirdPartyLicenses.txt)、[GPL-3.0](NeoMusic/Features/Player/Resources/GPL-3.0.txt)、[Nuke 许可](NeoMusic/Features/Player/Resources/Nuke-LICENSE.txt)、[AudioTags 许可](NeoMusic/Resources/AudioTagsLicenses.txt)
- [FFmpegAudio 声明](Packages/FFmpegAudio/NOTICE.md)、[AudioTags 来源](Packages/AudioTags/PROVENANCE.md)
- [FrontAM 独立仓库与许可声明](https://github.com/Fab1e2000/FrontAM)（含 `THIRD_PARTY_NOTICES.md` 及 vendored `LNPopupUI` / `LNPopupController` 修改说明）

</details>
