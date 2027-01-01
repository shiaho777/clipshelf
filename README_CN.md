<div align="center">
  <h1><img src="assets/readme/clipshelf.svg" width="100%" alt="ClipShelf"></h1>
  <h3>从 Mac 菜单栏找回复制过的内容</h3>
  <p>按 <kbd>⇧⌘V</kbd> 搜索文字、图片和文件。选中记录后可复制，授权后还能直接粘贴。</p>
  <p><a href="README.md">English</a> &nbsp;·&nbsp; <b>简体中文</b></p>
  <p>
    <a href="https://github.com/shiaho777/clipshelf/releases/latest"><img src="https://img.shields.io/github/v/release/shiaho777/clipshelf?color=0969da" alt="最新版本"></a>
    <a href="#安装与使用"><img src="https://img.shields.io/badge/macOS-13%2B-212936?logo=apple&amp;logoColor=white" alt="macOS 13 及以上"></a>
    <a href="https://github.com/shiaho777/clipshelf/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/shiaho777/clipshelf/ci.yml?branch=main&amp;label=CI" alt="构建与测试"></a>
  </p>
  <p>
    <a href="https://github.com/shiaho777/clipshelf/releases/download/v2.0.0/ClipShelf-2.0.0.dmg"><img src="assets/readme/download-zh.svg" width="218" alt="下载 ClipShelf 2.0.0 DMG"></a>
    <a href="https://github.com/shiaho777/clipshelf/releases"><img src="assets/readme/releases-zh.svg" width="218" alt="查看全部版本"></a>
  </p>
  <p><sub>v2.0.0 &nbsp;·&nbsp; Apple Silicon &nbsp;·&nbsp; macOS 13 及以上</sub></p>
  <p><a href="#安装与使用">快速上手</a> &nbsp;·&nbsp; <a href="#新增与整理">新增</a> &nbsp;·&nbsp; <a href="#复制格式与规则">格式与规则</a> &nbsp;·&nbsp; <a href="#隐私与备份">备份</a></p>
</div>

在底部悬浮工具栏，可以多选记录、切换语言或打开设置。**设置 → 通用** 提供五种主题，下图展示了「海蓝」和「鸢尾」。

<p align="center">
  <img src="assets/readme/zh-history.png" width="384" alt="浅色历史面板，显示置顶的评审时间、灯塔图片、消息、色值、网址和底部悬浮工具栏">
  <img src="assets/readme/zh-search.png" width="384" alt="深色面板中搜索“设计”，五条结果高亮显示匹配文字，首条已选中">
</p>

## 安装与使用

