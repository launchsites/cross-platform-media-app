# Optional on-device Discord voice trial

Studio runs a personal bot inside the iPad or Windows app. The phone handles the call. No local service, pairing or shared developer token is required. The iPad must keep Studio in the foreground.

## Use

Open Settings → Discord voices. Create a dedicated personal application in Discord if needed. Use the owner account that will be in the call. Enter its bot token once in Studio. The token is kept in the iPad Keychain or protected with Windows DPAPI. Keep it private. Add the bot to exactly one private server with View Channel, Connect and Send Messages. Join an ordinary voice channel from the owner account.

Agree to recording with everyone first. Enable **Include Discord voices** before starting a game recording. The bot posts a notice, joins muted and follows the call occupied by its owner. Stop the game recording to save the voices. Settings also has a voice-only recording action. Membership changes, loss of the gateway and backgrounding Studio on iPad stop voice capture. Game capture is independent. Other bots, unknown participants and calls with more than four people are rejected.

Files → On My iPad → Studio → Discord Voice contains one WAV per speaker and a level-balanced mix. The files are separate from the game video. On Windows the folder is Documents → Studio → Discord Voice. For gameplay, folders include the recording ID. Start the WAV at the beginning of the full recording, before editing out any gaps. The game clock includes the time it takes to join, with silence for missing audio. The receiver uses local playout time, so Discord transport delay remains. Voice-only mode starts its own timeline. Allow about 346 MB per hour per active speaker plus another 346 MB per hour for the mix. The WAV format has a per-file limit near 12 hours. There is no ten-minute timer. No Telegram sharing or audio muxing is performed by the trial.

## Build

Use the workspace Flutter version, Xcode, CMake, Rust 1.95.0 and rustup target aarch64-apple-ios-sim or aarch64-apple-ios. Resolve Flutter packages first. Run `scripts/build-voice-ipados.sh simulator <UDID>` or `scripts/build-voice-ipados.sh device` with your signing team configured for device builds. The opt-in Xcode Debug settings link the Rust static library and expose the controls. The default build remains unchanged.

The optional Cargo probe feature and test/native_voice_probe.dart are for synthetic simulator verification only. Build without that feature for a live test. The receiver uses Songbird’s voice protocol and Opus decoder with DAVE support. Live authentication, real voice packets, interoperability and physical recording performance still need testing.

## Windows x64

For Windows distribution, add `-DiscordVoice` to scripts/build-windows.ps1 with Rust 1.95.0 via rustup, x64 MSVC tools and CMake installed. The script builds the locked Rust cdylib and stages studio_voice.dll beside studio_app.exe. Studio checks for the native entry points and hides voice controls in builds without the DLL. For a synthetic QA run only, build the DLL with `--features probe`, compile apps/studio/test/voice_file_probe.dart to an executable and place it next to the probe DLL. Never distribute the probe build.
