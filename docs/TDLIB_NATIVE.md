# Native TDLib dependency

The personal-account Telegram integration uses TDLib's actual JSON C ABI, not the Bot API or an HTTP imitation. `packages/telegram/lib/src/native_transport.dart` exports `TdJsonTransport` and `NativeTdJsonTransport.open({String? libraryPath})`. Production either loads TDLib or reports that the compatible native component is missing. It never substitutes a test transport.

## Reviewed and pinned sources

| Component | Version / immutable revision |
| --- | --- |
| TDLib | 1.8.71, `d18edaa2992e9caf2968d44b5fb8bec52ebd1e66` |
| Windows vcpkg baseline | `96ac27bee4d2dbb244f9216289b1666d35f6714b` |
| Apple OpenSSL LTS | 3.5.10, `938b2b47eb2a7c2d12fd0f23aa14b560249883ca` |

Reviewed upstream files on 2026-12-03: [JSON C declarations](https://github.com/tdlib/td/blob/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/td/telegram/td_json_client.h), [TDLib schema](https://github.com/tdlib/td/blob/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/td/generate/scheme/td_api.tl), [build targets](https://github.com/tdlib/td/blob/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/CMakeLists.txt), [Apple example](https://github.com/tdlib/td/tree/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/example/ios), [Apple toolchain](https://github.com/tdlib/td/blob/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/CMake/iOS.cmake), [OpenSSL Apple targets](https://github.com/openssl/openssl/blob/938b2b47eb2a7c2d12fd0f23aa14b560249883ca/Configurations/15-ios.conf), and [gperf tool provisioning](https://github.com/microsoft/vcpkg/blob/96ac27bee4d2dbb244f9216289b1666d35f6714b/ports/gperf/portfile.cmake). OpenSSL 3.5 is the maintained LTS line; a new major release is not silently substituted.

This TDLib revision supports `td_json_client_create`, `td_json_client_send`, `td_json_client_receive`, `td_json_client_execute` and `td_json_client_destroy`. Upstream schedules this per-client ABI for removal in TDLib 2.0; an upgrade must adapt the loader and requalify account/transfer recovery before changing the pin.

## Transport behavior

The loader first executes the documented synchronous `setLogStream(logStreamEmpty)` and `setLogVerbosityLevel(0)` requests to prevent native file/stderr logs from exposing account/session information. It then verifies the synchronous `getOption("version")` and `getOption("commit_hash")` results against the exact tested application pin. A system TDLib with an unrelated revision is rejected rather than treated as a compatible update.

Each client receives in a single ordered 30 ms polling loop with timeout zero and at most 64 messages per tick. No native receive wait blocks the UI. Native-owned result bytes are copied and JSON-decoded before the next receive; Dart frees only its own request allocations. Requests are limited to 2 MiB and responses to 16 MiB. Malformed/oversized responses surface sanitized errors. No transport method logs requests, native response bodies, credentials, codes or session directories. Graceful close sends `close`, consumes authorization closure, and destroys the native handle; it does not log out or delete the account's session. All app account clients must close during normal shutdown.

## Windows build and packaging

On a Windows x64 build machine with Git, CMake and Visual Studio 2022 C++ tools:

```powershell
powershell -File scripts/build-tdlib.ps1 `
  -WorkDirectory C:\Build\StudioTDLib `
  -OutputDirectory C:\Build\TDLib-Payload
```

The script checks out exact TDLib/vcpkg revisions, disables vcpkg telemetry, provisions pinned OpenSSL/zlib plus host gperf, and builds upstream's `tdjson` shared target. OpenSSL and zlib are linked statically using vcpkg's `x64-windows-static-md` triplet; the Windows C runtime remains the ordinary dynamic runtime. Optional CRC32C/Abseil discovery is disabled to avoid accidental dependencies on unrelated local libraries. Existing output folders and different/modified dependency checkouts are refused.

Application packaging is wired through `scripts/build-windows.ps1 -TdlibDirectory <pinned-build-output> -AccountConfiguration <private-application-config>`, alongside that script's required media/runtime inputs. The TDLib payload helper validates the exact revision/build receipt, complete file inventory, SHA-256 hashes, paths and dependency notices before copying the verified payload into `tools/tdlib`. Its authored Windows-only no-account probe loads the actual DLL, checks the five C ABI exports and verifies native version/commit responses without logging in. Configured Telegram builds cannot silently omit the native dependency.

The default app loader opens only `<executable-directory>/tools/tdlib/tdjson.dll`; it never searches the current working directory or PATH. Build receipts and notices remain part of release provenance. Actual Windows DLL loading, PE/runtime dependencies, package compilation/signing and an ordinary personal-account round trip still require Windows execution; those native checks have not run on this Linux host. A successful source build alone does not qualify the complete application.

## Apple build and static linking

On a Mac with full Xcode, Git, CMake, make, Perl, gperf and Python 3 (CMake/gperf can be installed through Homebrew):

```sh
bash scripts/build-tdlib-apple.sh /absolute/build-work /absolute/new-tdlib-output
```

The script pre-generates TDLib's sources on the host using the upstream `TD_GENERATE_SOURCE_FILES` flow, then builds OpenSSL and TDLib separately for iOS arm64 and iOS Simulator arm64 with deployment floor 17.0. It combines the TDLib static dependency archives and pinned OpenSSL archives into each complete `libTDJson` library and packages `TDJson.xcframework`, licences and SHA-256 receipt. The system zlib remains an Apple SDK dependency. No third-party binary download or undocumented build flag is used.

Apple application integration is implemented. Set `STUDIO_TDLIB_DIRECTORY` to the pinned Apple build output and `STUDIO_ACCOUNT_CONFIG` to the private application registration configuration before running `bash scripts/build-ipados.sh`. `scripts/prepare_tdlib_apple.py` verifies the exact Apple build receipt, both declared architectures, complete file inventory and every SHA-256 hash, rejects links/unsafe paths, and copies the validated framework into `engines/ipados/ios/studio_apple/Frameworks/TDJson.xcframework` with its licences. It revalidates an existing vendored tree instead of trusting a matching receipt alone.

The plugin's Swift package conditionally adds the validated framework as a binary target, links system `z` and `c++`, and retains these five process symbols so Dart's `DynamicLibrary.process()` can resolve them:

```text
_td_json_client_create
_td_json_client_send
_td_json_client_receive
_td_json_client_execute
_td_json_client_destroy
```

The package uses linker `-u` retention for each symbol. It deliberately adds no restrictive `-exported_symbol` filter, which could hide unrelated Flutter/SQLite FFI exports. The iPad build script prepares private Dart application definitions, requires a verified TDLib input when Telegram is configured or a framework was previously linked, and checks all five actual final `Runner` exports with `xcrun nm -gU`. These integration checks are authored but have not run against Xcode on this host. Signing remains a separate legitimate Apple build/distribution step. TDLib requires no camera/background/network-extension entitlement; normal app network access and existing sandbox protection apply.

The loader uses the linked process on iPadOS. An explicit absolute `libraryPath` is available for native-library development checks, including host checks; this does not expand the supported application platforms.

## Remaining physical/native verification

This Linux workspace has checked Dart analysis and Bash syntax, but has not built the Windows DLL or Apple XCFramework with their native toolchains. No personal Telegram account, application API credentials or signed iPad was available to verify real login, flood waits, file delivery, official-client playback, session protection or account reconnection. Those are concrete native/service checks, not reasons to replace integration code with simulated behavior. Tests use explicitly test-only transports where a Telegram account is unavailable.

Before distribution, execute the implemented native build/payload/link/export checks on their target hosts, run a real self/private-destination account smoke test, validate secure session directories and credential storage, close/reopen pending transfers, interrupt network/app foreground execution, verify deletions/changed permissions, and confirm uploaded ordinary media remains usable in the official Telegram app. Respect the current Telegram API terms and the user's explicit destination/sharing consent. Private application API registration input is distinct from personal account credentials; build scripts never request or embed users' login codes, passwords or sessions.

Host evidence on 2026-12-03: `dart analyze` reports no issues for the transport and its tests; five `native_transport_test.dart` tests pass. They compile an explicitly test-only C ABI fixture to exercise ordered UTF-8 delivery across actual FFI, native-owned response lifetimes, zero-timeout receives, log suppression, exact version rejection, graceful close/destroy and safe missing/malformed/oversized failures. ABI cases skip explicitly if the host C compiler is unavailable. This fixture does not connect to Telegram or stand in for a production native library. The Windows script also parses with zero PowerShell parser errors and the Apple script passes `bash -n`; neither target library was built here.
