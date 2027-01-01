<div align="center">
  <h1><img src="assets/readme/clipshelf.svg" width="100%" alt="ClipShelf"></h1>
  <h3>Clipboard history in your Mac menu bar</h3>
  <p>Press <kbd>⇧⌘V</kbd> to find text, images or files. Copy a result or grant permission to paste it directly.</p>
  <p><b>English</b> &nbsp;·&nbsp; <a href="README_CN.md">简体中文</a></p>
  <p>
    <a href="https://github.com/shiaho777/clipshelf/releases/latest"><img src="https://img.shields.io/github/v/release/shiaho777/clipshelf?color=0969da" alt="Latest release"></a>
    <a href="#quick-start"><img src="https://img.shields.io/badge/macOS-13%2B-212936?logo=apple&amp;logoColor=white" alt="macOS 13+"></a>
    <a href="https://github.com/shiaho777/clipshelf/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/shiaho777/clipshelf/ci.yml?branch=main&amp;label=CI" alt="Build and tests"></a>
  </p>
  <p>
    <a href="https://github.com/shiaho777/clipshelf/releases/download/v2.0.0/ClipShelf-2.0.0.dmg"><img src="assets/readme/download-en.svg" width="218" alt="Download ClipShelf 2.0.0 DMG"></a>
    <a href="https://github.com/shiaho777/clipshelf/releases"><img src="assets/readme/releases-en.svg" width="218" alt="All releases"></a>
  </p>
  <p><sub>v2.0.0 &nbsp;·&nbsp; Apple Silicon &nbsp;·&nbsp; macOS 13+</sub></p>
  <p><a href="#quick-start">Start</a> &nbsp;·&nbsp; <a href="#add-and-organize">Add</a> &nbsp;·&nbsp; <a href="#formatting-and-rules">Rules</a> &nbsp;·&nbsp; <a href="#privacy-and-backups">Backups</a></p>
</div>

Use the floating toolbar to select multiple items, switch languages, or open settings. Choose from five themes in **Settings → General**. The panels below show Ocean and Iris.

<p align="center">
  <img src="assets/readme/en-history.png" width="384" alt="Light history panel with a pinned meeting time, a lighthouse image, a message, a color, a URL and the floating toolbar">
  <img src="assets/readme/en-search.png" width="384" alt="Dark panel with five results for “design” highlighted and the first result selected">
</p>

## Quick start

