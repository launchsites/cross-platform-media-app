# Development

## Requirements

Use Flutter **3.50.1** (revision `ae9b586f34`) and Dart **3.14.0**, the toolchain installed for this implementation. Record any future upgrade explicitly; a dependency lockfile does not pin the Flutter SDK itself. All Dart workspace members share one dependency resolution; use the repository root for `flutter pub get`. Commit `pubspec.lock` after intentional dependency changes. Package manifests use exact versions. Do not install system-wide SDKs from an unverified mirror or float native release dependencies.

Qualification now uses the M4 Mac/Xcode environment as well as real Linux and Windows x64 GitHub runners. Linux shared checks, Windows execution, native Simulator checks, unsigned device compilation, personal-service acceptance and physical-device behavior are distinct evidence. Use the latest generated receipt for the exact source and inputs; retained older results do not qualify subsequent changes.

Current source is **0.3.1+4**. [Implementation status](IMPLEMENTATION_STATUS.md) records the current QA scope, known blockers and pending acceptance. The latest completed whole-recipe Mac result is run05; current controller, publication and resource changes require a new matching generated qualification receipt. The older [versioned receipt](docs/VERIFICATION_RESULTS.json) remains historical evidence for its source snapshot.

```sh
cd /path/to/studio
flutter pub get --enforce-lockfile
bash scripts/check.sh
```

The check script verifies the exact Flutter revision, enforces the dependency lockfile, runs formatting/analysis, package and widget tests, then the controlled media fixture and OBS Lua policy fixture. The latter loads a host Lua 5.3 or 5.4 shared library through Python `ctypes`; on Debian/Ubuntu install `liblua5.4-0`. Missing Lua exits 77 and fails the complete check explicitly. This library is a host test dependency, not a substitute for testing OBS's actual LuaJIT runtime. The Windows/macOS packaging source checks do not need a separate host Lua installation. See [TESTING.md](TESTING.md) for individual commands. Use a user-owned directory for SDKs and caches. No account credentials are required for local automated tests.

On macOS, the shared and iPad build helpers canonicalize the existing temporary directory before running host tests. When running individual Dart or Flutter suites, first run `export TMPDIR="$(python3 -c 'import pathlib,tempfile; print(pathlib.Path(tempfile.gettempdir()).resolve(strict=True))')"`. This avoids the operating system's `/var` alias while preserving rejection of symbolic links in transfer destinations and fixtures.

## Windows development and provisioning

Install Flutter's supported Windows toolchain, Visual Studio with Desktop development with C++, the Windows SDK, and PowerShell. Follow the [official setup](https://docs.flutter.dev/platform-integration/windows/setup). For direct compilation, build the native app from `apps/studio`:

```powershell
flutter build windows --release
```

`scripts/build-windows.ps1` provides qualified native payload inputs; `scripts/package-windows.ps1` builds the per-user Inno installer and verified offline-update payload. These target recipes have not run on this Linux host. See [DISTRIBUTION.md](docs/DISTRIBUTION.md). It requires a trusted Visual Studio app-local CRT directory, Python 3.11+ for maintainers, an independently trusted media-tools directory and a versioned manifest containing SHA-256 values plus licence, corresponding-source archive and build instructions. See its parameter validation before use. The script refuses an existing output directory and verifies supplied media files before copying them. This packaging helper has not been executed on Windows here.

OBS provisioning and local-network isolation are implemented by `scripts/windows-engine.ps1` and `scripts/windows-firewall.ps1`; read [Windows engine notes](docs/WINDOWS_ENGINE.md) before running them. Use a dedicated application-owned directory, never the user's existing OBS directory. The provisioned release and SHA-256 are pinned in the script. They are not a declaration that the version has passed physical testing.

The firewall step needs elevation because upstream OBS does not expose a loopback-only binding in the reviewed server configuration. Ordinary recording should not require repeated elevation. The engine launcher fails closed if the expected isolation rule is absent or mismatched. Installer integration and target-platform verification remain release gates.

The pinned OBS ZIP does not contain its required Visual C++ runtime. The qualified payload/provisioner supplies verified `msvcp140.dll`, `msvcp140_1.dll`, `msvcp140_2.dll`, `vcruntime140.dll` and `vcruntime140_1.dll` before managed OBS/probe startup; use the licensed trusted redist input, not system-DLL harvesting. The stable bootstrap uses a static runtime. Trusted bundled PowerShell scripts receive a process-scoped execution policy without changing the user's global policy. Native launch, COM, module/GPU loading and cold-start timing still need Windows tests.

FFmpeg/ffprobe are required for desktop export. Development may use explicitly installed executables; release packaging must supply verified absolute paths and a pinned distributable build. No native dependency binaries are bundled by this source checkout.

