<p align="center">
  <img src="design/icon/AppIcon-256.png" width="128" height="128" alt="Clover Patch app icon: a four-leaf clover with a dewdrop">
</p>

<h1 align="center">Clover Patch</h1>

<p align="center">
  A living clover patch for your Mac desktop.<br>
  <a href="https://cloverpatch.garden"><b>cloverpatch.garden</b></a> ·
  <a href="https://github.com/zyang310/cloverpatch/releases/latest">Download for macOS 14+</a>
</p>

<p align="center">
  <img src="screenshots/website.jpg" alt="The Clover Patch website: a clover meadow behind a Mac-style menu bar, with Notes, Finder and Terminal windows spelling the name">
</p>

A live wallpaper for macOS: a clover patch seen from above, drawn behind your desktop icons.
Move the cursor over the desktop and the clovers part, flatten and spring back; windows press
the grass beneath them and land with a little gust when you let go of them; swipe through a
flower to shake off its petals; click a clover to make it flower. One four-leaf clover is hiding
somewhere near the middle.

The look comes from the design canvas (`design/patch.dc.html`): its own drawing code is run at
build time to bake each style's clovers, flowers and ground into images, and the app draws them
with Metal.

| Botanical real | Illustrated | Paper sticker |
|---|---|---|
| ![Botanical real style: shaded clovers with daisies and pink blossoms](screenshots/style-botanical-real.jpg) | ![Illustrated style: flat painted clovers](screenshots/style-illustrated.jpg) | ![Paper sticker style: pale clovers with white sticker outlines](screenshots/style-paper-sticker.jpg) |

Each style also comes in three lights: Morning, Golden hour and Dusk.

## Build and run

Needs macOS 14 or later and Swift 5.9+ (the Command Line Tools are enough).

```bash
scripts/build-app.sh
```

```bash
open "build/Clover Patch.app"
```

The app lives in the menu bar (a small clover). From there: style, light, blossoms, density, clover size,
breeze, trail, wave, reach, haze, film grain, pause, and quit.

## Changing the artwork

Edit the design, copy it to `design/patch.dc.html`, then re-bake and rebuild:

```bash
scripts/build-app.sh --bake
```

`swift run Bake "Botanical real"` re-bakes a single style. The baked files are in
`Resources/styles/<style>/` (`atlas.png`, `ground.jpg`, `meta.json`).

## Signing and notarizing

`scripts/build-app.sh` builds a universal app (Apple Silicon and Intel). It signs it with the
first "Developer ID Application" certificate in your keychain, using the hardened runtime and a
secure timestamp. If there is no such certificate, it signs ad-hoc instead, and the app runs on
this Mac only.

To make a build that other Macs will open without warnings:

1. Save your notary credentials in the keychain once. Use an app-specific password from
   account.apple.com:

   ```bash
   xcrun notarytool store-credentials cloverpatch --apple-id <your Apple ID> --team-id <TEAMID>
   ```

2. Build, notarize and staple:

   ```bash
   scripts/notarize.sh
   ```

   This produces `build/Clover Patch.app` and `build/Clover-Patch-<version>.dmg`, both stapled.
   Hand out the DMG. Set the version with `VERSION=0.2 BUILD=2 scripts/notarize.sh`.

## Checking the look without a desktop

```bash
.build/release/CloverPatch --snapshot out.png --sweep
```

renders one frame (with two pretend windows and a cursor sweep) to a PNG. Options:
`--size 1512x982`, `--scale 2`, `--style "Paper sticker"`, `--light Morning`, `--seconds 2`.
`--saved` uses your saved settings, `--land` makes the windows land as if just dropped, and
`--release` lays a screen-sized window over everything and then takes it away (`--seconds` then
counts from its leaving). `--idle-report` prints how much is still moving, second by second.
Set `CLOVER_DEBUG=1` when running the app binary to print frame rate and activity every 5 seconds.

## How it stays light

- Runs at 30 fps when nothing is happening and 60 fps only while something moves.
- Stops drawing entirely when the desktop is hidden (windows covering it, screen asleep, locked).
- Grass flattened under a window that has stopped moving is held in place rather than simulated.
- Only other windows' positions are read (no titles or contents), which needs no permission.

## Layout

| Path | What it is |
|---|---|
| `Sources/CloverPatch/Patch.swift` | The patch: layout, springs, cursor, windows, petals and dust |
| `Sources/CloverPatch/Renderer.swift` | Metal drawing, one renderer per screen |
| `Sources/CloverPatch/Shaders.swift` | Sprite, ground and light shaders |
| `Sources/CloverPatch/Desktop.swift` | Wallpaper windows, window tracking, cursor |
| `Sources/CloverPatch/main.swift` | Menu bar app, settings menu, snapshot mode |
| `Sources/Bake/` + `tools/bake.js` | Build-time artwork baking from the design |
| `design/` | The design canvas source the artwork comes from |
| `design/icon/` | The app icon: the generated original and the 1024px master on the macOS grid; `Resources/AppIcon.icns` is built from it |
| `screenshots/` | The pictures in this README: the website, and close-ups rendered with `--snapshot` |
| `docs/` | The website, served by GitHub Pages: one self-contained `index.html` running the same patch in a canvas |
