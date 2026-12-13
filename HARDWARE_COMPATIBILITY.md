# Hardware compatibility

**No physical Windows gaming PC, USB-C iPad or capture card was available in this implementation environment. No capture card is recommended as verified.**

| Target | Required baseline | Current evidence |
| --- | --- | --- |
| Windows | Windows 11 x64; OBS-compatible graphics/audio capture; sufficient recording storage | Protocol and file-processing source/tests only; native target build and gameplay capture pending |
| iPad | USB-C iPad supporting external capture APIs; iPadOS 17+ for current engine source | Native AVFoundation implementation source; no Xcode compilation or physical validation on this host |
| A16 base iPad | Treat USB-C connection as USB 2.0; compatible UVC video plus an actual usable USB/HDMI audio route | Required target for testing; no performance or 1080p60 promise |
| Capture cards | Formats advertised to AVFoundation at actual USB connection speed; usable audio input independently verified | No model hardcoded; compatibility depends on device/firmware/cable/hub/route |

HDMI input and passthrough specifications are not USB capture capabilities. A card advertising 4K passthrough may supply only 1080p30, MJPEG, or another format over the iPad's connection. Negotiate from actual capture formats and validate the complete decode/encode/storage path. Higher resolutions remain unavailable unless established reliable by physical tests.

Minimum successful target acceptance is reliable 1920×1080 gameplay with HDMI audio. Aim for 60 FPS when the actual configuration sustains it; select a supported lower frame rate when necessary and show it clearly. Development can explicitly select an internal camera; it must be visibly labelled as a test source and never selected as a fallback after an external source disappears.

Windows individual application audio, game capture permissions and GPU encoder availability vary by OS, driver, game and hardware. Test game, microphone and voice-chat tracks for duplication, routing and media-player default mix. No assumption is made that iPadOS can record another app's Discord or FaceTime audio, or run multiple independent audio inputs.

Use [the physical verification checklist](docs/HARDWARE_VALIDATION.md). Record device model, OS build, card/firmware, cables/hub/power, negotiated format, audio route, codec, target frame rate, dropped-frame counts, resource/thermal measurements and test-media results. Two-hour simultaneous recording/sharing/streaming tests and disconnect/storage/lock tests are release requirements. Simulator and synthetic FFmpeg tests do not satisfy them.
