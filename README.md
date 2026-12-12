# Vertical Video Editor

A small, free, open-source video joiner and editor for iPhone. It was made for vertical iPhone screen recordings and phone videos.

- **Timeline editing like iMovie**: a filmstrip timeline with a playhead in the middle and lanes for text and audio. Drag to scrub, pinch to zoom, tap to select, drag yellow edges to trim, drag text and music bars to move them.
- **Swipe down through the playhead to split** the clip there. Sideways drags always scroll. **Touch and hold, then drag** any clip, layer, text or audio bar to move it (a yellow outline shows where it lands): reorder clips, change lanes, turn clips into layers, or drop on **Delete** or **Cancel**.
- **Auto captions** from the speech in your video, on the phone (iOS 26 and later use Apple's newer speech model, which hears the whole video at once and copes far better with noise, accents and fast speech), with preset positions (top, middle, lower third, bottom), styles, size and words per caption. Every caption is a normal text item you can fix. **Paste the lyrics or script** and the captions use those exact words, timed to when they're sung and broken at your lines (misheard words still line up; lines not in the video are left out). Set the default languages (including a second one for videos that switch, like songs in French and English), style and position in **Settings** on the home screen.
- **Sing**: film yourself singing while a song plays. Use a song from Files, a bought or synced song from your Music library, the sound of any video, or whatever is playing in another app. Pick where the song starts, read the lyrics near the camera, and record with a countdown. The song is lined up with your voice automatically, with sliders for the voice level, song level and timing afterwards. Then the take opens in the editor and is captioned. With headphones the voice is recorded on its own and the song is mixed in. Apple Music subscription songs and songs from other apps can't be copied into the video; only the mic can pick them up from the speaker.
- **Translated captions** (iOS 18 and later): add a second, smaller line in another language under the captions, translated on the phone. In a song that mixes two languages, each line can show the other one.
- **Video layers**: put clips on layers above the main video for picture-in-picture (corner presets), split screen (top/bottom/left/right) or cutaways, with opacity, position, trim, speed, volume and looks. Move clips between layers and the main video.
- **Multiple text and audio lanes**: drag a selected bar up or down to change its lane.
- Split, duplicate, delete and reorder clips. **Speed** (0.25× to 4×, sound keeps its pitch), **volume** and **mute** for each clip.
- **Transitions** at every cut: dissolve, fade through black or white, slide, push, wipe (four directions each), zoom and circle, with adjustable length. Sound crossfades too.
- **Text like Instagram**: 14 fonts; any colour; box, translucent box, outline, shadow and neon glow styles; alignment and size. Drag, pinch and rotate it on the video (it snaps to the centre and upright), and animate it in and out with fade, pop, rise, drop, slide or zoom. Each text has its own timing on the timeline. **Text Like Last** adds a new text at the playhead with the same look, position, size, animations and length as the text you worked on last (or **Add Like This** from a selected text), handy for lyrics line by line.
- **Music and voiceover**: add songs from Files, use the soundtrack of any video, or record a voiceover at the playhead. Each has volume, fade in/out, loop and start offset. Turn the clips' original sound off and keep the music.
- **Looks**: filters (Vivid, Warm, Cool, Mono, Noir, Fade, Chrome, Instant, Process, Tonal, Transfer, Sepia, Dramatic) with strength, plus brightness, contrast, saturation, warmth and vignette, and the **Ken Burns** zoom/pan effect.
- **Shape and size**: *Original* keeps the first clip's exact shape and size, so a 1179×2556 screen recording stays 1179×2556. There are also ratios (9:16, 16:9, 1:1, 4:5, 3:4, 4:3, 21:9), any exact pixel size, and a quick list with the **App Store app preview sizes**: 886×1920, 1920×886, 1080×1920, 1920×1080, 1200×1600 and 1600×1200. App Store sizes switch to H.264 and 30 fps and add a sound track, and export shows a checklist that includes the 15–30 s length.
- **Position each clip**: Auto picks the best fit and centres the clip. You can also choose Fit (bars in any colour) or Fill (crop), drag, pinch and twist the clip on the preview (twist turns it a quarter turn at a time; turning the first clip with Original shape turns a horizontal video vertical) with snapping, or use a 3×3 snap pad, zoom and position sliders, rotate and flip.
- **Save to Photos automatically** when an export finishes (switch it on or off any time, even while exporting).
- **Projects**: a home screen with all your projects (thumbnail, length, last edited). Rename, duplicate or delete them. Everything autosaves, and each project reopens where you left off, with the same playhead, zoom and export settings.
- **Undo and redo** for every change.
- **Export** in HEVC or H.264 MP4, at the source size, 720p, 1080p, 1440p, 4K or an exact size, then save to Photos or share.

A custom Core Image compositor draws every frame, so the preview matches the export exactly.

Everything runs on the phone with AVFoundation. There are no accounts, ads or tracking, and nothing is uploaded.

## Install

Add the AltStore / SideStore source (the shotnine source, with all of shotnine's apps):

```
https://raw.githubusercontent.com/shotnine/altstore/main/source.json
```

For this app on its own: `https://raw.githubusercontent.com/shotnine/vertvid/main/altstore/source.json`.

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
