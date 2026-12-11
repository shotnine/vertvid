# Vertical Video Editor

A small, free, open-source video joiner and editor for iPhone. It was made for vertical iPhone screen recordings and phone videos.

- **Timeline editing like iMovie**: a filmstrip timeline with a playhead in the middle. Drag to scrub, pinch to zoom, tap a clip to select it, drag its yellow edges to trim.
- **Split** a clip at the playhead, **duplicate**, **delete**, and **reorder** clips.
- **Speed** (0.25× to 4×, sound keeps its pitch), **volume**, and **mute** for each clip.
- **Turn off audio**: one switch removes all sound from the export.
- **Choose the shape or exact size**: *Original* keeps the first clip's exact shape and size, so a 1179×2556 screen recording stays 1179×2556. Ratios are 9:16, 16:9, 1:1, 4:5, 3:4, 4:3 and 21:9. You can also type any exact pixel size, or pick one from the quick list, which includes the **App Store app preview sizes**: 886×1920, 1920×886, 1080×1920, 1920×1080, 1200×1600 and 1600×1200.
- **App Store previews**: picking an App Store size switches to H.264 and 30 fps and adds a silent sound track if needed. Export shows a checklist that includes the 15–30 second length.
- **Position each clip**: Auto picks the best fit and centres the clip. You can also choose Fit (bars, in a colour you choose) or Fill (crop). Drag and pinch the selected clip right in the preview; it snaps to the centre and to the edges. There's also a 3×3 snap pad, zoom and position sliders, rotate and flip.
- **Undo and redo** for every change.
- **Export** in HEVC or H.264 MP4, at the source size, 720p, 1080p, 1440p or 4K, then save to Photos or share.
- Add clips from Photos or Files.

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