## Registered service applications

Optional account integrations require a distributor's legitimate application registrations, once per product build. Ordinary users sign in to their personal accounts; they should not register their own Telegram API application or edit developer configuration. A build without these registrations still records offline and supports folder sharing. Never fill missing configuration with another application's IDs or personal tokens.

Copy the key names from [SERVICE_ACCOUNT_CONFIG.example.json](docs/SERVICE_ACCOUNT_CONFIG.example.json) into a private JSON file outside the checkout. Nonempty registered configuration inside the resolved source tree is rejected, preventing its accidental inclusion in a source archive; the empty committed example remains valid. Register the application's Telegram API ID/hash, a Twitch **Public** OAuth client, and separate Google Desktop/iOS clients with YouTube Data API v3 enabled. Configure provider consent, exact accepted redirects and required scope verification. No OAuth client secret is embedded in a public native client. Personal passwords, verification codes, refresh tokens and sessions do not belong in this build file.

```sh
python3 scripts/prepare_account_config.py --input /absolute/private/service-accounts.json
```

The helper validates values without logging them, writes the ignored `.dart_tool/account-defines.json`, and generates `apps/studio/ios/Flutter/Accounts.xcconfig` for the Google reversed-client-ID callback scheme. For a direct Flutter build, pass the generated file explicitly using `--dart-define-from-file=/absolute/path/to/studio/.dart_tool/account-defines.json`. Do not commit either generated file or include the private input in a source archive. Application IDs are build configuration; personal grants remain in Keychain/DPAPI at runtime.

Windows `scripts/build-windows.ps1` accepts `-AccountConfiguration` (or `STUDIO_ACCOUNT_CONFIG`) and `-TdlibDirectory` for the pinned qualified native payload. Telegram-enabled packaging validates that matching native TDLib is present. The iPad helper reads `STUDIO_ACCOUNT_CONFIG` and passes generated Dart definitions; absent configuration resets stale values rather than reusing an earlier account build. Set `STUDIO_TDLIB_DIRECTORY` to the pinned Apple payload when Telegram is configured or an earlier generated framework is present. Its validator prepares conditional SwiftPM/CocoaPods integration and the Mac build verifies all five C ABI symbols in the final Runner. A Dart define alone cannot supply that library. Build pinned sources and retain notices/receipts using [TDLIB_NATIVE.md](docs/TDLIB_NATIVE.md); confirm configuration and dependency inventory in the actual native archive.

Windows OAuth binds a local loopback listener before opening the system browser. Google Desktop uses an allowed ephemeral port; Twitch requires its exactly registered redirect. iPad uses the native external authorization session and registered custom callback scheme. Twitch console acceptance of the chosen iPad redirect remains a real registration/device check, not something local protocol tests can prove. See the [streaming-service integration guide](packages/stream_services/README.md) and [reviewed API decisions](packages/stream_services/UPSTREAM_REVIEW.md).

For a credential smoke test, connect only a consenting test account/destination, verify selected-channel posting rights and normal official-client MP4 playback, then exercise token/session restoration, permissions, flood waits, logout and interrupted transfers. Do not publish test credentials or real private channel history as evidence. Consented generated-media checks have verified the earlier Telegram protocol on the reserved Simulator and in Telegram Web. The new JSON-first publication layout requires fresh real-service acceptance. Keep account/channel identifiers, keys and raw service evidence private; publish only sanitized receipts.

## iPad development and signing

