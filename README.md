# Vertical Video Editor

A small, free, open-source video joiner and editor for iPhone. It was made for vertical iPhone screen recordings and phone videos.

- **Join clips** from Photos or Files, in the order you pick them. Drag to reorder, duplicate, or remove.
- **Trim** each clip, with fine ±0.1 s steps.
- **Turn off audio**: remove all sound from the export, or mute single clips.
- **Choose the shape**: *Original* keeps the first clip's exact shape and size, so a 1179×2556 screen recording stays 1179×2556. You can also pick 9:16, 16:9, 1:1, 4:5, 3:4, 4:3 or 21:9.
- **Frame each clip**: Fit (bars, in a colour you choose) or Fill (crop). Zoom, move the crop left/right/up/down, rotate in 90° steps, flip.
- **Live preview** of the edit before you export.
- **Export** in HEVC or H.264 MP4, at the source size, 720p, 1080p, 1440p or 4K. Frame rate is auto (30 or 60 to match your clips) or set by you. Save to Photos or share.

Everything runs on the phone with AVFoundation. There are no accounts, ads or tracking, and nothing is uploaded.

## Install

Add the AltStore / SideStore source:

```
https://raw.githubusercontent.com/shotnine/vertvid/main/altstore/source.json
```

Or download the IPA from [Releases](https://github.com/shotnine/vertvid/releases) and sideload it.

## Build

Vertical Video Editor is a Swift package built with [xtool](https://github.com/xtool-org/xtool), so it builds on Linux too.

```
./build.sh          # bump version and write xtool/VertVid-<version>.ipa
./build.sh --same   # rebuild without bumping
```

The layout math (orientation, fit/fill, canvas sizes) is in `Sources/VertVidCore` and has no Apple dependencies. To check it on any machine:

```
cd Dev && swift run
```

## Notes

- HDR (HLG / Dolby Vision) clips are converted to SDR, so they match screen recordings and play everywhere.
- Keep the app open while it exports.

## License

MIT
