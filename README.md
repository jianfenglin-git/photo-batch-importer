# Photo Batch Importer

Native macOS app for importing photos from SD/CF cards, iPhones, iPads, USB
cameras and folders with EXIF-driven naming rules. Pure SwiftUI + Foundation — no WebView, no bundled exiftool, no Node, 
small and fast.

## Download

Photo Batch Importer is available on the
[Mac App Store](https://apps.apple.com/us/app/photo-batch-importer/id6776498495).

This repository is the app's source code. You're welcome to read it, build it
and run it on your own Mac (see [Build](#build)); the App Store version is the
only official release.

## Features

- Auto-detect inserted/ejected removable volumes (`NSWorkspace` notifications).
- Import from a folder on this Mac or a drive — e.g. 1:1 copies of cards made
  on a trip — exactly like a card (subfolders included). The destination and
  backup folders are never scanned, and nothing is deleted from the folder.
- Import straight from a connected iPhone, iPad or USB camera (PTP), the way
  Image Capture does — via `ImageCaptureCore`, with the same naming rules,
  dated folders, collision handling, verify and backup as a card. Live Photos
  come across as the photo plus its video, named after the photo:
  `IMG_000123.HEIC` + `IMG_000123_live.MOV`. Edits come along as the `.AAE`
  file under the photo's exact name (`IMG_000123.AAE`), on a card too.
  Nothing is ever deleted from the device.
- EXIF photo properties via macOS `ImageIO` — JPEG, TIFF, PNG, HEIC, CR2/CR3, 
  NEF, ARW, DNG, RAF, and everything else the system supports natively.
- Persistent monotonic sequence counter across runs.
- Template-driven naming with properties for date, time, camera, lens, exposure,
  file name, sequence counter, card or device name.
- Sort-able, multi-select photo table (Cmd/Shift-click for modifier select),
  live "Destination file name" preview column.
- Option to verify every copied file against the source and confirm no data
  loss, with a choice of digest: **SHA-256 (safer)** or **xxHash64 (faster)** —
  xxHash64 computes roughly 2.7× faster, which saves ~18 s verifying a full
  64 GB card. Either way the copy's byte count is checked against the source, so
  a card pulled mid-copy is caught rather than silently verified as good.
- JPG+RAW dual-format pair detection to use same sequence number for matching pairs.
- Collision policies: skip-if-identical, rename, overwrite, skip-all.
- Post-import deletion with confirmation to free up card space.
- One-click eject (manual or automatic after import).
- Free-space check before copying.
- Settings saved to iCloud and sync-ed across devices, with a warning under the
  naming template when iCloud is unreachable and the template uses `{seq}` —
  offline, the counter can't sync, so importing from two Macs could collide.

## Privacy

Three things go to the user's private iCloud (via NSUbiquitousKeyValueStore):
  
  1. Saved presets (PresetStore, key presets)
  The full list of named naming-rule presets — each preset's name and its template rules (file-type + template string).

  2. Sequence counter (SequenceStore, key sequence.lastSeq)
  The monotonic {seq} watermark — a single integer — so the counter keeps climbing across your devices.

  3. Import options (SyncedOptions, key options.v1)
  Five settings: collisionPolicy, verify, hashAlgorithm, deleteAfter, autoEject.

  What is NOT synced — stays device-local in UserDefaults (LocalFormState, key formState.v1):
  - activePresetID (which preset is currently selected)
  - rules (the in-progress template rules in the editor)
  - destination — the destination folder path (a security-scoped path wouldn't resolve on another Mac)
  - The card-access paths from CardAccessStore (also local)
  - Window size/position
  
  No photos, no file contents, no metadata ever sent to the cloud — only these small settings saved in the user's private iCloud.


## Build

Requires macOS 14+ and Xcode (the macOS 27 Command Line Tools alone lack
SwiftUI's macro plugin; the script uses Xcode's toolchain automatically):

```sh
./Scripts/build_app.sh            # produces build/Photo Batch Importer.app
./Scripts/build_app.sh --debug    # faster iteration build
```

The build script:

1. `swift build -c release` via Swift Package Manager
2. Wraps the resulting Mach-O into `build/Photo Batch Importer.app` with proper
   `Contents/MacOS/`, `Contents/Resources/`, and `Contents/Info.plist`.

## Run

```sh
open "build/Photo Batch Importer.app"
```

The app is unsigned — macOS Gatekeeper will complain on first launch. Either
right-click → Open, or:

```sh
xattr -rd com.apple.quarantine "build/Photo Batch Importer.app"
```

## Project layout

```
Package.swift                       Swift Package manifest
Sources/PhotoImporter/
  PhotoImporterApp.swift            @main — SwiftUI.App entry
  Models/
    Domain.swift                    Volume, PhotoFile, Preset, …
    Template.swift                  Naming DSL parser + evaluator
  Services/
    VolumeWatcher.swift             NSWorkspace-driven volume list
    CameraDevices.swift             iPhone/camera discovery + streaming (ImageCaptureCore)
    ImportSource.swift              Card vs. device byte sources for the engine
    PhotoScanner.swift              ImageIO EXIF extraction
    ImportEngine.swift              Plan + execute + verify
    XXHash64.swift                  Streaming XXH64 (non-cryptographic)
    Deletion.swift                  Post-import unlink
    Eject.swift                     NSWorkspace.unmountAndEjectDevice
    Preflight.swift                 Free-space check
    SequenceStore.swift             Persistent {seq} counter
    PresetStore.swift               Named config persistence
    CloudKVStore.swift              iCloud KV sync + reachability
    CardAccessStore.swift           Security-scoped card bookmarks
    FolderRef.swift                 Bookmark-backed folder reference
    Sandbox.swift                   Sandbox helpers
  Views/
    AppViewModel.swift              Single owner of UI state
    ContentView.swift               Root layout + section views
    PhotoTableSection.swift         SwiftUI Table with selection/sort
    Sheets.swift                    Confirm/preflight/preset sheets
    CursorTextEditor.swift          NSTextView wrapper for chip insertion
    FlowLayout.swift                Chip wrapping layout
    TokenCatalog.swift              Chip + all-tokens data
Resources/
  Info.plist                        Embedded in binary + copied to bundle
  AppIcon.icns
  PhotoImporter.icon                Icon Composer source (rounded macOS shape)
Scripts/
  build_app.sh                      Build + bundle into .app (local dev)
Tests/PhotoImporterTests/           swift test (83 tests + 3 opt-in hardware tests)
```

## Persistent state

- `~/Library/Application Support/PhotoImporter/presets.json`
- `~/Library/Application Support/PhotoImporter/sequence.json`

Both are atomic-written (tmp + rename) JSON. Safe to inspect, back up, or
delete to reset.

## Tests

Tests are written with `swift-testing` (`import Testing`). Run them with
Xcode's toolchain — the macOS 27 Command Line Tools lack SwiftUI's macro
plugin, so the app target doesn't compile with them:

    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

(The build scripts pick Xcode's toolchain automatically.)

Test coverage: template parsing + evaluation (including the `/` sanitization
regression), import plan (including dual-format JPG+RAW pair detection),
sequence and preset store persistence, an ImageIO regression against the
original test fixtures, and device import without hardware (catalog mapping,
Live Photo companions, streaming from a non-file source, short reads).

With an unlocked iPhone (or PTP camera) connected, two more tests import a
sample from it through the real code path and compare every file
byte-for-byte with ImageCaptureCore's own download. They only read from the
device:

    PI_DEVICE_TEST=1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
        swift test --filter DeviceHardware
