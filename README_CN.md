# ClipShelf

<p align="center">
  macOS 菜单栏剪贴板历史。<br>
  复制时处理 · 本地搜索 · 按应用调整复制格式
</p>

[English](README.md)

---

<table align="center">
  <tr>
    <td align="center" width="33%">
      <img src="assets/screenshot-history.png" alt="历史列表" />
      <br />
      <sub><b>历史</b> — 来源应用、脱敏密钥</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-search.png" alt="搜索与筛选" />
      <br />
      <sub><b>搜索</b> — 模糊搜索 + 应用筛选</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-general.png" alt="设置·通用" />
      <br />
      <sub><b>设置 · 通用</b> — 快捷键、历史上限、自动清理</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-rules.png" alt="设置·规则" />
      <br />
      <sub><b>设置 · 规则</b> — 复制时处理、可试运行</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-data.png" alt="设置·数据" />
      <br />
      <sub><b>设置 · 数据</b> — 备份与导入</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-about.png" alt="设置·关于" />
      <br />
      <sub><b>设置 · 关于</b> — 版本、更新、链接</sub>
    </td>
  </tr>
</table>


## 它做什么

ClipShelf 保存可搜索的剪贴板历史，并在入库前可选地运行规则。选中记录后，ClipShelf 会将内容复制到剪贴板并返回原应用。

本地工具，无需账号。历史只保存在本机。

## 功能

### 剪贴板历史
- 文本、富文本、图片、文件路径
- 置顶
- 模糊搜索与全文搜索（SQLite FTS）
- 热/冷分层加载，历史量大时仍保持响应

### 复制时规则
- 去除常见 URL 追踪参数
- 标记敏感内容（银行卡、API Key、私钥等），可设过期
- 自定义规则：正则、来源应用、内容类型，或沙箱 JavaScript

### 从历史记录复制
- 点击记录或选中后按回车即可复制。在「设置 → 通用」中开启「按应用调整复制格式」后，ClipShelf 会根据打开面板前使用的应用调整格式。例如，从 Obsidian 打开面板时，复制网址会得到 Markdown 链接。
- 关闭该开关可原样复制历史记录，保留富文本格式。
- 按 `⌘⌥V` 在鼠标旁打开快速复制面板。
- 需要纯文本时，右键选择“复制为纯文本”，或按住 Option 点击记录。

### 其它
- 菜单栏应用，默认全局快捷键 `⌘⇧V`
- 图片 OCR（设备端 Vision）
- 点击**新增**（⌘N），可输入文字，也可选择、拖入或粘贴图片。点击**添加到历史记录**后，系统剪贴板内容保持不变。
- 导入 / 导出
- 中英文界面

## 安装

从最新 [GitHub Release](https://github.com/shiaho777/clipshelf/releases/latest) 下载 DMG。

1. 打开 DMG，将 **ClipShelf** 拖到 **应用程序**
2. 启动 ClipShelf

若提示**已损坏**，在终端执行：

```bash
xattr -cr /Applications/ClipShelf.app
```

然后再打开。需要 macOS 13+。


## 使用

1. 启动 ClipShelf — 图标出现在菜单栏
2. 正常复制 — 内容进入历史
3. 按 `⌘⇧V` 打开面板，点击记录，或用方向键选中后按回车复制。
4. 在目标应用中按 `⌘V` 粘贴。

## 隐私

- 历史只保存在本机（`~/Library/Application Support/ClipShelf/`）
- 无账号、无云同步、无遥测
- 默认排除密码管理器

若系统拦截或提示已损坏，是下载带来的本地隔离属性，不是远程访问。用上面的 `xattr` 命令清除即可。


## 开发

需要 macOS 13+、Xcode 15+、[XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
git clone https://github.com/shiaho777/clipshelf.git
cd clipshelf
xcodegen generate
xcodebuild -scheme ClipShelf -configuration Release build
xcodebuild test -scheme ClipShelfTests -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

## 许可证

MIT — 见 [LICENSE](LICENSE)。
