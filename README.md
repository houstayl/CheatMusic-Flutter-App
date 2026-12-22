# CheatMusic Flutter App

A Flutter sheet music reader, annotator, practice companion, and scrolling-score video exporter for `.cmusic` and `.pdf` scores.

- **Patreon**: [Support CheatMusic on Patreon](https://patreon.com/CheatMusic?utm_medium=unknown&utm_source=join_link&utm_campaign=creatorshare_creator&utm_content=copyLink)
- **Custom Sheet Music Conversion**: [Request a Custom Conversion](https://cheatmusic.org/products/custom-conversion)

---

## Features

### Library & Score Navigation
- **Offline Folder Browsing**: Select root folders containing `.cmusic` and `.pdf` files with instant recursive search, **Recent**, **Favorites**, and format filters.
- **Natural Alphabetical Sorting**: Orders numbered files naturally (`1, 2, 3, 10, 100, 101` instead of `1, 10, 100, 101, 2`).
- **Clean Filename List**: Displays full file and folder names without preview-image clutter or ellipsis truncation.
- **Quick Score Switcher**: Tap the score title in the `.cmusic` or `.pdf` reader to jump directly to adjacent scores in the same folder or list without returning to the library.

### `.cmusic` Reader & Lossless Editor
- **Pre-Baked GPU Color Rendering**: High-FPS scrolling and pinch-to-zoom with customizable A–G note & accidental color schemes (Default CheatMusic palette or custom HSV color picker) plus instant black-and-white toggle.
- **Reading Modes**:
  - **Vertical Scroll**, **Paged / Two-Page Landscape Spread** (tablets), **Auto-Fit** (barline margin trimming), and **Stave-Snap** (grand-staff vertical framing).
  - **Horizontal Scroll**: Splits pages by staves and appends them into one continuous horizontal strip with adjustable **Stave Top & Bottom Padding** (`0%–100%`) so high and low ledger-line notes are never cut off.
- **On-Device Annotation Editing**:
  - **Edit Mode**: Tap any note or accidental to change letter (`A–G`), accidental, nudge borders (`±1 px`), reposition center, delete, and undo/redo.
  - **Add Mode**: Draw new note or accidental boxes with a finger-offset magnifier loupe.
  - **Lossless Save**: Atomically updates only `annotations.json` inside the `.cmusic` archive.

### Hands-Free & Audio Practice Tools
- **Practice Sections & Auto-Looping (Horizontal Scroll)**:
  - Loop **Current Page**, **Current Stave**, or **Custom** start/end sections picked directly on the sheet music.
  - Save, rename, and delete custom sections per score so you can return to them anytime.
  - Automatically wraps back to the beginning of the section when you reach the end (both during manual scrolling and Mic/Audio auto-scroll).
- **Live Microphone Music Following (Android)**:
  - Captures real-time PCM audio via native Android `AudioRecord`, converts live audio to discrete exact-MIDI pitches using iterative harmonic cancellation, and derives score note octaves from note letter, stafflines, and clef.
  - Uses rhythm-free sequence-history alignment designed for both single-hand and two-hand piano playing (rolled-chord merging, sustained-note separation, and acoustic-beating hysteresis).
  - Includes **Stuck-Cursor Recovery** (automatically catches up when you skip ahead or back) with an optional **Limit Stuck Recovery to Screen** checkbox, an unobtrusive hairline playhead, and optional unfilled **Box Played Notes** outlines for evaluating accuracy.
- **Offline Voice Control**: Hands-free `"next"` / `"back"` navigation powered by offline Vosk speech recognition with utterance-level deduplication.

### Audio File Sync & Scrolling-Score Video Export (Android)
- **Audio-Synced Auto-Scroll**: Pick any audio file (`.mp3`, `.wav`, `.m4a`, `.aac`, `.ogg`, `.flac`), decode natively via `MediaExtractor` + `MediaCodec`, align notes to the `.cmusic` score in a background isolate, and play/pause/scrub with smooth continuous horizontal scrolling.
- **Convert to Scrolling-Score Video (`.mp4`)**: Render a hardware-encoded 30 FPS H.264 + stereo AAC scrolling-score video (`720p HD` or `1080p Full HD`, full score or active practice section, optional playhead line and played-note outlines) saved directly to `Movies/CheatMusic/` in the device Gallery with one-tap Open and Share.

---

## Project Structure

```text
lib/
├── main.dart
├── models/
│   ├── cmusic_models.dart              # .cmusic archive/page/note/clef/barline models
│   ├── color_schemes.dart              # Default CheatMusic & custom A–G color palettes
│   └── practice_section.dart           # Page, stave, and saveable custom loop sections
├── rendering/
│   ├── barline_framing.dart            # Horizontal barline margin auto-fitting
│   ├── sheet_painter.dart              # Directional note/accidental GPU page baking
│   ├── stave_focus_framing.dart        # Vertical grand-staff Stave-Snap framing
│   └── stave_strip_framing.dart        # Horizontal stave slicing, padding & MIDI octave timeline
├── screens/
│   ├── library_screen.dart             # Offline library browser, search, filters & community links
│   ├── cmusic_reader_screen.dart       # .cmusic reader, editor, practice loop, mic & audio/video HUD
│   └── pdf_reader_screen.dart          # PDF reader with quick score switching
├── services/
│   ├── audio_sync_service.dart         # Audio-to-score aligner, playback sync & video export bridge
│   ├── cmusic_archive_service.dart     # Lossless .cmusic ZIP read/write
│   ├── external_link_service.dart      # Native external URL launcher & CheatMusic links UI
│   ├── library_service.dart            # Directory scanning & natural sorting
│   ├── music_follow_service.dart       # Exact-MIDI pitch detector & rhythm-free score follower
│   ├── settings_service.dart           # SharedPreferences persistence (settings & saved sections)
│   ├── undo_manager.dart               # Page snapshot undo/redo stack
│   └── voice_command_service.dart      # Offline Vosk voice command service
└── widgets/
    ├── add_mode_bar.dart               # Add-mode note/accidental toolbar
    ├── display_settings_sheet.dart     # Display modes, padding, recovery & color scheme settings
    ├── edit_inspector.dart             # Note/accidental edit inspector
    ├── horizontal_stave_strip_viewport.dart # 120 FPS horizontal strip canvas, loops & overlays
    ├── practice_section_sheet.dart     # Practice section presets & saved custom loops UI
    ├── score_switcher_sheet.dart       # Quick adjacent-score switcher sheet
    └── video_export_dialog.dart        # MP4 scrolling-score export modal

android/app/src/main/kotlin/com/cheatmusic/cheatmusic_reader/
├── MainActivity.kt                     # Platform channels (mic PCM, links, audio sync, export)
├── AudioScoreEngine.kt                 # Native audio decoder, MediaPlayer & video open/share
└── ScrollingVideoExporter.kt           # Native H.264 + AAC MediaCodec/MediaMuxer MP4 exporter
```

---

## Development

### Prerequisites
- Flutter SDK (`3.50+` / Dart `3.14+`)
- Android SDK (for building Android APKs and native Kotlin audio/video features)

### Run Tests & Analysis
```bash
flutter pub get
flutter analyze
flutter test
```

### Build Android Release APK
```bash
flutter build apk --release
```
The release APK is written to `build/app/outputs/flutter-apk/app-release.apk`.
