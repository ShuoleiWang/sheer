<div align="center">

<img src="docs/images/icon.png" width="128" alt="">

# Sheer

**Nothing but the picture.**

A native video player for macOS. It plays almost anything, lands on the exact frame, and stays out of the way.

English · [简体中文](README.zh-Hans.md)

<img src="docs/images/hero.jpg" width="900" alt="Sheer playing a 4K HDR film, with the controls directly on the picture">

</div>

## Out of the way

| While it plays | When you reach for it |
|:---:|:---:|
| <img src="docs/images/picture.jpg" alt="The window holds only the picture"> | <img src="docs/images/preview.jpg" alt="Controls and a timeline preview over the picture"> |
| No frame, no toolbar, not even a title. The window is the film. | Move the pointer and the controls appear on the picture. Stop, and they are gone. |

## What it does

- **Plays almost anything.** MP4, MKV, WebM, AVI, TS, MOV, FLV; H.264, HEVC, AV1, VP9, ProRes, MPEG-2 and MPEG-4. The GPU decodes what it can, the CPU takes the rest.
- **Shows HDR as HDR.** HDR10 and HLG go through Apple's own display path, so highlights on an XDR screen rise above white. Dolby Vision profiles 5 and 8 are decoded and processed by the system.
- **Seeks to the frame you asked for**, not to the keyframe nearby. Stepping moves exactly one frame, forwards or back.
- **Sounds at once.** Stereo runs through an output written for this player, so sound returns right after a seek instead of half a second later.
- **Dolby and surround.** Dolby Digital, Dolby Digital Plus and other 5.1 and 7.1 tracks are rendered by macOS, with spatial audio where your speakers or headphones support it.
- **Keeps subtitles sharp.** SRT, ASS, WebVTT, Blu-ray and DVD, drawn at the resolution of your screen. Files next to the film load by themselves, including older Chinese, Japanese and Korean encodings.
- **Treats old video well.** Interlaced footage becomes smooth, full frames.
- **Remembers where you were**, and goes on to the next episode in the folder.
- **Speaks 12 languages.** English, العربية, Deutsch, Español, Français, Italiano, 日本語, 한국어, Português, Русский, 简体中文 and 繁體中文. It follows your system, or you pick one in the menu.

## Measured

`./scripts/check.sh` generates a clip for each format, then opens, plays, seeks and steps through it and compares the result with what it should be. One run on an M3 Pro with macOS 27.2:

| | First frame | Exact seek | Landing error | Dropped |
|---|---:|---:|---:|---:|
| H.264 1080p | 69 ms | 146 ms | 0.0 ms | 0 |
| H.264 10-bit 1080p | 44 ms | 78 ms | 0.0 ms | 0 |
| HEVC 4K60 HDR10 | 77 ms | 239 ms | 0.2 ms | 0 |
| AV1 1080p | 17 ms | 389 ms | 0.0 ms | 0 |
| VP9 1080p | 69 ms | 361 ms | 0.0 ms | 0 |
| ProRes 422 1080p | 196 ms | 45 ms | 0.0 ms | 0 |
| MPEG-2 576i (TS) | 12 ms | 16 ms | 0.0 ms | 0 |

Seek time depends mostly on how far apart a file's keyframes are. Dragging along the timeline uses keyframes and is faster.

Press `I` in any film to see what Sheer is doing with it:

<div align="center"><img src="docs/images/info.jpg" width="640" alt="The playback info panel: codec, color, frames shown and dropped, audio path, timings"></div>

## Install

You need macOS 26 or later, Apple silicon, Xcode and [Homebrew](https://brew.sh). There is no download yet, so build it yourself:

```bash
brew install ffmpeg
git clone https://github.com/ShuoleiWang/sheer.git
cd sheer
./scripts/bundle.sh
```

Then drag `dist/Sheer.app` into Applications. It carries every library it needs, about 39 MB in all.

## Keys

| | | | |
|---|---|---|---|
| `Space` | Play, pause | `←` `→` | 5 seconds (1 minute with `⌥`) |
| `J` `L` | 10 seconds | `,` `.` | One frame back, forward |
| `0`–`9` | Jump to that tenth of the film | `[` `]` `\` | Slower, faster, normal speed |
| `↑` `↓` `M` | Volume, mute | `F` | Full screen |
| `S` | Next subtitle | `Z` `X` | Subtitles earlier, later |
| `A` | Next audio track | `−` `=` | Sound earlier, later |
| `D` | Dolby and surround on or off | `I` | Playback info |
| `T` | Float on top | `⌘S` | Save a screenshot |

On a trackpad, two fingers sideways scrub through the film; up and down change the volume.

## Not there yet

- Dolby Vision profile 5 and Dolby Atmos are built on Apple's interfaces but have not been checked against real films. Dolby Vision has been tested with one profile 8.4 clip.
- Dolby Vision profile 7 (UHD Blu-ray) shows its HDR10 base layer. TrueHD Atmos and DTS:X play their channels without the objects.
- Surround tracks need about half a second before sound after a seek. Stereo does not.
- ASS subtitles keep their styles, colors, positions and fades, but not animated transforms, drawings or karaoke.
- Blu-ray and DVD subtitles are implemented but have not been tested with real discs.
- No picture-in-picture, chapter list or settings window.
- The translations have not been checked by native speakers yet. [Corrections](CONTRIBUTING.md#translations) are very welcome.
- Tested on a single Mac. Reports are welcome.

## Read more

- [How Sheer works](docs/ARCHITECTURE.md): the clock, seeking, HDR and the audio paths
- [Contributing](CONTRIBUTING.md)

## License

Sheer's source code is under the [MIT License](LICENSE). A built app contains FFmpeg, so passing the app itself on falls under the GPL; see the [third-party notices](THIRD_PARTY_NOTICES.md).