1. Download [ClipShelf-2.0.0.dmg](https://github.com/shiaho777/clipshelf/releases/download/v2.0.0/ClipShelf-2.0.0.dmg), open it and drag **ClipShelf** into **Applications**. If you're upgrading, quit the previous version first.
2. Launch ClipShelf and look for its icon in the menu bar. Copy a sentence, then copy a URL.
3. Click the destination field, press <kbd>⇧⌘V</kbd> and type a few words from the sentence.
4. Click the result or select it with <kbd>↑</kbd> <kbd>↓</kbd> and press <kbd>Return</kbd>. With Auto-Paste authorized, the sentence appears at the cursor. Otherwise, press <kbd>⌘V</kbd> to paste it.

### Paste on click

**Auto-Paste** is on by default. If the panel shows **Allow Auto-Paste**, click it and enable ClipShelf in **System Settings → Privacy & Security → Accessibility**. Return to the destination app and reopen the panel.

To always copy without pasting, turn off **Settings → General → Auto-Paste**. For a single copy, right-click and choose **Copy**. <kbd>Option</kbd>-click or press <kbd>⇧Return</kbd> for a plain text copy.

> The v2.0.0 app is ad hoc signed and has not been notarized by Apple. The [release page](https://github.com/shiaho777/clipshelf/releases/tag/v2.0.0) lists the SHA-256 checksum for the DMG.

### Remember the app but not the words?

Choose an app under **Source**, or switch to **Text** or **Image** to narrow the list. ClipShelf recognizes text in images on your Mac, so a phrase from a screenshot can bring back the original image. Search includes older entries, too.

| To do this | In the main panel |
| --- | --- |
| Preview a long note or image | Right-click and choose **Preview**, or press Space with a row selected and the search field out of focus. |
| Keep an item at the top | Right-click it and choose **Pin**. |
| Reformat minified JSON | Right-click and choose **Transform → Format JSON** to copy the formatted result. |
| Compare two drafts | Click **Multi-select**, select two text entries and click **Compare**. |
| Copy several passages together | Click **Multi-select**, choose the entries and click **Merge & Copy**. The passages appear on separate lines in list order. |

## Add and organize

Save an agenda for your next meeting **without replacing what's on your clipboard**.

1. Click **+** in the upper-right corner or press <kbd>⌘N</kbd>. Click **+** again to collapse the editor. Reopen it in the same panel to continue your draft.
2. Type a note under **Text**, or switch to **Image** to choose, drop or paste an image up to 64 MB.
3. Click **Add to History** or press <kbd>⌘Return</kbd>. ClipShelf returns to **All** with the new item selected.

<p align="center">
  <img src="assets/readme/en-add.png" width="380" alt="Add to History with a Thursday design review agenda in the text editor">
  <img src="assets/readme/en-data.png" width="380" alt="Data settings with compact backup export and imports from ClipShelf, Maccy and Alfred">
</p>

Under **Settings → General**, adjust **History Limit** and **Auto Cleanup**. To keep fewer recent entries in memory, lower **Memory Hot Window**. Older entries remain searchable.

## Formatting and rules

Turn on **App-aware Copy** in **Settings → General**. When you copy an item from history, ClipShelf formats it for the app you were using just before opening the panel.

| Desired format | How to get it |
| --- | --- |
| Markdown link | Open the panel from Obsidian. Copying a URL gives you `[developer.apple.com](https://developer.apple.com/design/)`. |
| Saved formatting | Turn the switch off. The URL stays `https://developer.apple.com/design/` and rich text keeps its styling. |
| Plain text just this once | <kbd>Option</kbd>-click an item or right-click and choose **Copy as Plain Text**. |

Rules run before ClipShelf saves an item to history. In **Settings → Rules**, enter `https://example.com/?utm_source=mail` under **Test Rules** and click **Run Test**. With **Strip URL Tracking** enabled, the result is `https://example.com/`.

<p align="center">
  <img src="assets/readme/en-general.png" width="384" alt="General settings with Auto-Paste, five themes, History Limit, Memory Hot Window and App-aware Copy">
  <img src="assets/readme/en-rules.png" width="384" alt="Rules settings and a test result showing the example URL with the utm_source parameter removed">
</p>

Choose **Add Rule** to match a source app, content type or regular expression. You can pin a match, replace text or discard the item. For custom processing, see the [sandboxed JavaScript guide](docs/SCRIPTING.md).

## Privacy and backups

- History stays on your Mac in `~/Library/Application Support/ClipShelf/`. No account, cloud sync or telemetry.
- ClipShelf skips several password managers by default, including 1Password and Bitwarden. The built-in **Detect Sensitive Content** rule sets a 60-second expiry on matches. ClipShelf encrypts text marked as sensitive before writing it to the database.
- Moving to another Mac? In **Settings → Data**, export a `.csb` or `.clipbackup` file. Choose **Import Backup** on the new Mac. You can also import history from Maccy or Alfred.
- Export CSV or Markdown to work with entries in other tools. Keep exported files private as they may contain sensitive information.

## Build from source

Install Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then run these commands on macOS.

```bash
git clone https://github.com/shiaho777/clipshelf.git
cd clipshelf
xcodegen generate
xcodebuild build -project ClipShelf.xcodeproj -scheme ClipShelf -configuration Release -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project ClipShelf.xcodeproj -scheme ClipShelfTests -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

[Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Report an issue](https://github.com/shiaho777/clipshelf/issues) · [MIT license](LICENSE)
