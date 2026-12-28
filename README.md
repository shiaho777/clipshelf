<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="ClipShelf">
</p>

<h1 align="center">ClipShelf</h1>

<p align="center">
  macOS menu bar clipboard history.<br>
  Rules on copy · app-aware paste · local search
</p>

<p align="center">
  <a href="README_CN.md">中文文档</a>
</p>

---

<table align="center">
  <tr>
    <td align="center" width="33%">
      <img src="assets/screenshot-history.png" alt="History list" />
      <br />
      <sub><b>History</b> — source apps, masked secrets</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-search.png" alt="Search and filters" />
      <br />
      <sub><b>Search</b> — fuzzy search with app filters</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-general.png" alt="Settings General" />
      <br />
      <sub><b>Settings · General</b> — hotkeys, history, paste</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-rules.png" alt="Settings Rules" />
      <br />
      <sub><b>Settings · Rules</b> — rules on copy, test drive</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-data.png" alt="Settings Data" />
      <br />
      <sub><b>Settings · Data</b> — backup, importers</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshot-settings-about.png" alt="Settings About" />
      <br />
      <sub><b>Settings · About</b> — version, updates, links</sub>
    </td>
  </tr>
</table>


## What it does

ClipShelf keeps a searchable history of what you copy, and applies optional rules before items are stored. When you paste from history, it can adjust formatting for the app you are pasting into.

It is a local utility. No account is required. History stays on this Mac.

## Features

### Clipboard history
- Text, rich text, images, and file paths
- Pin important items
- Fuzzy search and full-text search (SQLite FTS)
- Hot/cold loading so large histories stay responsive

### Rules on copy
- Strip common URL tracking parameters
- Flag sensitive content (cards, API keys, private keys) with optional expiry
- Custom rules: regex, source app, content type, or sandboxed JavaScript

### App-aware paste
- Adjusts format for common targets (editors, terminals, notes, messaging, email)
- Optional paste queue for sequential pastes

### Other
- Menu bar app with global hotkey (`⌘⇧V` by default)
- OCR for images (on-device Vision)
- Use **Add** (⌘N) to type text, choose or drop an image, or paste one from the clipboard. **Add to History** saves it without changing the system clipboard.
- Import / export
- Chinese and English UI

## Install

Download the DMG from the latest [GitHub Release](https://github.com/shiaho777/clipshelf/releases/latest).

1. Open the DMG and drag **ClipShelf** to **Applications**
2. Launch ClipShelf

If macOS says the app is **damaged**, run in Terminal:

```bash
xattr -cr /Applications/ClipShelf.app
```

Then open it again. Requires macOS 13+.


## Usage

1. Launch ClipShelf — it appears in the menu bar
2. Copy as usual — items are stored in history
3. Press `⌘⇧V` to open the panel, search, and paste
4. Grant Accessibility when prompted (needed to simulate paste)

## Privacy

- History stays on this Mac (`~/Library/Application Support/ClipShelf/`)
- No account, no cloud sync, no telemetry
- Password managers are excluded by default

If Gatekeeper blocks or marks the app as damaged, that is a local quarantine flag from the download, not remote access. Clear it with the `xattr` command above.


## Development

Requires macOS 13+, Xcode 15+, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
git clone https://github.com/shiaho777/clipshelf.git
cd clipshelf
xcodegen generate
xcodebuild -scheme ClipShelf -configuration Release build
xcodebuild test -scheme ClipShelfTests -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

```
Sources/
├── main.swift                    # App entry, panel, hotkeys
├── ClipboardManager.swift        # History facade / coordination
├── ClipboardMonitor.swift        # Pasteboard polling
├── ClipboardRuleEngine.swift     # Rules on capture
├── PasteAdapter.swift            # App-aware paste adapters
├── SQLiteHistoryStore.swift      # Persistence + FTS
├── MenuBarView.swift             # Main UI
└── ...
```

## License

MIT — see [LICENSE](LICENSE).
