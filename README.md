# Screencast

A lightweight native macOS screen recorder for polished product demos, built with SwiftUI, ScreenCaptureKit and Core Image. It has no dependencies and the app is about 2.5 MB.

## Build

```bash
./build.sh          # → build/Screencast.app
./build.sh --run    # build and launch
```

Requires macOS 15.4+ on Apple Silicon and the Xcode Command Line Tools.

## Workflow

1. **Pick a source** from the sidebar: a display, or a single window (recorded on its own with true transparent corners). The stage shows a live preview.
2. **Size the window for your video** (optional, needs Accessibility permission). Choose YouTube 1080p, 1440p or 4K, Shorts (9:16) or Square. Each button sizes the window so it fills that video frame with room for the background around it, using your screen's pixel density so the capture has enough detail. The editor then opens set to that format. Custom sizes are also available.
3. **Record.** After an optional countdown, a floating HUD shows the timer (against an optional target length). ⌥⌘S (or the HUD's Stop button) stops. The HUD, countdown and the app's own windows are never captured.
   - **Play audio** (Recording card): pick a track (MP3, M4A, WAV, AIFF…) and it starts playing the instant capture starts, so you can time your actions to it; audio 0:00 lines up with video 0:00. It is only played, never recorded.
   - **Keyboard** (optional, needs Accessibility permission): logs shortcuts (⌘ or ⌃ combinations, Esc, F-keys) and *when and where* you typed, from the text caret's position. What you type is never saved.
   - **Include popups** (window recordings, on by default): the app's other windows that open in front of the recorded window (dialogs, alerts, menus, popovers, open/save panels) are recorded too, wherever they open on the window's display. The whole display is captured with only that app's windows in it (the rest transparent), and the window's and each popup's position are logged. The editor still lays the video out around the window (it keeps its transparent corners and stays put if you move it), and popups spill out of it onto the background. When one opens beyond the frame, the camera smoothly pulls back until the window and the popup are both in view, then eases back in when it closes (down to 40%; anything further out is cut off). Popups get a soft macOS-style drop shadow, drawn from their own outline so it falls on the window as well as the background (**Popup shadow** under Frame sets its strength; 0 turns it off). Turn it off to record the window strictly on its own.
   - **Hide notifications / Hide desktop icons** (display recordings): notification banners and desktop icons are left out of the capture; Finder windows still appear, including ones opened mid-recording. Window recordings never include them anyway.
   - **Screenshot** (⇧⌘S, next to Record): instantly captures one full-resolution still of the source, with no countdown (cursor hidden; windows keep their transparent corners), saves it to the library and opens it in the editor. Stills get the Background, Frame, 3D pose (Turn/Tilt) and Blur boxes, without the timeline. **Export PNG** (⌘E) saves at the Output resolution (4K by default); **Copy** (⇧⌘C) puts it on the clipboard.
4. **Edit and export** (the editor opens automatically):
   - **Background:** tabs for gradients, the macOS wallpapers on your Mac, or a custom colour or image (with blur). Under Gradients, **+** makes your own two-colour gradient and saves it for every recording (right-click one to edit or delete it). A **Magnolia** gradient (deep wine to Magnolia crimson, from Magnolia's icon) comes saved.
   - **Frame:** aspect ratio, padding, corner radius and shadow (plus **Popup shadow** for recordings that include popups).
   - **Camera:** Auto-zoom and 3D side by side. **3D** starts straight-on and eases in once you start clicking or moving; it turns and tilts the whole scene in perspective: background, shadow, window, cursor and clicks all lie on one plane. With **Motion** above zero the pose is alive: the window turns toward where the action is, leans with fast cursor moves, drifts gently when idle and eases flat while zoomed in (all on a spring, so it never jolts).
   - **Cursor:** size, click ripples and colour, press animation. System cursors (I-beams, hands…) are redrawn crisp at 8 px per point, so they stay sharp when enlarged or zoomed. Motion can be **Arcs** (glides in smooth curves between your clicks and the places the cursor rested for 1 s or more), **Smooth** or **Raw**.
   - **Auto-zoom on clicks** (Camera): zooms in ahead of the action and keeps it centred, gliding to each click as the cursor gets there. It stays in (panning across) unless it can stay zoomed out for a real break. **Popups** (dialogs, sheets, menus) are found in the picture and framed whole and centred while they're open, easing the zoom off for big ones. With keyboard capture, **Follow typing** treats typing like clicks at the text caret, so the camera zooms in on what you type and pans along with it.
   - **Focus points** (manual pan and zoom): press **Mark Focus** (F) in the transport bar and the player shows the whole recording, zoomed out. Play it and click wherever the camera should look: from that moment the camera pans and zooms there (at the Zoom amount) and holds for 3 seconds. Click again later to move on; nearby points glide straight across instead of zooming out in between. Each point is a region in the **Focus** lane: click one to select it, and the player shows the whole recording with that point on it; click or drag there to move the point (Esc when done). Drag the region to retime it, drag its ends to resize, double-click to fine-tune the point on a still. Works with or without Auto-zoom; inside a Focus region your point wins and auto-zoom stays out of the way.
   - **Highlights:** circle something as if painting it on with a brush. press **Mark Highlights** (H) and the player shows the whole recording; drag an oval around anything to circle it at the playhead (a 3-second highlight in the **Highlight** lane, or a redraw of the one already playing there). A highlight added from the lane starts with no oval: nothing shows until you draw one. Press it again (it reads **Done Marking**) or Esc to finish. Click a highlight in the lane to select it and move or resize its oval. It plays as a hand-drawn marker loop: painted on along the stroke at the region's start, wiped off along the same path at its end. It sticks to the content through zoom and 3D. Colour (with opacity) and brush size are in the Highlights box.
   - **Audio:** the track you chose under **Play audio** while recording plays along in the editor, lined up exactly as it was during the recording, and shows as a waveform in an **Audio** lane under the timeline. Movie exports include it (AAC in MP4s, PCM with ProRes), cut to the In/Out range; GIFs have no sound. Switch **Include in export** off to export silently, switch Play audio off to drop it altogether, or **Choose…** a different file.
   - **Keystrokes:** shortcuts appear as keycaps in a pill at the bottom of the video (repeats show as ×2, ×3), drawn after the camera so they never zoom or tilt.
   - **Motion blur:** a virtual camera shutter blurs fast cursor moves and camera pans, zooms and 3D movement; still moments stay sharp.
   - **Timeline:** filmstrip with In/Out trim handles (I / O keys), click markers and a playhead; Space plays. With 3D or auto-zoom on, lanes below the filmstrip hold **No 3D** and **No zoom** regions (add at the playhead from the transport bar, or double-click a lane; click to select, drag to move, drag the ends to resize (they snap to the playhead), Delete or right-click to remove). **Zoom the timeline** by pinching it, with the zoom slider by the timecode, or ⌘= / ⌘- (⌘0 fits the whole recording); zoomed in, it scrolls sideways and follows the playhead as it plays. Inside a region the scene eases straight-on, or the zoom eases out and its clicks are ignored. The **Blur** lane is always there: add a region, then draw boxes over anything private on a still of the recording (drag to add, drag to move, corners to resize). The boxes are blurred beyond reading for that span, sticking to the content through zoom and 3D.
   - **Sharp upscaling** (Output): when the recording is shown larger than it was captured (small windows, and especially zooms), it's enlarged with a sharp cubic filter and lightly sharpened so text stays crisp.
   - **Smooth motion** (Output): many apps redraw at 30 fps while scrolling or animating, so each picture shows twice. This builds a copy of the recording (`smooth.mov`) where every repeated frame between two changes is replaced by an optical-flow in-between frame (VideoToolbox frame-rate conversion). Longer still stretches are left alone.
   - **Export** (⌘E) with the Output settings: H.264, HEVC or ProRes 422 HQ at a constant 60 fps, in 720p, 1080p, 1440p or 4K. The arrow next to Export offers presets that don't change your project: 4K for YouTube (HEVC), Square 1:1, Vertical 9:16, Compact 720p, ProRes master and an animated GIF (25 fps).

## How it works

- Capture runs at 60 fps through ScreenCaptureKit with `showsCursor = false`. Windows are written as HEVC-with-alpha, displays as HEVC.
- Alongside the capture, the app logs the mouse at 120 Hz, every click, and each system cursor image (`input.json`, `cursors/`). In post, the cursor is re-drawn along an exact critically-damped spring path. The spring stiffens just before each click, so the cursor lands on target.
- ScreenCaptureKit occasionally re-fits a window inside the capture for a few frames (slightly smaller, with a transparent margin). The renderer finds the window's true edges in every frame from its alpha and scales it back, so the picture never jumps.
- Everything is non-destructive. Each recording lives in `~/Movies/Screencast/<name>/` with `capture.mov` (`capture.png` for screenshots), `meta.json`, `input.json` and `project.json` (your edit settings).
- `Screencast --selftest <dir>` runs a synthetic recording through the export pipeline and checks the output is 60 fps.
- `Screencast --frame <recording> <seconds> <out.png> [key=value …]` renders one edited frame (or the edited screenshot), optionally overriding settings (e.g. `threeD=true turn=-20`).
- `Screencast --bench <recording> [key=value …]` times every frame at preview size and lists any that miss the 60 fps budget.
- `Screencast --export <recording> <preset> <out> [key=value …]` exports like the editor (`current`, `youtube4K`, `square`, `vertical`, `share`, `prores`, `gif`).
- `Screencast --popups <recording>` finds the popups in a recording (saved as `popups.json`; the editor does this automatically the first time).
- `Screencast --smooth <recording>` builds the Smooth motion copy and reports how many frames were filled in.
- `Screencast --analyze <recording> <dir>` prints cursor and zoom smoothness for a real recording and exports a preview MP4 (the recording isn't modified).

## Permissions

- **Screen & System Audio Recording:** required to capture.
- **Accessibility:** only needed to resize other apps' windows and for keyboard capture (shortcuts, typing position).

## Licence

Screencast is free and released under the [European Union Public Licence v1.2](LICENSE) (EUPL). This means that everyone is free to use Screencast, reproduce it, change it, and make their changes available to others (among other things). Importantly, if Screencast or a derivative of it is distributed, it must also be done under the EUPL licence and the source code must be made freely available.
