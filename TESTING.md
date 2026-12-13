# Testing and evidence

Tests establish the behavior they exercise. They do not establish physical capture compatibility, sustained gaming performance, successful signing or third-party editor acceptance. Test-only engines/providers remain inside test code.

## Recorded qualification

The complete **0.3.1+4** `scripts/check.sh` run finished **2026-12-03 with exit 0: 525 Dart/widget tests passed, one skipped**. Counts are core 26, database 51, storage 96, media 49, Telegram 32, streaming services 17, Windows 83 and app 171. The skip exercises actual native Windows child-process priority and cannot run on Linux. **31 Python tests passed separately**. Formatting checked 156 Dart files without changes; analysis found no issues; real-media and OBS journal/independent-view fixtures passed. See [the receipt](docs/VERIFICATION_RESULTS.json), [full log](docs/SHARED_CHECK.log) and [implementation status](IMPLEMENTATION_STATUS.md). Native binaries, genuine accounts and physical capture remain unverified.

Account tests use local HTTP/WebSocket peers, a test-only TDLib JSON peer and a separately compiled test-only C ABI fixture. They exercise actual source requests, storage, file bytes and FFI lifetime without contacting real accounts. OAuth browser-host tests validate local callback security; sponsored-content widgets use genuine response-shaped fixtures and viewport/tap assertions. None establishes Telegram delivery, provider acceptance, official-client playback, real registered redirects or physical secure-store behavior.

Host evidence includes an actual two-participant folder/SQLite/FFmpeg workflow: final manifests, missing-footage download/reuse, 60 reconstructed video frames, two separately extracted audio signals (440/880 Hz), and preserved originals. Native-event reliability checks use a clearly test-only engine while keeping real metadata/media/provider code. Package documents retain intermediate runs; the final receipt above is the aggregate source of truth.

Separate [distribution checks](docs/DISTRIBUTION_CHECK.log) passed 49 portable policies, 14 PowerShell AST parses, two embedded C# host compilations, six Bash syntax checks, 13 Python AST checks, seven Apple plist/privacy/settings parses and three Xcode XML parses. Policy commands include `pwsh -NoProfile -File packaging/windows/test-policy.ps1` and `pwsh -NoProfile -File packaging/windows/test-tdlib-policy.ps1`. Syntax/policy/inventory fixtures do not compile Inno/C++, execute a real Windows DLL, build an Apple archive or verify hardware.

## Automated checks

From a locked workspace using Flutter **3.50.1** (revision `ae9b586f34`) and Dart **3.14.0**:

```sh
flutter pub get --enforce-lockfile
flutter analyze --no-pub
cd packages/core && dart test --compiler=source --concurrency=1 test
cd ../database && dart test --compiler=source --concurrency=1 test
cd ../storage && dart test --compiler=source --concurrency=1 test
cd ../media && dart test --compiler=source --concurrency=1 test
cd ../telegram && dart test --compiler=source --concurrency=1 test
cd ../stream_services && dart test --compiler=source --concurrency=1 test
cd ../../engines/windows && dart test --compiler=source --concurrency=1 test
cd ../../apps/studio && flutter test
cd ../..
python3 scripts/verify_media.py
python3 scripts/verify_obs_watchdog.py
```

The preferred complete check is `bash scripts/check.sh` from the repository root. It enforces `scripts/toolchain.json` and `pubspec.lock`, and includes formatting checks. The commands above are sequential shell examples for individual suites; start from the repository root. The media tests need `ffmpeg` and `ffprobe` on the test host. The OBS Lua policy fixture loads a Lua 5.3/5.4 shared library using Python `ctypes` (`liblua5.4-0` on Debian/Ubuntu). An unavailable library exits 77 and fails the complete check; the fixture does not validate OBS's actual LuaJIT runtime. Windows/macOS packaging source checks do not require a separately installed Lua library. SQLite native assets must be resolved for the host. The SQLite packages use `--compiler=source` so their build hooks and native assets are included; a plain kernel test run is not equivalent on this toolchain. Target build helpers are `scripts/build-windows.ps1` and `scripts/build-ipados.sh`; their existence is not evidence that either target build passed.

