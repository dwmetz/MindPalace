# Mind Palace

A macOS menu bar app that indexes your Apple Notes, Safari Reading List, and local folders into a searchable, browser-accessible knowledge base — inspired by Sherlock Holmes's method of total mental recall.

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-blue) ![Swift](https://img.shields.io/badge/Swift-5.9-orange) ![License](https://img.shields.io/badge/license-MIT-green)

📖 **[Full write-up on Baker Street Forensics](https://bakerstreetforensics.com/mind-palace-2/)**

---

## What it does

Mind Palace runs quietly in your menu bar and serves a local web app at `http://localhost:8221`. From any browser on your Mac — or any device on your local network — you can search across:

- **Apple Notes** — full-text search including note body content
- **Safari Reading List** — titles, URLs, and preview text
- **Local folders** — files, PDFs, Office documents, source code, and more

Search is instant, runs entirely on your machine, and requires no cloud account.

<img src="Images/home.png" width="700" alt="Mind Palace home view">

---

## Features

- Full-text search with keyword highlighting and content previews
- Tag filtering via Apple Notes smart folders
- Click any note to read it inline or open it directly in Notes.app
- Click any file to open it in its native app
- Syntax-highlighted code viewer for 30+ file types
- PDF, DOCX, and PPTX text extraction
- Auto re-scan on a configurable interval (1–24 hours)
- macOS notifications on scan completion
- PWA-installable — add to your Mac's dock or iPhone home screen
- Launch at login via SMAppService

---

## Screenshots

### Menu Bar
<img src="Images/menu.jpeg" width="260" alt="Menu bar popover">

### Rooms Navigation
<img src="Images/rooms.png" width="700" alt="Rooms navigation view">

### Search
<img src="Images/search.png" width="700" alt="Search results with keyword highlighting">

### Settings
<img src="Images/config.png" width="440" alt="Configuration settings panel">

---

## Requirements

- macOS 13 Ventura or later (Apple Silicon and Intel)
- Full Disk Access granted to MindPalace in System Settings

## Installation

1. Download `MindPalace.zip` from the [latest release](  https://github.com/dwmetz/MindPalace/releases/latest/download/MindPalace.zip)
2. Unzip and move `MindPalace.app` to your Applications folder
3. Open it — the release binary is signed and notarized, so macOS will open it without a security warning
4. Grant **Full Disk Access**: System Settings → Privacy & Security → Full Disk Access → add MindPalace
5. The menu bar icon appears and the first scan runs automatically
6. Open `http://localhost:8221` in any browser

> **Note:** Full Disk Access is required to read Apple Notes and Safari Reading List. MindPalace accesses these files read-only and never transmits anything off your device.

## Building from source

Requires Xcode Command Line Tools and Swift 5.9+.

```bash
git clone https://github.com/dwmetz/MindPalace.git
cd MindPalace
bash build-app.sh
```

The script compiles, assembles the `.app` bundle, and signs it. If you want to produce a notarized build for distribution, you'll need your own Developer ID certificate and a configured `notarytool` keychain profile. For local use the signing step can be replaced with `codesign --sign -` (ad-hoc).

For quick iteration during development:

```bash
bash restart.sh
```

## Configuration

Click the gear icon in the web UI to configure:

- Up to 3 indexed folder paths with custom room labels
- Apple Notes indexing on/off
- Safari Reading List indexing on/off
- Auto re-scan interval

Settings are stored in `~/Library/Application Support/MindPalace/config.json`.

## Architecture

Mind Palace is a pure Swift app with no external dependencies:

| Component | Description |
|-----------|-------------|
| `MindPalaceApp.swift` | SwiftUI App entry point, AppDelegate |
| `AppState.swift` | Menu bar state, scan scheduling, notifications |
| `MenuBarView.swift` | SwiftUI menu bar popover |
| `Scanner/` | Notes (SQLite + JXA), Reading List (Bookmarks.plist), File system |
| `Server/HTTPServer.swift` | POSIX socket HTTP server, API routing, file serving |
| `Resources/index.html` | Single-file PWA frontend |

The HTTP server uses raw POSIX sockets and a GCD worker pool — no frameworks, no dependencies.

## Privacy

- Runs entirely on your Mac
- No data leaves your device
- No analytics, no telemetry
- Source is fully auditable

## License

MIT — see [LICENSE](LICENSE)

---

*"You see, but you do not observe." — S. Holmes*
