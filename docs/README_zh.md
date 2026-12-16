## Me2Tune

[![build](https://github.com/DawnLiExp/Me2Tune/actions/workflows/main.yml/badge.svg?branch=main)](https://github.com/DawnLiExp/Me2Tune/actions/workflows/main.yml)
[![Swift-6](https://img.shields.io/badge/Swift-6-orange?logo=swift&logoColor=white)](#)
[![License](https://img.shields.io/badge/License-MIT-blue)](https://opensource.org/licenses/MIT)

[English](../README.md) | [中文](README_zh.md)

Me2Tune 是一款 macOS 本地音乐播放器。官方的不顺手，界面不好看，所以自己做了一个。

## 📸 界面预览

<div align="center">
  <img src="screenshot1.png" width="32%" alt="playlist"/>
  <img src="screenshot2.png" width="32%" alt="专辑收藏"/>
  <img src="screenshot8.png" width="29.2%" alt="歌词"/>
</div>

<div align="center">
  <img src="screenshot3.png" width="25%" alt="mini界面"/>
</div>

<div align="center">
  <img src="screenshot4.png" width="32%" align="bottom" alt="功能设置"/>
  <img src="screenshot5.png" width="32%" align="bottom" alt="外观设置"/>
  <img src="screenshot6.png" width="32%" align="bottom" alt="统计"/>
</div>

## ✨ 功能特性

- 支持播放 M4A、MP3、FLAC、AAC、ALAC、Ogg Vorbis、Opus、APE、WAV 等音频格式
- 可编辑 MP3、FLAC、M4A（AAC／ALAC）、Ogg Vorbis、Ogg Opus、APE 和普通 PCM WAV 的标签、内嵌歌词及封面
- GPU 加速的半圆唱片旋转动画
- 悬浮迷你播放窗口
- 独立歌词窗口逐行高亮滚动，点击带时间标记的歌词可跳转到对应位置
- 数据统计与可视化图表
- 完整支持 macOS 媒体快捷键及 Now Playing 信息栏集成。
- 动态调整UI更新间隔，降低开销

## 💡 使用技巧

- **拖放操作**：将音频文件或专辑拖到窗口任意位置即可添加。在歌曲或专辑列表内拖动可调整顺序。
- **标签编辑**：右键点击歌曲，选择「编辑标签…」即可查看元数据。保存时会写入音频文件。含 RIFF INFO 音乐标签、BEXT 或 iXML 等附加信息的 WAV 文件仅供查看。
- **歌词查找顺序**：同名本地 `.lrc` 文件（如 `a.mp3` 对应 `a.lrc`）→ 内嵌歌词 → 歌词缓存 → [LRCLIB](https://lrclib.net/)。
- **封面查找顺序**：内存缓存 → 磁盘缓存 → 内嵌封面 → 同目录下的图片（按文件名字母顺序取第一张支持的图片，如 `.jpg`、`.png`）。
- **数据库备份与恢复**：数据库位于 `~/Library/Application Support/Me2Tune`。我使用 [PocketPrefs](https://github.com/DawnLiExp/PocketPrefs) 备份和恢复。
- **窗口拖动**：拖住标题栏或播放列表、专辑收藏以外的背景区域，即可移动主窗口。部分搭载 Apple 芯片的 Mac 只能通过标题栏移动主窗口。Mini 模式下，拖动封面或歌名即可移动窗口。
- **歌词自动吸附**：按 **⌘L** 打开歌词窗口。将它拖到主窗口左侧或右侧，对齐顶部。Mini 模式下，拖到播放器上方或下方，对齐左边缘。吸附后，歌词窗口会跟随播放器移动。

<details>
<summary>视频演示 · 窗口拖动与歌词自动吸附（13 秒）</summary>

https://github.com/user-attachments/assets/bf0bd872-2b63-45a1-9207-37ac5a02c6f1

</details>

## 🖥 系统要求

- macOS 15.0+

## 📦 安装

本应用使用临时签名，未经 Apple 公证。安装后请移除 Gatekeeper 隔离属性并重新签名：

```bash
xattr -cr /Applications/Me2Tune.app
codesign -fs - /Applications/Me2Tune.app
```

## 🛠 技术栈

- Swift 6 + SwiftUI，严格并发安全
- 通过 Objective-C++ 桥接 [TagLib](https://taglib.org/) 读写音频元数据
- SwiftData 持久化，支持 Schema 版本迁移
- Observation 框架（`@Observable`），替代 Combine
- 结构化并发（async/await、TaskGroup）

## 🙏 感谢

本项目的实现得益于 [SFBAudioEngine](https://github.com/sbooth/SFBAudioEngine) 强大的音频处理库与 [LRCLIB](https://lrclib.net/) 便捷的歌词服务，谨向这些卓越的开源项目致以诚挚谢意。
