<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/icon-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/icon-light.png">
  <img src="docs/screenshots/icon-light.png" width="128" height="128" alt="NeoMusic 图标">
</picture>

# NeoMusic

**为 iPhone （与 iPad） 打造的第三方云音乐客户端**

Apple 原生交互 · 本地与在线混合歌单 · 沉浸歌词与桌面小组件

[![Release](https://img.shields.io/github/v/release/Fab1e2000/NeoMusic?style=flat-square&color=E53757&label=release)](https://github.com/Fab1e2000/NeoMusic/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Fab1e2000/NeoMusic/total?style=flat-square&color=E53757)](https://github.com/Fab1e2000/NeoMusic/releases)
[![iOS / iPadOS 27+](https://img.shields.io/badge/iOS%20%2F%20iPadOS-27%2B-111111?style=flat-square&logo=apple&logoColor=white)](#安装)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org)
[![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-0A84FF?style=flat-square)](https://developer.apple.com/xcode/swiftui/)
[![License: GPL v3](https://img.shields.io/badge/license-GPL--3.0-8A8F98?style=flat-square)](LICENSE)

[下载](#安装) · [功能](#功能亮点) · [快速上手](#快速上手) · [问题反馈](#问题反馈) · [从源码构建](#从源码构建) · [更新记录](https://github.com/Fab1e2000/NeoMusic/releases)

</div>

<br>

## 应用截图

### iPhone

<table>
  <tr>
    <td align="center" width="25%"><a href="docs/screenshots/home.jpg"><img src="docs/screenshots/home.jpg" width="200" alt="首页：每日推荐、相似歌曲与悬浮迷你播放器"></a><br><b>首页</b></td>
    <td align="center" width="25%"><a href="docs/screenshots/artist.jpg"><img src="docs/screenshots/artist.jpg" width="200" alt="艺人主页：全幅封面、最新发行与歌曲排行"></a><br><b>艺人</b></td>
    <td align="center" width="25%"><a href="docs/screenshots/player.jpg"><img src="docs/screenshots/player.jpg" width="200" alt="播放器：专辑封面、无损标识与播放控制"></a><br><b>播放</b></td>
    <td align="center" width="25%"><a href="docs/screenshots/synced-lyrics.jpg"><img src="docs/screenshots/synced-lyrics.jpg" width="200" alt="逐行高亮歌词"></a><br><b>歌词</b></td>
  </tr>
</table>

### iPad

<table>
  <tr>
    <td align="center" width="33%"><a href="docs/screenshots/ipad-home-landscape.jpg"><img src="docs/screenshots/ipad-home-landscape.jpg" width="280" alt="iPad 横屏首页：推荐卡片与三段式悬浮迷你播放器"></a><br><b>横屏首页</b></td>
    <td align="center" width="33%"><a href="docs/screenshots/ipad-sidebar-playlist.jpg"><img src="docs/screenshots/ipad-sidebar-playlist.jpg" width="280" alt="iPad 侧边栏与歌单详情"></a><br><b>侧边栏与歌单</b></td>
    <td align="center" width="33%"><a href="docs/screenshots/ipad-lyrics-landscape.jpg"><img src="docs/screenshots/ipad-lyrics-landscape.jpg" width="280" alt="iPad 横屏双栏歌词"></a><br><b>横屏双栏歌词</b></td>
  </tr>
</table>

<table>
  <tr>
    <td align="center" width="50%"><a href="docs/screenshots/ipad-home-portrait.jpg"><img src="docs/screenshots/ipad-home-portrait.jpg" width="260" alt="iPad 竖屏首页：顶部悬浮标签栏与推荐内容"></a><br><b>竖屏首页</b></td>
    <td align="center" width="50%"><a href="docs/screenshots/ipad-lyrics-portrait.jpg"><img src="docs/screenshots/ipad-lyrics-portrait.jpg" width="260" alt="iPad 竖屏逐行歌词"></a><br><b>竖屏逐行歌词</b></td>
  </tr>
</table>

> [!IMPORTANT]
> NeoMusic 是个人开发的非官方第三方客户端，与网易云音乐及 Apple 无任何隶属或授权关系，仅供个人学习与交流，免费且不得用于商业用途。使用前请阅读 [免责声明与许可](#免责声明与许可)。

## 功能亮点

### 发现与推荐

- **个性化首页**：集中呈现每日推荐、私人雷达、相似歌曲与艺人漫游、风格与回忆歌单；私人雷达配有动态波纹封面，切回前台时连贯续播
- **曲风与漫游**：进入风格推荐后可直接在详情页切换曲风，听到喜欢的歌也能顺着相似歌曲继续探索；轻点正在播放的推荐卡片可直接回到播放页
- **艺人主页与搜索**：全幅封面、最新发行与歌曲排行一屏呈现，支持在线搜索与快速收藏

### 本地与在线融合

- **零门槛本地曲库**：无需登录，将音频放入「文件 → 我的 iPhone / 我的 iPad → NeoMusic → 音乐」即可自动扫描，按歌曲、专辑与艺人浏览，也可整理为本地歌单；支持 MP3、AAC、M4A、ALAC、FLAC、WAV 与 AIFF
- **混合歌单**：把本地歌曲直接加入自己创建的云音乐歌单，与在线曲目一起连播（本地歌曲在歌单中的位置按账号保存在本机，换设备不会自动同步）
- **在线缓存与省流**：支持边播边缓、蜂窝省流设置与离线下载

### 沉浸式播放与歌词

- **原生播放体验**：底部悬浮迷你播放器与全屏播放器共用播放队列，支持逐行高亮歌词、播放历史，以及锁屏与灵动岛控制播放与收藏红心
- **横屏双栏歌词**：轻点迷你播放器打开歌词，再横置手机，专辑封面与逐行高亮歌词会自动左右分栏呈现
- **沉浸模式与 AutoMix**：在账户页开启「沉浸模式」（默认关闭）后，专辑、歌单与播放器封面将铺满顶部（iPad 宽屏下专辑与歌单保持分栏头图布局，全屏播放器呈现沉浸封面）；开启 AutoMix 后，具备分析数据的曲目可按节拍自然衔接

<p align="center">
  <a href="docs/screenshots/lyrics.jpg"><img src="docs/screenshots/lyrics.jpg" width="88%" alt="横屏歌词：左侧为专辑封面，右侧逐行高亮当前歌词"></a><br>
  <b>横屏双栏歌词</b>
</p>

### 主屏幕与系统外观

- **桌面「正在播放」小组件**：支持小号（2×2）纯封面桌面小组件，随切歌实时同步专辑封面，轻点即可打开应用；无播放队列时自动按每日推荐、喜爱歌曲或本地曲库补位
- **适配系统外观**：黑白斜条图标与桌面小组件均已适配浅色、深色、透明与染色主屏幕模式
- **iPad 原生适配**：支持全方向旋转、可折叠侧边栏与顶部悬浮标签栏、宽屏分栏歌单/专辑/每日推荐详情页、三段式悬浮迷你播放器以及横竖屏分栏全屏播放器
- **开发者留言板与检查更新**：设置页提供完全手动触发的「开发者留言板」与「检查更新」，支持一键跳转 SideStore 更新、下载安装包与前往发布页

## 运行环境

- iOS 27.0 或更高版本的 iPhone，以及 iPadOS 27.0 或更高版本的 iPad
- 安装到真机：可用于签名的 Apple ID 或开发者账号
- 从源码构建：Xcode 27.1 或更高版本、Swift 6、[XcodeGen](https://github.com/yonaskolb/XcodeGen)

## 安装

NeoMusic 以未签名的 IPA 形式发布，需使用常用 iOS 签名工具（如 SideStore、AltStore、Sideloadly 或个人开发者证书）签名后安装。

1. 打开 [最新发布页](https://github.com/Fab1e2000/NeoMusic/releases/latest)，在 **Assets** 中下载以 `-unsigned.ipa` 结尾的安装包。
2. 使用 iOS 签名工具为 IPA 签名并安装到 iPhone 或 iPad。若需使用桌面小组件，请确认签名工具保留了小组件扩展，并为主应用和扩展配置了同一个 App Group。
3. 使用 SideStore 时，也可添加更新源 `https://n015.top/neomusic/apps.json` 获取版本信息与更新。

<details>
<summary>在 Mac 上校验安装包完整性</summary>

将同一版本的 `SHA256SUMS.txt` 与 IPA 放在同一目录，运行以下命令：

```sh
shasum -a 256 -c SHA256SUMS.txt
```

</details>

## 快速上手

- **导入本地歌曲**：无需登录。先打开一次 NeoMusic，在系统「文件」进入「我的 iPhone / 我的 iPad → NeoMusic → 音乐」并拷入音频，返回应用等待扫描完成即可在「资料库」浏览。
- **发现在线音乐**：在账户页登录云音乐，按提示完成后轻点右上角「完成」，回到首页即可浏览「每日推荐」与「私人雷达」。可播放内容取决于账号与曲目权限。
- **创建混合歌单**：打开自己创建的云音乐歌单并添加本地曲目，即可把本地收藏与在线音乐放进同一张歌单播放。

## 问题反馈

遇到 Bug、有功能建议或使用疑问时，可通过以下任一方式提交：

- **网页反馈**：访问 [NeoMusic 网页反馈](https://n015.top/neomusic/feedback)，无需登录 GitHub，支持附带截图、录屏、日志或音频样本（单次最多 5 个文件，总计不超过 50 MB），提交后会自动同步至本仓库 Issues；也可在应用内「设置 → 开发者留言板」直接进入。
- **GitHub Issues**：直接在本仓库 [Issues](https://github.com/Fab1e2000/NeoMusic/issues) 提交与追踪处理进度。

> 提交的文字与附件会公开显示在 GitHub Issues 中，请勿上传账号密码或其他个人敏感信息。

## 从源码构建

独立工程 `NeoMusic.xcodeproj` 按 `Package.resolved` 中的提交获取界面包 [FrontAM](https://github.com/Fab1e2000/FrontAM)。若要同时修改界面包，请将 FrontAM 放在相邻的 `../FrontAM` 目录，再打开开发工作区。下列命令在 NeoMusic 根目录执行：

```sh
brew install xcodegen
xcodegen generate
open NeoMusic.xcodeproj
# 同时开发 FrontAM 时改用 open NeoMusic-Development.xcworkspace
```

`project.yml` 为工程配置唯一来源。选择 `NeoMusic` scheme 与 iPhone 或 iPad 模拟器即可构建运行。真机 Debug 使用本机开发团队：在 `Config/Signing.local.xcconfig` 中填写 `DEVELOPMENT_TEAM[sdk=iphoneos*] = 你的团队 ID`，然后在 Xcode 选择已配对的 iPhone 或 iPad 运行（Git 会忽略该本机配置）。

主应用与小组件扩展（`NeoMusicWidget`）通过 App Group（`group.com.elsterlee.NeoMusic`）共享当前曲目与封面，真机签名需保证两者使用同一开发团队并启用该共享组；若运行环境不支持共享组，主应用仍可正常运行，小组件将显示占位状态。

## 本机验证

使用开发工作区构建受影响的 target。若问题只在独立工程中出现，用 `NeoMusic.xcodeproj` 复验并记录锁定的 FrontAM 版本。仅修改文档时核对内容和链接即可。

界面改动按用户提供的 Apple Music 参照，复现相同的起始状态和手势，检查操作过程与结束状态。例如从浅色主页打开深色歌单再返回，观察底栏图标与播放键是否同步变色。可参照 [底栏配色记录](docs/Uneed2no.md) 选取录屏中的对照帧。交付时注明实际观察到的效果和仍需用户体验确认的部分。

核心逻辑改动可在 Xcode Test Navigator 运行对应的 `NeoMusicTests` 测试类，或指定模拟器进行定向测试，例如：

```sh
xcodebuild -workspace NeoMusic-Development.xcworkspace -scheme NeoMusic \
  -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
  -only-testing:NeoMusicTests/LocalMusicScanTests test
```

将 `SIMULATOR_UDID` 设为可用模拟器的标识，并将示例测试类替换为受影响的类。

模块边界与第三方来源检查也可在本地运行：

```sh
python3 scripts/check-module-boundaries.py
python3 scripts/check-vendor-notices.py
```

## 文档

| 文档 | 内容 |
| --- | --- |
| [底栏配色记录](docs/Uneed2no.md) | 歌单封面缩放时的底栏配色与对照帧记录 |
| [项目规范](AGENTS.md) | 交互准则、构建约定与协作说明 |

## 免责声明与许可

- NeoMusic 是个人独立开发的**非官方**第三方客户端，与网易云音乐及 Apple 没有任何隶属、合作或授权关系。
- 本项目**不托管、不转载、不分发**任何音乐内容，**不运行服务端**，不收集用户数据。
- 仅供个人学习与交流，免费提供，**不得用于商业用途**。
- 本项目源代码采用 [GNU GPL v3.0](LICENSE) 许可发布；第三方依赖与来源声明如下：

<details>
<summary>第三方许可与来源声明</summary>

- [播放器来源声明](NeoMusic/Features/Player/Resources/PlayerSourceNotices.txt)、[导入清单](NeoMusic/Features/Player/Resources/PlayerSourceManifest.json)与[流媒体解码来源声明](NeoMusic/Features/Player/Resources/FFmpegAudioNotices.txt)
- [云音乐协议来源声明](NeoMusic/Resources/NeteaseSourceNotices.txt)与[下载音频处理来源声明](NeoMusic/Resources/DownloadSourceNotices.txt)
- [第三方许可](NeoMusic/Features/Player/ThirdPartyLicenses.txt)、[GPL-3.0](NeoMusic/Features/Player/Resources/GPL-3.0.txt)、[Nuke 许可](NeoMusic/Features/Player/Resources/Nuke-LICENSE.txt)、[AudioTags 许可](NeoMusic/Resources/AudioTagsLicenses.txt)
- [FFmpegAudio 声明](Packages/FFmpegAudio/NOTICE.md)、[AudioTags 来源](Packages/AudioTags/PROVENANCE.md)
- [FrontAM 独立仓库与许可声明](https://github.com/Fab1e2000/FrontAM)（含 `THIRD_PARTY_NOTICES.md` 及 vendored `LNPopupUI` / `LNPopupController` 修改说明）

</details>
