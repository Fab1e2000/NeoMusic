# NeoMusic

NeoMusic 是面向 iPhone 的网易云音乐第三方客户端，采用 SwiftUI 和 UIKit，也支持本地音乐。

- 将音频文件放入应用的 `Documents/音乐` 目录，即可在资料库按歌曲、专辑或艺人浏览，也可整理到本地歌单。本地播放无需登录。
- 登录网易云后可浏览每日推荐、搜索音乐、管理喜爱歌曲和自建歌单，并下载歌曲供离线播放。自建网易云歌单也可在本机编入本地曲目，本地曲目的位置随账号保存在设备上。
- 迷你播放器和全屏播放器共用播放队列。全屏页可查看歌词和播放历史，锁屏时也可控制播放。开启 AutoMix 后，具备分析数据的曲目可按节拍衔接。

## 环境要求

- iOS 27.0+ iPhone
- Xcode 27.1+、Swift 6、[XcodeGen](https://github.com/yonaskolb/XcodeGen)

## 从源码构建

开发工作区从相邻的 `../FrontAM` 加载界面包。NeoMusic 0.2.0 对应 FrontAM 0.3.0。准备好配套源码后，在 NeoMusic 根目录运行下列命令。只构建本仓库时可改用 `NeoMusic.xcodeproj`，它按锁文件从远程获取界面包。

```sh
brew install xcodegen
xcodegen generate
open NeoMusic-Development.xcworkspace
```

`project.yml` 为工程配置唯一来源。选择 `NeoMusic` scheme 与 iPhone 模拟器即可构建运行。真机 Debug 使用本机开发团队。在 `Config/Signing.local.xcconfig` 中填写 `DEVELOPMENT_TEAM[sdk=iphoneos*] = 你的团队 ID`，然后在 Xcode 选择已配对的 iPhone 并运行。Git 会忽略该本机配置。

## 仓库结构

```text
NeoMusic/
  App/                          # 应用入口、运行时容器、标签导航与领域装配
  Core/                         # 本地资料库、扫描、歌词、播放引擎与网易云业务
  Features/                     # 主页、资料库、搜索、账户与播放器宿主
  Resources/                    # 图标、资源与来源声明
Packages/                       # 本地 Swift 包 AudioStreaming 和 AudioTags
FullScreenPlayerTests/          # FrontAMPlayer 单元测试
NeoMusicTests/                  # 应用单元测试
NeoMusicNavigationUITests/      # 导航与交互 UI 测试
NeoMusicFunctionalParityTests/  # 功能对照 UI 测试
docs/architecture.md            # 项目架构说明
scripts/                        # 边界检查、本机 CI、推送门禁与打包脚本
```

## 本机验证

代码改动运行 `python3 scripts/check-module-boundaries.py`，再通过开发工作区运行受影响的测试。命令见[架构说明的构建与检查一节](docs/architecture.md#7-构建与检查命令)。

推送代码前的本机门禁 `bash scripts/ci.sh` 会检查脚本、模块边界与第三方来源，运行 AudioStreaming 测试，再生成独立工程并在模拟器运行两个 Release 单元测试目标。门禁和未签名打包脚本均使用 `NeoMusic.xcodeproj`。独立工程锁定 FrontAM 0.3.0。

## 文档

- [架构说明](docs/architecture.md)
- [Uneed2no · 标签栏与迷你播放器配色同步的排查经验](docs/Uneed2no.md)
- [项目规范](AGENTS.md)

## 免责声明与许可

- NeoMusic 为个人开发的非官方第三方客户端，与网易云音乐及 Apple 无隶属或授权关系。
- 本项目不托管或分发音乐内容，不运行服务端，不收集用户数据。
- 代码采用 [GNU GPL v3.0](LICENSE) 授权；第三方依赖与来源声明见：
  - [播放器来源声明](NeoMusic/Features/Player/Resources/PlayerSourceNotices.txt)与[导入清单](NeoMusic/Features/Player/Resources/PlayerSourceManifest.json)
  - [网易云协议来源声明](NeoMusic/Resources/NeteaseSourceNotices.txt)
  - [第三方许可](NeoMusic/Features/Player/ThirdPartyLicenses.txt)、[GPL-3.0](NeoMusic/Features/Player/Resources/GPL-3.0.txt)、[Nuke 许可](NeoMusic/Features/Player/Resources/Nuke-LICENSE.txt)
  - [AudioStreaming 声明](Packages/AudioStreaming/NOTICE.md)、[AudioTags 来源](Packages/AudioTags/PROVENANCE.md)
  - [FrontAM 独立仓库与许可声明](https://github.com/Fab1e2000/FrontAM)（含 `THIRD_PARTY_NOTICES.md` 及 vendored `LNPopupUI` / `LNPopupController` 修改说明）
