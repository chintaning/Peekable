# Peekable

A fast, macOS-native menu bar utility for **peeking inside folders and archives** without opening new Finder tabs or extracting entire archives to disk.

---

## Features

- **Instant Floating HUD (`NSPanel`):** Non-activating `.hudWindow` panel stays pre-warmed in memory and preserves Finder focus.
- **Lazy Folder Loading & Progressive Sizes:** Opens large folders (including `node_modules` or deep project trees) in milliseconds by loading top-level entries first, expanding subfolders on demand, and computing deep folder sizes in the background with subtle relative size bars.
- **Zero-Extraction Archive Peeking:**
  - Streams table-of-contents without extracting archives to disk.
  - Supports **`.zip`**, **`.tar`**, **`.tar.gz` / `.tgz`**, **`.tar.bz2` / `.tbz2`**, **`.tar.xz` / `.txz`**, **`.cpio`**, **`.xar`**, **`.iso`**, plus `.cbz`, `.apk`, `.ipa`, `.jar`, `.epub` (and **`.7z` / `.rar`** when `7zz` or `unar` is installed).
  - **Nested Archives:** Peek into archives inside archives with a **Back** breadcrumb.
  - **Single-File Drag-Out & Open:** Drag any file straight out of an archive onto Desktop, Finder, or Slack—extracting only that file on demand.
  - **Extract All:** Cleanly extracts the full archive into a non-colliding sibling folder.
- **Keyboard-First Navigation:**
  - `⌥ + Space` (customizable in Settings) — Peek currently selected folder or archive in Finder.
  - `↑` / `↓` — Move selection.
  - `→` / `←` — Expand / collapse folders (or peek into nested archives).
  - `Return` — Open selected folder in Finder or open/extract selected file.
  - `⌘F` — Filter files (runs deep recursive search inside folders).
  - `⌘⇧.` — Toggle hidden dotfiles.
  - `⌘C` — Copy path.
  - `⌘T` — Open folder in Terminal.
  - `Esc` — Dismiss HUD (unless pinned).
- **Opt-in Finder `Spacebar` Override & Live Sync:** Optionally use `Spacebar` in Finder for folders and archives while passing regular files through to native Quick Look, and sync selection changes while the HUD is open.

---

## Architecture

- **`PeekCore` (Shared Framework):**
  - `TreeNode` — Unified `Sendable` model for filesystem and archive entries.
  - `FolderReader` — Fast async `FileManager` reader (top-level + on-demand children + background size & deep search).
  - `ZipReader` & `TarReader` — Zero-dependency `FileHandle` + `zlib` engines.
  - `BsdtarReader` & `SevenZipReader` — Extended format support via macOS `/usr/bin/tar` (`libarchive`) and optional `7zz`/`unar`.
  - `TempCache` — Automatic temporary file cache for single-file open/drag-out, cleaned on panel close and app quit.
- **`PeekableApp` (Menu Bar + Floating HUD):**
  - Pre-warmed `PeekPanel` (`NSPanel`) + SwiftUI `FileTreeView` + `SettingsView` + `FinderBridge` + `HotkeyManager` + `SpacebarOverrideManager`.

---

## Permissions

- **Automation (Finder):** Required when using the global hotkey to read the currently selected folder or archive in Finder (*System Settings → Privacy & Security → Automation*).
- **Accessibility (Optional):** Only required if you enable **Override Spacebar in Finder** or **Live Finder selection sync** in Settings (*System Settings → Privacy & Security → Accessibility*).

---

## Building from Source

Requirements: macOS 14.0+ and Xcode 16+.

```bash
xcodebuild build -project Peekable.xcodeproj -scheme Peekable -configuration Release
```

Run unit tests:

```bash
xcodebuild test -project Peekable.xcodeproj -scheme Peekable -destination 'platform=macOS'
```