| Area | Meaningful coverage in source |
| --- | --- |
| Recording state | Prevent duplicate start, require source selection, recover active engine state, reconcile ambiguous failure |
| Workspace time | Workspace timezone grouping, midnight continuity, timing uncertainty |
| Metadata SQLite | Initial and upgrade migration, future-schema rejection, persistence, foreign keys, validated segment publication, interrupted-recording recovery, actual-corruption quarantine and strong local-manifest reconstruction |
| Local folder / remote index | Real copy/download, integrity, deduplication, cancellation, unsafe paths, versioned metadata, conflict/gap handling and independent participant IDs |
| Transfer queue | Durable lifecycle/restart, bounded work, retry, cancellation, provider reconciliation, expected-file metadata pinning and corruption-only queue replacement while preserving original bytes |
| OBS control | Local test WebSocket protocol server; authentication, read-only actual source recovery, request correlation and failure/recovery behavior; generation-bound journal replay and conflict/restart tests |
| OBS policy | Host Lua fixture with test-only OBS API doubles exercises duration/size boundary accounting, deferred signal registration, native path journaling, write failure and pending-proof revocation; actual OBS LuaJIT/ABI execution is separate |
| Media processing | Actual FFmpeg validation, stream-copy reconstruction, frame hashes, audio extraction, timing prefix, safe cancellation and preservation of originals |
| App integration | Real SQLite/folder/FFmpeg download import, two parts extending one recording, restart idempotency, corrupt-job isolation, missing-file repair and identity-conflict preservation |
| UI / controller | Widget cases cover navigation, real empty states, recording/share gating and 200% text layouts at 390 and 1024 logical pixels; destination tests prevent pending/history data rebinding; native errors retain useful equipment/storage guidance |
| Windows close policy | Decision/widget tests exercise actual-state callbacks, explicit background consent, stop confirmation, work draining and failure keeping the window open; native SC_CLOSE interception and forced OS shutdown remain target checks |
| Personal Telegram | Schema-checked authorization/provider requests, actual FFI fixture, encrypted-session ownership, bytes/hash checks, generation/cache ordering, flood waits, cancellation, ambiguous delivery, history reconstruction and sponsored visibility/taps |
| Streaming accounts | Official-endpoint request shapes through local peers, PKCE/state/callback boundaries, secure token-store callbacks/rotation/logout, title preservation, chat/moderation/counters and provider retry intervals |
| Timing/export recovery | Known early/late cues with measured drift, disclosed retiming/resampling, worker termination/resume, owned checkpoints/locks, source mutation and corrupt-checkpoint recovery |
| Export integrity audit | Same-size input replacement blocks publication; complete video/WAV inventories and recording-index/manifest bindings prevent cross-record checkpoint or published-receipt substitution |
| Finished-video recovery | Real media/SQLite/folder tests verify queue-full restart, exact part/hash/mtime reuse, stable collection/jobs, changed-source refusal, destination binding and retained originals |

Use [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md) for recorded run results. Test source existence does not imply a passing run. Keep injected failures deterministic and include the observed error/state after interruption, not only a success-path assertion.

## Synthetic media evidence

`python3 scripts/verify_media.py` retains an intentionally naïve copy-concat baseline for eight seconds of 320×180p30 H.264/48 kHz AAC split into four keyframe-aligned MP4 parts. [MEDIA_FIXTURE_RESULTS.json](docs/MEDIA_FIXTURE_RESULTS.json) records 240 identical decoded video frames, independently playable parts and approximately 0.001 ms packet-grid gaps. That baseline decodes **1024 extra AAC samples (~21.33 ms)** and illustrates why simple AAC concatenation is insufficient.

The application's `MediaProcessor` now uses canonical video PTS and `PcmTimelineExporter` over the original audio. Controlled tests measure **384000 WAV sample frames** at eight seconds and **408000** with a 0.5-second leading prefix. MP4 AAC is intentionally re-encoded from those exact timelines; copied video stays unchanged unless later-start black-prefix rendering requires encoding. The manifest discloses timing normalization and quantization. These measured WAV results supersede the naïve baseline as editing-audio evidence; they do not establish native capture-card boundary continuity, arbitrary-media sample identity, physical long-session drift or editor acceptance.

