## Me2Tune

[![build](https://github.com/DawnLiExp/Me2Tune/actions/workflows/main.yml/badge.svg?branch=main)](https://github.com/DawnLiExp/Me2Tune/actions/workflows/main.yml)
[![Swift-6](https://img.shields.io/badge/Swift-6-orange?logo=swift&logoColor=white)](#)
[![License](https://img.shields.io/badge/License-MIT-blue)](https://opensource.org/licenses/MIT)

[English](README.md) | [中文](docs/README_zh.md)

Me2Tune is a macOS local music player. The official one just didn't feel right, so I made my own.

## 📸 Screenshots

<div align="center">
  <img src="docs/screenshot1.png" width="32%" alt="Playlist"/>
  <img src="docs/screenshot2.png" width="32%" alt="Album Collection"/>
  <img src="docs/screenshot7.png" width="29.2%" alt="Lyrics"/>
</div>

<div align="center">
  <img src="docs/screenshot3.png" width="25%" alt="Mini Player"/>
</div>

<div align="center">
  <img src="docs/screenshot4.png" width="32%" align="bottom" alt="Feature Settings"/>
  <img src="docs/screenshot5.png" width="32%" align="bottom" alt="Appearance Settings"/>
  <img src="docs/screenshot6.png" width="32%" align="bottom" alt="Statistics"/>
</div>

## ✨ Features

- Plays FLAC, MP3, AAC, ALAC, Ogg Vorbis, Opus, APE, WAV, and other common audio formats
- Edits tags, embedded lyrics, and cover art in MP3, FLAC, M4A (AAC/ALAC), Ogg Vorbis, Ogg Opus, APE, and standard PCM WAV files
- GPU-accelerated half-disc rotation animation
- Mini floating player window
- Dedicated lyrics window with scrolling highlights and click-to-seek on timed lines
- Playback statistics with charts
- Full macOS media key support and Now Playing integration
- Window-aware update throttling for reduced CPU overhead

## 💡 Tips

- **Drag & drop**: Drop audio files or albums anywhere in the window to add them. Drag tracks or albums within their lists to reorder them.
- **Tag editing**: Right-click a track and choose **Edit Tags…** to view its metadata. Saving writes changes to the audio file. WAV files with additional metadata such as RIFF INFO music tags, BEXT, or iXML open read-only.
- **Lyrics lookup order**: Matching local `.lrc` file (e.g. `a.lrc` for `a.mp3`) → embedded lyrics → lyrics cache → [LRCLIB](https://lrclib.net/).
- **Cover art lookup order**: Memory cache → disk cache → embedded artwork → first supported image in the same folder, in alphabetical order (e.g. `.jpg`, `.png`).
- **Database backup and restore**: The database is in `~/Library/Application Support/Me2Tune`. I use [PocketPrefs](https://github.com/DawnLiExp/PocketPrefs) to back it up and restore it.
- **Window dragging**: Drag the main window by its title bar or the background outside the playlist and album collection. On some Macs with Apple silicon, only the title bar works. In Mini mode, drag the cover art or track title.
- **Lyrics docking**: Press **⌘L** to open the lyrics window. Drag it to either side of the main window and align the top edges. In Mini mode, place it above or below the player and align the left edges. Once docked, the windows move together.

<details>
<summary>Video · Window dragging and automatic lyrics docking (13s)</summary>

https://github.com/user-attachments/assets/bf0bd872-2b63-45a1-9207-37ac5a02c6f1

</details>

## 🖥 Requirements

- macOS 15.0+

## 📦 Installation

The app is ad-hoc signed and not notarized. After installation, remove the Gatekeeper quarantine attribute and re-sign the app:

```bash
xattr -cr /Applications/Me2Tune.app
codesign -fs - /Applications/Me2Tune.app
```

## 🛠 Tech Stack

- Swift 6 + SwiftUI with strict concurrency
- [TagLib](https://taglib.org/) via an Objective-C++ bridge for audio metadata
- SwiftData for persistence with schema migration support
- Observation framework (`@Observable`) instead of Combine
- Structured concurrency (async/await, TaskGroup)

## 🙏 Acknowledgements

This project is made possible by [SFBAudioEngine](https://github.com/sbooth/SFBAudioEngine) for audio processing, and the generously open [LRCLIB](https://lrclib.net/) API for synchronized lyrics.