A Mac with a compatible Xcode installation, its iOS SDK and an installed **iOS 17+ iPad Simulator** is required for full native qualification. Source tests also need host FFmpeg/ffprobe; these tools are not bundled into the app. Follow [Flutter's iOS setup](https://docs.flutter.dev/platform-integration/ios/setup). Open `apps/studio/ios/Runner.xcworkspace`, select the intended team/development identifier, and configure legitimate signing for device installation. The plugin uses Swift 5 language mode, while pinned HaishinKit 2.3.3 requires a Swift 6-capable compiler. Retain resolver output as described in [SWIFT_DEPENDENCIES.md](docs/SWIFT_DEPENDENCIES.md).

The current optional TDJson payload supplies arm64 device and arm64 Simulator slices. Telegram-enabled hosted Simulator tests therefore require an Apple Silicon Mac; an Intel Mac needs an additional x86_64 Simulator slice before that workflow can be qualified. This is a build-host limitation, not another supported application platform. Both offline and configured TDLib unsigned device linking have passed on an M4 Mac with Xcode 27.2. Real account checks are recorded separately and never supplied to automated qualification. See [implementation status](IMPLEMENTATION_STATUS.md) for current evidence.

```sh
cd apps/studio
flutter build ios --release --no-codesign
```

From the repository root, `bash scripts/build-ipados.sh` prepares Flutter/SwiftPM with a configuration-only build and resolves both dependency graphs before hashing source. It runs formatting, analysis, all Dart/widget/Python tests, CaptureCore native XCTest and hosted Runner bundle tests on a compatible installed simulator, then compiles the release device `.app`. It intentionally leaves the host Lua watchdog and naïve media-baseline fixtures to the shared check. It refuses a non-Mac host. A successful partial run or separate compile does not qualify the complete recipe; consult [implementation status](IMPLEMENTATION_STATUS.md) for the current native results.

`bash scripts/test-ipados.sh` runs CaptureCore only. Add `--include-runner` after preparing account/build inputs to include the hosted Runner tests. `STUDIO_TEST_SIMULATOR_UDID` can select an available compatible iPad explicitly; otherwise the helper chooses one from actual `simctl` JSON. A renamed iPhone cannot qualify as an iPad. Missing runtimes/schemes fail rather than silently skipping. Each run retains `.xcresult` bundles under `apps/studio/build/ios/native-test-results`.

Hosted Runner tests use ordinary Xcode ad hoc Simulator signing (`CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`) so the actual application can access its private Keychain. Disabling all signing produces a linker-only signature that can display the UI but fails the real Keychain regression with `errSecMissingEntitlement` (-34018). Local Simulator signing needs no developer certificate, invented team, or custom entitlement. The generic device Release output remains unsigned and needs legitimate signing before installation. The hosted suite now checks a unique synthetic Keychain item through write/read/delete; it never accesses the production credential service.

The native lifecycle regression posts actual background/capture/audio interruption notifications to an idle engine and drains its serial queue. These notifications must invalidate signal/audio readiness without claiming a recording or stream was interrupted unless one is active. This exercises the real native observer path without starting capture, accessing accounts or changing a live simulator.

When a different simulator contains a live account, create a separate empty qualification device with `simctl create` and select its UDID explicitly. Do not use the live account device as a test source: Xcode can clone or restart the selected destination during hosted tests. Keep personal sign-in and consented service tests on the reserved device.

In Xcode 27, [Device Hub](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/) supplies the interactive simulator GUI. Open Xcode > Open Developer Tool > Device Hub, then select the existing iPad in its sidebar. The installed app is `Xcode.app/Contents/Applications/DeviceHub.app`; the old `Contents/Developer/Applications/Simulator.app` path does not exist in Xcode 27.2. CoreSimulator CLI and headless native tests remain separate from this GUI entry point.


Native build products use a physical per-checkout directory under `getconf DARWIN_USER_CACHE_DIR`, avoiding macOS Documents/Downloads privacy prompts when XCTest loads bundles or symbolication objects. `STUDIO_TEST_DERIVED_DATA_ROOT` can select an absolute alternative. `STUDIO_TEST_BUILD_JOBS` defaults to two; tests build only the host's simulator architecture. The result bundles remain at the documented location above. Direct Xcode recipes hide shell-script environments so registered build definitions are not printed; keep configured raw build results private and avoid verbose environment/build-settings dumps.

The pinned Flutter tool copies this local plugin into its Swift package cache because the `ipados` directory name differs from the `studio_apple` plugin name. After native source or TDLib payload changes, run locked `flutter pub get` before configuration/build; a configuration-only `--no-pub` build can otherwise reuse stale copied native files. Verify the copied source/payload and actual final symbols. The full build helper already uses this order.

The unsigned qualification receipt binds source, hashed registered configuration, native payloads, retained Swift locks and exact app file bytes. SideStore packaging verifies both the original and copied unsigned bundle. Signed archive/export revalidates inputs/locks; signing changes bundle bytes, so it does not claim byte equality with the unsigned app. Neither receipt establishes hardware or service acceptance.

That command checks compilation only on a Mac. It does not produce an installable signed application. Configure legitimate signing and export through Xcode Archive/Organizer or a reviewed `ExportOptions.plist`, then use `flutter build ipa --release --export-options-plist=/absolute/path/ExportOptions.plist`. Signing profiles, certificates and Apple credentials must not be committed.

The project needs camera/microphone permission and ordinary foreground capture. It must not request unsupported background audio, private entitlements, app groups or increased-memory entitlements merely to keep a recorder alive. Validate the actual entitlements in the archived binary against the intended signing account. See [native engine notes](docs/IPADOS_ENGINE.md) and [hardware verification](docs/HARDWARE_VALIDATION.md).

## Resource and publication qualification

The full Mac shared suite explicitly skips one Windows native media-priority check and two Windows held-reader policy-replacement regressions; their actual target outcomes belong to Windows CI. The ordinary CaptureCore suite skips the two opt-in native resource workloads explicitly. Run a separate bounded workload with `STUDIO_NATIVE_STRESS=30`, `60`, `smoke` or `smoke60` forwarded to the test runner; the test records its exact production writer configuration, generated workload, frame/audio integrity, actual encoded byte windows, process footprint and source hashes. A Simulator result does not establish physical-device throughput or available RAM. In particular, the retained complex 60 fps diagnostic exceeds the callback admission limit despite accepted encoder bitrate settings; do not relax the guard or treat settings acceptance as enforcement.

The slow-receiver fixture additionally requires `STUDIO_RTMP_STRESS=slow-receiver` and its generated-source/control directory. Use the QA host orchestrator with its independent bounded pause/resume watchdog; do not manually stop an unrelated server or leave a process paused. Default qualification never accesses real streaming endpoints, accounts or the reserved live Simulator. A timeout or an unobserved queue trip is inconclusive, not a passing retry test.

New Telegram publications send the durable JSON details first and link the later playable video/document to the acknowledged JSON post using one **File details** text-URL caption. Version-one history remains readable. Do not infer association from adjacent posts, accept foreign publication state as locally owned, or resend ambiguous media. Full native TDLib and browser acceptance must use the current qualified build and generated consented content; synthetic protocol peers establish request/receiver contracts only.

## SideStore private installation

The initial unsigned IPA recipe is `bash scripts/package-sidestore.sh /absolute/new/output-folder` on a Mac. It always builds/qualifies the source and produces a normal Payload-based IPA for SideStore to sign; no development-account credentials are embedded. The alternative signed archive/export recipe is `scripts/archive-ipados.sh`. Neither has produced an artifact on this Linux host.

Use a legitimately built IPA signed with your own account. Follow [SideStore's current prerequisites](https://docs.sidestore.io/docs/installation/prerequisites) for initial installation and pairing. This application does not require jailbreaking, JIT, or exploit-based entitlement changes.

Free personal development signing normally expires after seven days. SideStore refresh is a convenience, not a guarantee of continuous app availability. Before expiry, check refresh status with the required local connection active. If renewal fails, check [current troubleshooting](https://docs.sidestore.io/docs/troubleshooting/common-issues), device time, network, pairing validity and account state. Preserve recordings outside the app before any destructive reinstall. Reinstalling a matching updated IPA without deleting the existing app may preserve data; changed identities and signing arrangements require explicit migration testing.

A paid Apple developer account offers future registered-device or TestFlight/App Store distribution options subject to their current rules. No paid-account entitlement is assumed by the current recorder.

## Branding and identifiers

Edit **`branding/brand.json`**, then run `python3 scripts/apply_branding.py`. The generator writes shared/native branding, assets/font registration and platform icons. It also generates `apps/studio/lib/application_version.dart` from the app pubspec; About, diagnostics and TDLib use that one version source. Shared/Mac/Windows checks enforce `--check-version`. Regenerate after changing the app version instead of editing generated values. Branding includes accent, typography, logo, About links, export-folder name and installer publisher. Review assets/licences and native outputs after changes. The generator never changes internal identifiers; do not rename database/storage identities with the public brand.

Before distribution, replace development bundle identifiers in Xcode build settings and platform signing configuration; also set the Windows executable/package/installer identity. Review generated Flutter files and dependency plugin registration after any regeneration. Keep internal schema and credential service identifiers stable unless an explicit migration is supplied.

Changing an installed application's bundle/package identifier can create a separate app sandbox, disconnect Keychain/DPAPI or package credentials, alter signing, and leave old media inaccessible to the new app. Export/backup data first and implement a migration before distributing an identity change. Updating under the same validated identity is preferred.

## Updates and rollback

There is no automatic update server. The implemented installer/offline update source stages immutable versioned payloads, verifies hashes and optional Authenticode, retains the previous selection and refuses active app/OBS output. See [DISTRIBUTION.md](docs/DISTRIBUTION.md); Windows execution and clean-machine upgrade/rollback remain unverified. Back up metadata before migrations. Schema changes must be forward compatible or provide an explicit rollback/restore path; downgrading an executable alone does not reverse a database migration. Never roll back by deleting footage or application data.

## Dependency and source policy

Inspect upstream documentation/source for unfamiliar APIs, record exact versions and evidence in [the upstream ledger](docs/UPSTREAM_REVIEW.md), and keep redistribution notices alongside release binaries. Research snapshots are not dependencies to compile by accident. Run relevant checks after a change and record target-platform evidence separately.
