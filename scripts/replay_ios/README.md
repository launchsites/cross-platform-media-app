# Optional replay imports on iPad

Use a disposable copy of Studio's **source tree**. Prepare the normal Flutter dependencies first. From that copy's root run

```sh
python3 scripts/prepare_replay_ios.py --ios-copy apps/studio/ios --cache "$HOME/Library/Caches/StudioReplay"
```

The command verifies pinned packages, stages private build files under the copy's iOS directory and appends a build phase to Runner. Build the copy for arm64 with the normal Studio instructions. Keep the generated project and packages out of version control. Start with a fresh copy to remove the option. The bridge is discovered by presence of its framework. No sign-in tokens are needed to build it.

The private build contains [Python 3.14 for iOS](https://github.com/beeware/Python-Apple-support/releases/tag/3.14-b16), [yt-dlp](https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.12) and [certifi](https://pypi.org/project/certifi/2026.11.20/). See the preparation script for checksums. Review all upstream notices and distribution terms before distribution.

Only import recordings you have permission to use. The bridge requests a combined MP4. For YouTube it can also download compatible H.264 MP4 and AAC M4A tracks separately and join them using AVFoundation passthrough. During a failed or interrupted join, the two local input tracks stay available for retry. It has no interactive login, external JavaScript runtime, FFmpeg binary or DRM support. For Twitch VODs, the embedded importer can repackage continuous, single-program MPEG transport streams with progressive H.264 and AAC-LC without encoding. Unsupported codec changes, other split formats, private links, expired recordings and service challenges can require saving an MP4 through the original service. Studio checks the selected file before offering it to the sharing queue. Windows and iPad support file selection even without the optional packages.

The arm64 iOS simulator built and launched Studio. A diagnostic copy exercised Dart, the native bridge and the bundled interpreter with a synthetic local video substituted for network extraction. Separate checks verified URL selection for Twitch VODs, YouTube and Kick VODs. Private QA exercised two long public replay links through the pinned downloader on macOS and the embedded iOS bridge in Simulator. Physical-device replay imports, App Store eligibility and other service formats remain unverified.

To test joining and cancellation locally, use `bash scripts/replay_ios/tests/mux.sh SIMULATOR_UDID` with FFmpeg installed and an arm64 simulator already booted. The fixture checks both encoded stream hashes, frame counts, start times and durations.
