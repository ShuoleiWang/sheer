# Contributing

Bug reports with a file attached are the most useful thing you can send. If the file cannot be shared, the output of `ffprobe -show_streams` and what you saw will do.

## Building

```bash
brew install ffmpeg
swift build
.build/debug/Sheer film.mkv
```

`./scripts/bundle.sh` makes the self-contained app in `dist/`.

## Before a pull request

```bash
./scripts/check.sh
```

It generates a clip for each format, then opens, plays, seeks and steps through all of them. It takes about a minute, makes no sound, and must pass. If you change how something looks, attach a picture; [the script hook](docs/ARCHITECTURE.md#driving-the-app-from-a-script) takes them for you.

## Translations

Each language is one file, `Localization/<code>.lproj/Localizable.strings`, with the English text on the left. No native speaker has checked the translations yet, so if something sounds wrong in your language, it probably is. Please fix it.

- Prefer the words macOS itself uses for menus such as Hide, Quit or Minimize.
- Keep placeholders such as `%@` and `%d` in the same order.
- To add a language, copy `en.lproj`, translate it, and add a case to `Language` in `Sources/Sheer/L10n.swift`.

`./scripts/check_strings.py` finds missing texts and broken placeholders.

## What fits

Sheer shows a film and gets out of the way. A change fits if it makes the picture, the sound or the timing better, or if it removes something. New buttons need a good reason: most features belong in a menu and on a key.

Keep the engine free of interface code, and explain in a comment why, not what.
