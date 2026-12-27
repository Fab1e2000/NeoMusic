# NeoMusic 发版检查清单

先在本机核对候选版本。每一项记录通过、失败、未执行或不适用及其依据。涉及提交、合并、推送和发布时沿用 [AGENTS.md](../AGENTS.md) 的授权边界。下面的验证命令本身不会发布版本。

## 1. 确认候选版本与联调结果

- [ ] 记录 NeoMusic 和本地 FrontAM 的分支、提交、未提交改动，确认候选版本包含已验收的内容。核对 `project.yml` 中主应用与小组件的版本和构建号。
- [ ] 在 NeoMusic 根目录运行 `bash scripts/verify.sh`。核对输出的本地 FrontAM 路径和提交，记录 FFmpegAudio、FrontAM、NeoMusicTests、NeoMusicUITests 的结果及耗时。在 Xcode 中打开本次 `.xcresult` 查看各测试目标。出现失败、跳过或缺失时，查明原因并记录，修复后重跑受影响的范围。
- [ ] 另运行 `bash scripts/verify.sh ipad`，记录 iPad 型号、系统和测试结果。确认横屏侧边栏头像能打开有内容的设置，旋转后仍能进入推荐方式、返回、关闭并再次打开。常规联调和锁定版 iPhone 测试均不覆盖此入口。
- [ ] 核对本次真机验收结果。至少检查冷启动恢复队列、播放与暂停、切歌、锁屏控制和离线播放。涉及歌词时检查换行中切换翻译，涉及 iPad 时补查侧边栏和设置。记录设备、系统和未覆盖场景，不为测试清除用户资料。
- [ ] 涉及手机横屏播放器时按[横屏动效规范](phone-landscape-player.md#验收)复查播放页、歌词和队列互切以及横竖屏双向旋转。确认封面不移位且旋转时连续缩放，歌词旋转无闪烁，翻译按钮随歌词进出，队列直切歌词时不重复上滑且滚动后旋转保持浏览位置。

## 2. 复验正式依赖与安装包

- [ ] 若需要尚未发布的 FrontAM 改动，先按授权发布对应的 FrontAM 版本，再更新 NeoMusic 的 `project.yml` 和独立工程 `Package.resolved`。已有锁定版本满足需求时无需重复发布。
- [ ] 在候选工作树执行 `xcodegen generate`，检查工程与锁文件差异。运行 `bash scripts/verify.sh locked`，核对实际解析的 FrontAM 版本与 `NeoMusic.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` 中的版本、提交。依赖错位时先修正版本，不能改用联调结果替代。
- [ ] 执行 `bash scripts/release.sh` 生成本地未签名 IPA。脚本会重建工程并覆盖同版本的本地产物，必要时在独立工作树执行。确认应用、小组件、版本号、图标、许可资源和包内无测试插件等检查通过。执行 `(cd dist && shasum -a 256 -c SHA256SUMS.txt)`，记录包名和摘要。
- [ ] 核对候选提交与已验证内容，列明阻断项和未确认项。任何必需验证失败或未执行时，不宣称可发布。若后续合并或依赖更新改变了候选内容，应重新验证。

## 3. 经授权后发布与回查

- [ ] 大版本验收后按约定合并至 `main`，核对最终提交与 `vX.Y.Z` 标签。推送版本标签会触发[打包工作流](../.github/workflows/release.yml)并创建或更新草稿，确认发布授权后再操作。
- [ ] 核对草稿的目标提交、发布说明、未签名 IPA 和 SHA256SUMS.txt。下载草稿附件，用随附摘要校验该次构建的 IPA，再按授权公开。区分本机构建和远端重新构建的摘要。
- [ ] 公开后核对 GitHub Release 附件下载和[软件源工作流](../.github/workflows/sidestore.yml)，分别确认 `main` 的 `sidestore/apps.json`、[公开软件源](https://n015.top/neomusic/apps.json) 的版本、下载链接和大小，验证公开下载包的摘要。若缓存未刷新，单独报告分发状态。

## 交付记录

| 检查项 | 结果与证据 |
|---|---|
| 候选版本、两个仓库提交与工作树 | |
| 联调依赖来源、各套测试的通过 / 失败 / 跳过数、日志目录 | |
| 真机验收、未覆盖场景 | |
| 独立工程锁定版本、提交与复验结果 | |
| Release 包名、版本和校验结果 | |
| 授权范围、标签、草稿、公开附件与软件源 | |
| 阻断项及后续处理 | |