1. 下载 [ClipShelf-2.0.0.dmg](https://github.com/shiaho777/clipshelf/releases/download/v2.0.0/ClipShelf-2.0.0.dmg)，打开后把 **ClipShelf** 拖到 **应用程序**。如果正在升级，先退出旧版。
2. 打开 ClipShelf，在菜单栏找到它的图标。照常复制一段文字，再复制一个网址。
3. 点一下目标输入框，按 <kbd>⇧⌘V</kbd> 打开面板，输入刚才那段文字里的几个字。
4. 点击结果，或用 <kbd>↑</kbd> <kbd>↓</kbd> 选中后按 <kbd>Return</kbd>。已授权自动粘贴时，文字会插入光标位置。未授权时，回到原应用按 <kbd>⌘V</kbd> 粘贴。

### 点击记录直接粘贴

**自动粘贴** 默认开启。如果面板显示 **授权自动粘贴**，点击它，在 macOS **系统设置 → 隐私与安全性 → 辅助功能** 中允许 ClipShelf。然后回到目标输入框，重新打开面板。

如果只想复制，可以关闭 **设置 → 通用 → 自动粘贴**。临时只复制一次，右键选 **复制**。按住 <kbd>Option</kbd> 点击或按 <kbd>⇧Return</kbd> 可以只复制纯文本。

> v2.0.0 使用本地临时签名，未经 Apple 公证。可在[发布页](https://github.com/shiaho777/clipshelf/releases/tag/v2.0.0)核对安装包的 SHA-256。

### 只记得在哪个应用里复制过？

点 **来源** 选取应用，或切到 **文字**、**图片** 缩小范围。ClipShelf 会在本机识别图片里的文字，搜截图中的一句话也能找到原图。搜索范围包括较早的历史记录。

| 想做什么 | 在主面板中操作 |
| --- | --- |
| 快速查看全文或大图 | 右键选择 **预览**，或在列表中选中记录后按空格 |
| 留住常用内容 | 右键选择 **置顶**，让记录留在列表顶部 |
| 整理一行压缩过的 JSON | 右键选择 **转换 → 格式化 JSON**，结果会复制到剪贴板 |
| 对比两版文字 | 点 **多选**，勾选两条文字记录，再点 **对比** |
| 一次复制多段文字 | 点 **多选**，勾选记录后点 **合并复制**。各段按列表顺序分行排列 |

## 新增与整理

下次开会要用的议程，可以提前存进历史记录，**当前剪贴板的内容不会被替换**。

1. 点主面板右上角的 **＋** 或按 <kbd>⌘N</kbd>。再点一次 **＋** 可收起编辑器，在同一面板中重新打开即可继续编辑草稿。
2. 在 **文字** 中输入多行内容，或切到 **图片**，选择、拖入或粘贴一张不超过 64 MB 的图片。
3. 点 **添加到历史记录** 或按 <kbd>⌘Return</kbd>。保存后，面板会回到 **全部** 并选中新记录。

<p align="center">
  <img src="assets/readme/zh-add.png" width="380" alt="新增历史记录窗口，文字页中已填入周四设计评审议程">
  <img src="assets/readme/zh-data.png" width="380" alt="设置中的数据页，可导出紧凑备份，或导入 ClipShelf、Maccy 和 Alfred 的历史">
</p>

在 **设置 → 通用** 调整 **历史记录上限** 和 **自动清理**。如果想减少常驻内存，可以调小 **内存热窗口**。它只决定内存里保留多少条近期记录，较早的记录仍能搜到。

## 复制格式与规则

在 **设置 → 通用** 开启 **按应用调整复制格式**。从历史记录复制时，ClipShelf 会根据打开面板前使用的应用选择格式。

| 想要的格式 | 怎么做 |
| --- | --- |
| Markdown 链接 | 从 Obsidian 打开面板，复制网址会得到 `[developer.apple.com](https://developer.apple.com/design/)` |
| 保留原格式 | 关闭这个开关。网址仍是 `https://developer.apple.com/design/`，富文本保留原有样式 |
| 临时复制纯文本 | 按住 <kbd>Option</kbd> 点击记录，或右键选择 **复制为纯文本** |

规则会在内容存入历史记录前生效。打开 **设置 → 规则**，在 **测试规则** 中输入 `https://example.com/?utm_source=mail`，点击 **运行测试**。启用 **清除 URL 追踪参数** 后，结果会变成 `https://example.com/`。

<p align="center">
  <img src="assets/readme/zh-general.png" width="384" alt="通用设置中的自动粘贴、五种主题、历史记录上限、内存热窗口和按应用调整复制格式">
  <img src="assets/readme/zh-rules.png" width="384" alt="规则设置和测试结果，示例网址中的 utm_source 参数已被移除">
</p>

点 **添加规则**，可以按来源应用、内容类型或正则表达式匹配记录，再自动置顶、替换文字或丢弃。更复杂的处理可用[沙箱 JavaScript 脚本](docs/SCRIPTING.md)。

## 隐私与备份

- 历史保存在本机的 `~/Library/Application Support/ClipShelf/`。无需账号，无云同步或遥测。
- 默认跳过 1Password、Bitwarden 等密码管理器。内置的 **检测敏感内容** 规则会给识别出的敏感记录设置 60 秒有效期。标记为敏感的文字在写入数据库前会加密。
- 换 Mac 时，在 **设置 → 数据** 导出 `.csb` 或 `.clipbackup`，再到新 Mac 上选择 **导入备份**。也可以从 Maccy 或 Alfred 导入历史。
- 需要在其他工具中阅读或整理记录时，可导出 CSV 或 Markdown。导出文件可能包含私人内容，请妥善保管。

## 从源码构建

安装 Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)，在 macOS 上运行以下命令。

```bash
git clone https://github.com/shiaho777/clipshelf.git
cd clipshelf
xcodegen generate
xcodebuild build -project ClipShelf.xcodeproj -scheme ClipShelf -configuration Release -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project ClipShelf.xcodeproj -scheme ClipShelfTests -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

[更新日志](CHANGELOG.md) · [参与贡献](CONTRIBUTING.md) · [反馈问题](https://github.com/shiaho777/clipshelf/issues) · [MIT 许可证](LICENSE)
