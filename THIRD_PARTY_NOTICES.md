# Third-party notices

Sheer's own source code is under the [MIT License](LICENSE). This repository contains no third-party code.

The app links [FFmpeg](https://ffmpeg.org/). `scripts/bundle.sh` copies FFmpeg and the libraries it needs from your Homebrew installation into the app. Homebrew builds FFmpeg with its GPL parts enabled, so **an app bundle you build and pass on is covered by the GNU General Public License, version 3 or later**, and you must offer its source. Building it for yourself carries no such duty.

| Library | License |
|---|---|
| [FFmpeg](https://ffmpeg.org/) (Homebrew build) | GPL-3.0-or-later |
| [x264](https://www.videolan.org/developers/x264.html), [x265](https://github.com/Multicorewareinc/x265) | GPL-2.0-or-later |
| [LAME](https://lame.sourceforge.io/) | LGPL-2.0-or-later |
| [mpg123](https://www.mpg123.de/) | LGPL-2.1-only |
| [dav1d](https://code.videolan.org/videolan/dav1d) | BSD-2-Clause |
| [libvpx](https://www.webmproject.org/code/), [Opus](https://www.opus-codec.org/), [SVT-AV1](https://gitlab.com/AOMediaCodec/SVT-AV1) | BSD-3-Clause |
| [libvmaf](https://github.com/Netflix/vmaf) | BSD-2-Clause-Patent |
| [OpenSSL](https://openssl-library.org) | Apache-2.0 |
| [XZ Utils](https://tukaani.org/xz/) (liblzma) | 0BSD |

The exact set depends on your version of FFmpeg; `ls dist/Sheer.app/Contents/Frameworks` shows what went in.

Dolby, Dolby Vision, Dolby Atmos and Dolby Digital are trademarks of Dolby Laboratories. Sheer is not affiliated with or certified by Dolby; it hands these formats to the decoders built into macOS.

The mountain in the pictures and in the icon does not exist. `scripts/make_demo.swift` computes it.
