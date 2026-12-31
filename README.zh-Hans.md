<div align="center">

<img src="docs/images/icon.png" width="128" alt="">

# Sheer

**只有画面。**

一款 macOS 原生视频播放器。什么都能放，跳转准到帧，其余时间不打扰你。

[English](README.md) · 简体中文

<img src="docs/images/hero.jpg" width="900" alt="Sheer 正在播放一段 4K HDR 影片，控件直接浮在画面上">

</div>

## 不打扰

| 播放时 | 需要时 |
|:---:|:---:|
| <img src="docs/images/picture.jpg" alt="窗口里只有画面"> | <img src="docs/images/preview.jpg" alt="控件和时间轴缩略图浮在画面上"> |
| 没有边框，没有工具栏，标题也不留。窗口就是电影。 | 动一下鼠标，控件直接出现在画面上；停手就消失。 |

## 能做什么

- **几乎什么都能放。** MP4、MKV、WebM、AVI、TS、MOV、FLV；H.264、HEVC、AV1、VP9、ProRes、MPEG-2 和 MPEG-4。优先用显卡解码，解不了自动换成处理器。
- **真正的 HDR。** HDR10 和 HLG 走 Apple 自己的显示通道，在 XDR 屏幕上高光会亮过普通的白。杜比视界 profile 5 和 8 交给系统解码处理。
- **跳转落在你要的那一帧。** 不是附近的关键帧。逐帧前进、后退都正好一帧。
- **声音即时。** 立体声走专门为这个播放器写的输出，跳转后立刻出声，不用等半秒。
- **杜比与环绕声。** 杜比数字、杜比数字+ 和其他 5.1、7.1 音轨由 macOS 渲染，扬声器或耳机支持时有空间音频。
- **字幕始终清晰。** SRT、ASS、WebVTT、蓝光和 DVD 字幕，按屏幕分辨率绘制。影片旁边的字幕自动加载，GBK、Big5 等旧编码自动识别。
- **老片子也体面。** 隔行扫描的视频自动变成流畅的逐行画面。
- **记得你看到哪里**，看完接着放文件夹里的下一集。
- **12 种界面语言。** 简体中文、繁體中文、English、العربية、Deutsch、Español、Français、Italiano、日本語、한국어、Português、Русский。默认跟随系统，也可以在菜单里自己选。

## 实测

`./scripts/check.sh` 会为每种格式生成一段片子，逐个打开、播放、跳转、逐帧，再和应有的结果比对。以下是在 M3 Pro、macOS 27.2 上跑一次的结果：

| | 首帧 | 精确跳转 | 落点误差 | 丢帧 |
|---|---:|---:|---:|---:|
| H.264 1080p | 69 ms | 146 ms | 0.0 ms | 0 |
| H.264 10-bit 1080p | 44 ms | 78 ms | 0.0 ms | 0 |
| HEVC 4K60 HDR10 | 77 ms | 239 ms | 0.2 ms | 0 |
| AV1 1080p | 17 ms | 389 ms | 0.0 ms | 0 |
| VP9 1080p | 69 ms | 361 ms | 0.0 ms | 0 |
| ProRes 422 1080p | 196 ms | 45 ms | 0.0 ms | 0 |
| MPEG-2 576i（TS） | 12 ms | 16 ms | 0.0 ms | 0 |

跳转耗时主要取决于关键帧间隔。拖动时间轴走的是关键帧，会更快。

播放时按 `I`，可以看到 Sheer 正在怎么处理这部片子：

<div align="center"><img src="docs/images/info.jpg" width="640" alt="播放信息面板：编码、色彩、已显示和丢弃的帧数、音频通道、耗时"></div>

## 安装

需要 macOS 26 或更高版本、Apple 芯片、Xcode 和 [Homebrew](https://brew.sh)。目前没有现成的安装包，需要自己构建：

```bash
brew install ffmpeg
git clone https://github.com/ShuoleiWang/sheer.git
cd sheer
./scripts/bundle.sh
```

完成后把 `dist/Sheer.app` 拖进“应用程序”。它自带所需的全部库，约 39 MB。

## 快捷键

| | | | |
|---|---|---|---|
| `空格` | 播放、暂停 | `←` `→` | 5 秒（加 `⌥` 为 1 分钟） |
| `J` `L` | 10 秒 | `,` `.` | 上一帧、下一帧 |
| `0`–`9` | 跳到影片的十分之几 | `[` `]` `\` | 减速、加速、原速 |
| `↑` `↓` `M` | 音量、静音 | `F` | 全屏 |
| `S` | 下一条字幕 | `Z` `X` | 字幕提前、延后 |
| `A` | 下一条音轨 | `−` `=` | 声音提前、延后 |
| `D` | 开关杜比与环绕声 | `I` | 播放信息 |
| `T` | 窗口置顶 | `⌘S` | 截图 |

触控板双指左右滑动可以拖动进度，上下滑动调音量。

## 还做不到的

- 杜比视界 profile 5 和杜比全景声已按 Apple 的接口实现，但还没有用真实影片验证。杜比视界目前只用一段 profile 8.4 的测试片测过。
- 杜比视界 profile 7（UHD 蓝光原盘）只显示 HDR10 基础层。TrueHD 全景声和 DTS:X 只播放声道部分。
- 环绕声轨跳转后约半秒出声，立体声没有这个问题。
- ASS 字幕支持样式、颜色、位置和淡入淡出，不支持动画变换、绘图和卡拉 OK 效果。
- 蓝光和 DVD 字幕已经实现，但没有用真实光盘测过。
- 还没有画中画、章节列表和设置窗口。
- 各语言的译文还没有请母语者校对，欢迎[指正](CONTRIBUTING.md#translations)。
- 只在一台 Mac 上测过，欢迎反馈。

## 了解更多

- [Sheer 的工作原理](docs/ARCHITECTURE.md)（英文）：时钟、跳转、HDR 和音频通道
- [参与贡献](CONTRIBUTING.md)（英文）

## 许可证

Sheer 的源代码采用 [MIT 许可证](LICENSE)。构建出的应用包含 FFmpeg，因此分发应用本身要遵守 GPL，见[第三方声明](THIRD_PARTY_NOTICES.md)。
