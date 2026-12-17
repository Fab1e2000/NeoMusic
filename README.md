# NeoMusic

NeoMusic 是面向 iPhone 的网易云音乐第三方客户端，采用 SwiftUI 和 UIKit，也支持本地音乐。

- 将音频文件放入应用的 `Documents/音乐` 目录，即可在资料库按歌曲、专辑或艺人浏览，也可整理到本地歌单。本地播放无需登录。
- 登录网易云后可浏览首页个性化推荐（每日推荐、私人雷达、相似艺人/歌曲漫游、风格与回忆歌单等）、搜索音乐、管理喜爱歌曲和自建歌单，并支持在线边播边缓、蜂窝省流设置及离线下载。自建网易云歌单也可在本机编入本地曲目，本地曲目的位置随账号保存在设备上。
- 迷你播放器和全屏播放器共用播放队列。全屏页支持横屏布局、沉浸模式、歌词与播放历史，锁屏界面可控制播放与收藏红心。开启 AutoMix 后，具备分析数据的曲目可按节拍衔接。
- 主屏幕支持小号（2×2）「正在播放」纯封面桌面小组件，随切歌实时同步专辑封面，无播放队列时自动按每日推荐、喜爱歌曲或本地曲库补位，适配浅色、深色及透明/染色桌面模式，轻点即可打开应用。

## 环境要求

- iOS 27.0+ iPhone
- Xcode 27.1+、Swift 6、[XcodeGen](https://github.com/yonaskolb/XcodeGen)

## 从源码构建

开发工作区从相邻的 `../FrontAM` 加载界面包。NeoMusic 0.2.1 对应 FrontAM 0.3.1。准备好配套源码后，在 NeoMusic 根目录运行下列命令。只构建本仓库时可改用 `NeoMusic.xcodeproj`，它按锁文件从远程获取界面包。

```sh
brew install xcodegen
xcodegen generate
open NeoMusic-Development.xcworkspace
```

`project.yml` 为工程配置唯一来源。选择 `NeoMusic` scheme 与 iPhone 模拟器即可构建运行。真机 Debug 使用本机开发团队。在 `Config/Signing.local.xcconfig` 中填写 `DEVELOPMENT_TEAM[sdk=iphoneos*] = 你的团队 ID`，然后在 Xcode 选择已配对的 iPhone 并运行。Git 会忽略该本机配置。主应用与小组件扩展（`NeoMusicWidget`）通过 App Group（`group.com.elsterlee.NeoMusic`）共享当前曲目与封面，真机签名需保证两者使用同一开发团队并启用该共享组；若运行环境不支持共享组，主应用仍可正常运行，小组件将显示占位状态。

## 本机验证

使用开发工作区构建受影响的 target。若问题只在独立工程中出现，用 `NeoMusic.xcodeproj` 复验并记录锁定的 FrontAM 版本。仅修改文档时核对内容和链接即可。

界面改动按用户提供的 Apple Music 参照，复现相同的起始状态和手势，检查操作过程与结束状态。例如从浅色主页打开深色歌单再返回，观察底栏图标与播放键是否同步变色。可参照[底栏配色记录](docs/Uneed2no.md)选取录屏中的对照帧。交付时注明实际观察到的效果和仍需用户体验确认的部分。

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

- [歌单封面缩放时的底栏配色记录](docs/Uneed2no.md)
- [项目规范](AGENTS.md)

## 免责声明与许可

- NeoMusic 为个人开发的非官方第三方客户端，与网易云音乐及 Apple 无隶属或授权关系。
- 本项目不托管或分发音乐内容，不运行服务端，不收集用户数据。
- 代码采用 [GNU GPL v3.0](LICENSE) 授权；第三方依赖与来源声明见：
  - [播放器来源声明](NeoMusic/Features/Player/Resources/PlayerSourceNotices.txt)、[导入清单](NeoMusic/Features/Player/Resources/PlayerSourceManifest.json)与[流媒体解码来源声明](NeoMusic/Features/Player/Resources/FFmpegAudioNotices.txt)
  - [网易云协议来源声明](NeoMusic/Resources/NeteaseSourceNotices.txt)与[下载音频处理来源声明](NeoMusic/Resources/DownloadSourceNotices.txt)
  - [第三方许可](NeoMusic/Features/Player/ThirdPartyLicenses.txt)、[GPL-3.0](NeoMusic/Features/Player/Resources/GPL-3.0.txt)、[Nuke 许可](NeoMusic/Features/Player/Resources/Nuke-LICENSE.txt)、[AudioTags 许可](NeoMusic/Resources/AudioTagsLicenses.txt)
  - [FFmpegAudio 声明](Packages/FFmpegAudio/NOTICE.md)、[AudioTags 来源](Packages/AudioTags/PROVENANCE.md)
  - [FrontAM 独立仓库与许可声明](https://github.com/Fab1e2000/FrontAM)（含 `THIRD_PARTY_NOTICES.md` 及 vendored `LNPopupUI` / `LNPopupController` 修改说明）
