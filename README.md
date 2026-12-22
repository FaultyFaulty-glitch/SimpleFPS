# SimpleFPS

[![Build SimpleFPS](https://github.com/FaultyFaulty-glitch/SimpleFPS/actions/workflows/build.yml/badge.svg)](https://github.com/FaultyFaulty-glitch/SimpleFPS/actions/workflows/build.yml)
![Platform](https://img.shields.io/badge/iOS%20%2F%20iPadOS-15%2B-black?logo=apple)
![Architecture](https://img.shields.io/badge/arch-arm64-2774e8)

A draggable frame counter for iPhone and iPad apps running in LiveContainer.
SimpleFPS works on its own or alongside [ForceProMotion](https://github.com/FaultyFaulty-glitch/ForceProMotion).
It leaves the app's frame-rate preferences alone.

## Install

1. Open [Build SimpleFPS](https://github.com/FaultyFaulty-glitch/SimpleFPS/actions/workflows/build.yml) while signed in to GitHub. Select a successful run and download **SimpleFPS** under **Artifacts**.
2. Extract the ZIP. In LiveContainer, open **Tweaks**, create a folder, and import `SimpleFPS.dylib` into it.
3. Long-press the app, open **Settings → Tweak Folder** and select that folder. Fully close the app and relaunch it.
4. To compare with ForceProMotion, use a second folder containing both dylibs. Keep the same scene, graphics settings and overlay size for both tests.

Remove SimpleFPS from the selected folder or clear the folder selection and relaunch to disable it. Load a single copy at a time.

## Controls

| Gesture on the panel | Action |
| --- | --- |
| Drag | Move within the safe area |
| Tap | Toggle compact and detailed views |
| Hold for half a second | Cycle through small, medium and large |

SimpleFPS remembers your preferences in the host's user defaults. The panel has fixed translucency. Only touches inside the panel go to it. The readout updates four times a second, with no frame graph or console logging.

## Reading the numbers

| Label | What it measures |
| --- | --- |
| **Metal · FPS** | Frame presentations observed through `CAMetalLayer.nextDrawable`, including MetalKit views that use that path. Dropped drawables have no positive presentation time and are skipped. |
| **GL ES · FPS** | Successful `presentRenderbuffer:` calls on legacy OpenGL ES. This is a submission rate, which can exceed the visible rate. |
| **UI link · Hz** | SimpleFPS's own main-thread display callbacks. This appears as a fallback when no supported surface is detected. It cannot tell you the game's FPS or the panel's physical refresh rate. |

For example, **60 Metal FPS and 120 UI link Hz** means the observed surface presented 60 frames a second while the overlay received about 120 callbacks. Use the Metal number for a rendering comparison. A presentation may repeat the same content.

FPS uses a rolling window of about one second. Green means at least 55 FPS, yellow means 30 to under 55, and red means below 30. Teal marks a UI link or a pending reading. An idle renderer shows zero after one second. The expanded view adds:

- **Frame time** in milliseconds, averaged over the FPS window. In fallback mode this is the interval between UI callbacks.
- **1% low** as 1,000 divided by the average duration in milliseconds of the slowest 1% of intervals over the last ten seconds. It needs 100 intervals. Gaps over one second restart the history.
- **Memory** as the current process's physical footprint, including the host and tweaks.
- **Thermal** as the system's nominal, fair, serious or critical state.
- **UI link** for comparison. The extra display link stops in compact mode once a supported renderer is detected. While active it can influence refresh scheduling.

## Limitations

This is an initial build for on-device testing. Multiple surfaces are tracked separately, up to eight at a time. The largest active Metal surface wins by pixel area. It may be a video or secondary view. OpenGL ES streams are tracked per context. Rendering in another process, custom presentation paths, UIKit-only apps and some web content may only show UI link Hz. SimpleFPS observes the foreground app window and does not provide a system-wide overlay.

## Build

With Xcode and the iPhoneOS SDK on macOS, run `./build.sh`. The output is `SimpleFPS.dylib`. To test timing without an iOS device:

```sh
cc -std=c11 -Wall -Wextra -Werror tests/stats.c -lm -o /tmp/simplefps-stats
/tmp/simplefps-stats
```