See [EDITING_EXPORT.md](docs/EDITING_EXPORT.md) for packet checks, B-frame/source-PTS cases, waveform/drift limits and actual executed package evidence. Native AVFoundation structural/media/timeline checks remain uncompiled on this host.

The 0.3 [clock-correction fixture](docs/CLOCK_CORRECTION_RESULTS.json) uses 96 seconds with known cues at 2/92 seconds and a −500 ppm candidate. Measured correction moves the late video cue from 91.966667 to 92 seconds and audio from 91.95 to 92 seconds, preserving the early cue within one frame/25 ms. This proves the bounded synthetic case, not nonlinear drift or arbitrary frame-perfect alignment. Actual worker-termination/restart tests reuse validated completed outputs; unfinished encoding restarts. Apple boundary, drift, finished-media and recovery XCTest source still requires Xcode execution.

## Native build checks

The CI configuration includes Linux shared tests plus Windows and unsigned iPad source-build jobs. It has not been executed remotely in this session; authored YAML is not a passing build. The media ingestion suite requires actual FFmpeg/ffprobe executables on every host where it runs.

On Windows, run a release build and all OBS provisioning/isolation checks on Windows 11 x64. Capture actual gameplay plus game/microphone/voice-chat audio, verify tracks in ordinary playback and inspect split outputs with the media checker. Kill the Flutter UI during capture, reopen it, and verify the active OBS session is recovered without replaying start/stop commands.

On a Mac, `bash scripts/test-ipados.sh` runs the actual CaptureCore XCTest scheme on an installed iOS 17+ iPad Simulator. With prepared build/account inputs, `--include-runner` also prepares a debug Flutter simulator host and executes Runner's SwiftTesting bundle assertions. `STUDIO_TEST_SIMULATOR_UDID` selects an explicit compatible available destination; no destination/scheme means failure, not a silent pass. Result bundles are retained under `apps/studio/build/ios/native-test-results`.

`scripts/build-ipados.sh` invokes both native suites before the release-device build. It runs formatting, analysis and the complete Dart/widget/Python suites after Flutter/SwiftPM configuration/resolution; the host Lua and naïve media-baseline fixtures remain in the Linux shared check. CaptureCore excludes the Flutter plugin/OAuth adapter, while Runner tests inspect the built manifest/privacy/iPad/Files configuration. Neither substitutes for genuine native capture, authorization or hardware tests. All these Apple commands remain unexecuted here; inspect signed entitlements and run the physical checklist on a real target.

Python inventory fixtures exercise exact unsigned app/config/native-payload hashes, retained Swift locks, tampered copies and simulator selection. They use ordinary temporary files, not runnable Apple applications. SideStore validates copied unsigned bytes; signed archives validate source/build inputs and locks rather than claiming unchanged signed bytes.

## Required release evidence

Use [HARDWARE_VALIDATION.md](docs/HARDWARE_VALIDATION.md) and retain dated results for:

1. Each supported Windows/iPad/capture-card configuration and actual negotiated format/audio route.
2. At least two hours of capture, then capture plus upload and supported simultaneous streaming; record CPU, memory, dropped frames, throughput and thermal behavior.
3. Frame sequence and audio measurements at every segment boundary, start/end accuracy, UTC uncertainty and drift.
4. Internet loss, provider delay, duplicate completion, partial download, app crash/restart and sudden shutdown.
5. Capture/microphone disconnection, game closure, audio-route change, iPad lock/suspension, thermal pressure, permission denial and low storage.
6. Export restart/cancellation, corrupt/missing media, cross-midnight and timezone grouping, and remote deletion/permission changes for any enabled provider.
7. Actual CapCut and Premiere import/playback/audio-track/timeline tests, naming the editor version and recording the measured alignment precision.
8. Clean-machine installation, update, rollback and data retention; SideStore expiry/refresh failure without footage loss.
9. Two ordinary users completing the defined record–share–download–prepare workflow without developer assistance.
10. Genuine TDLib and OAuth accounts: registered redirects/scopes, session/token protection, official-client media access, sponsored response rendering, changed permissions, quotas, title/chat/counter behavior and reconnect/logout.

No physical, two-hour, editor or installer acceptance check has passed in this Linux environment.
