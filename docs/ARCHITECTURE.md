# How Sheer works

FFmpeg reads and decodes. macOS displays. Between them sits a small engine whose job is timing: one clock, one position, nothing shown that does not belong to it.

```mermaid
flowchart LR
    F[File or stream] --> D[Demuxer]
    D -->|video packets| V[Decoder<br/>VideoToolbox or CPU]
    D -->|stereo| A[Decoder] --> O[Sheer's audio output]
    D -->|surround, Dolby| S[System audio renderer]
    D -->|Dolby Vision, still coded| L
    D -->|subtitles| T[Subtitle store] --> R[Text at screen resolution]
    V -->|tagged pixel buffers| L[AVSampleBufferDisplayLayer]
    O -->|"this sample is heard at this instant"| C((Clock))
    S --> C
    C --> L
```

## Layout

| Path | What it holds |
|---|---|
| `Sources/SheerCore` | The engine, in Objective-C and C. No interface code |
| `SheerPlayer.m` | Demuxing, decoding, the clock and seeking. One thread each for demux, video, audio and clock |
| `SheerAudioOutput.m` | The always-running output unit: a lock-free ring buffer that publishes the audio clock |
| `SheerFrameConverter.m` | Decoded frame to pixel buffer, with color, HDR metadata and pixel aspect attached |
| `SheerSubtitles.m` | Subtitle decoding and the ASS tag parser |
| `SheerThumbnailer.m` | Preview frames for the timeline, on a decoder of its own |
| `Sources/Sheer` | The app, in Swift: an AppKit window with SwiftUI controls on top |
| `Localization` | The interface texts, one folder per language |
| `Sources/sheercli` | A test harness that plays, seeks and steps, and prints what it measured |

## The clock

Sound is the master, because ears notice what eyes forgive.

`AVSampleBufferAudioRenderer`, the usual choice, needs about half a second before the first sound after every start and seek. For stereo, Sheer runs its own output unit instead. It never stops: while paused it plays silence, so starting costs one render cycle. Every cycle it publishes which media time is heard at which host time, with the device's latency included. The video clock is anchored to that and corrected if it drifts by more than 4 ms. With Bluetooth headphones the picture is held back by the same amount as the sound.

## Seeking

1. The demuxer jumps to the keyframe before the target. Containers without an index (MPEG-TS) can overshoot; Sheer notices the first frame is too late and aims further back.
2. Frames before the target are decoded and dropped. Those no other frame depends on are not decoded at all.
3. The frame that contains the target is shown at once, and the clock is parked on it.
4. Playback resumes when the audio output confirms it is playing.

While you drag along the timeline, requests are keyframe seeks and only the newest one counts. Letting go lands on the exact frame.

## HDR and Dolby Vision

HDR10 and HLG frames are handed over with their color tags and mastering metadata, and the system maps them to what the display can show.

Dolby Vision profiles 5 and 8 skip FFmpeg's decoder. The packets go to the display layer still coded, described by an `hvcC` and a `dvcC` or `dvvC` box, and the system decodes and processes them. If it refuses the stream, the ordinary path takes over and shows the base layer.

## Surround and Dolby audio

Tracks with more than two channels go to the system's renderer: Dolby Digital and Dolby Digital Plus still coded, for Apple's decoder; everything else as multichannel PCM. The system places the channels for the speakers or headphones in use. The render synchronizer then keeps time, and the video clock is re-sourced to it. This path has the half second that the stereo path avoids. `D` turns it off.

## Subtitles

Text is drawn at the resolution of the screen, not of the video, so it stays sharp over a DVD. Files that are not UTF-8 (GBK, Big5, Shift-JIS, EUC-KR) are recognised and converted.

## Driving the app from a script

`SHEER_SCRIPT` runs steps in the app and saves real pictures of its window, without screen-recording permission. This is how the images in the README were taken:

```bash
SHEER_SCRIPT="wait=2;seek=3;pause;controls;snapshot=/tmp/sheer.png;quit" \
  dist/Sheer.app/Contents/MacOS/Sheer film.mkv
```

Scripted runs are silent and leave your preferences alone. Other switches, for the app and for `sheercli`:

| Variable | Effect |
|---|---|
| `SHEER_DEBUG=1` | Prints the engine's timeline |
| `SHEER_AUDIO_DUMP=out.wav` | Saves what was handed to the audio device, before volume |
| `SHEER_DOLBY_CHECK=out.wav` | Saves Apple's decode of the Dolby packets, to check the channels |
| `SHEER_NO_DV=1`, `SHEER_NO_SURROUND=1` | Turn off the two system paths (`sheercli` only) |
