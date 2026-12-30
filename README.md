# PresentRecorder

A small macOS app that records the screen with your camera in a corner, so a presentation video needs no editing afterwards. The interface is in Thai.

![PresentRecorder window](docs/window.png)

*The real window, captured with no camera or screen connected, so the preview area is black.*

- Pick the display, camera, microphone, and the position, size and shape of the camera overlay
- Global shortcuts to start or stop recording and to hide your face
- **Stack:** Swift, AppKit, ScreenCaptureKit, AVFoundation

## Build (macOS 15 or later, Xcode command line tools)

```bash
./build.sh
```

`PresentRecorder --selftest out.mp4` checks the video pipeline with generated frames and sound, without a camera:

![Frame from the self-test](docs/selftest.png)

Personal project, 2026. Built solo by Komet Maleewan with AI coding tools (Claude Code and others).
