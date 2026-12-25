# Distribution, signing, updates and rollback

Status: **implemented packaging source; no Windows installer or IPA built on this Linux host.** PowerShell syntax and portable filesystem policy tests do not establish Windows installation, Authenticode, C++ compilation or Apple signing. These are target-host release gates.

## Windows payload qualification

`scripts/build-windows.ps1` builds the Flutter application, native capture probe and GUI launcher, includes verified FFmpeg/ffprobe and their notices/source, copies Microsoft's app-local C++ runtime, runs package/app tests and validates executable startup. It requires a Windows x64 build host with Flutter's supported Visual Studio toolchain. A user installing its final output needs neither Flutter nor developer tooling.

```powershell
.\scripts\build-windows.ps1 `
  -MediaToolsDirectory 'C:\release-inputs\ffmpeg' `
  -VisualCRuntimeDirectory 'C:\trusted-vs-redist\x64\Microsoft.VC143.CRT' `
  -OutputDirectory 'C:\release-output\qualified-0.3.1'
```

The media input manifest must identify exact SHA-256 values, upstream/version, licence text, corresponding-source archive and build instructions. Obtain the C++ runtime from the licensed Visual Studio redistributable CRT directory; the script verifies valid Microsoft signatures. It refuses a runtime conflict with the media tools. No system DLL harvesting or unauthenticated binary download is performed. The qualified bundle includes actual hashes later captured by the release manifest. Python 3.11+ is a maintainer build tool for source/licence inventory, not an end-user application dependency. The qualification receipt records a source fingerprint before/after building and the executable's version resources; packaging rejects changed source or a mismatched numeric release version. Three components must match major/minor/patch; an optional fourth must also match the build number. The native probe's documented `--version` checks its process/runtime loader only; it does not prove GPU/libobs capture compatibility.

### Online media setup

For a one-EXE setup that excludes FFmpeg binaries from the delivered payload, pass `-ExternalMediaArchive 'C:\release-inputs\ffmpeg-9.0.2-essentials_build.zip'` instead of `-MediaToolsDirectory` and `-MediaManifest`. The build tests still use the exact publisher binaries. The build and packaging receipts bind the archive and the provisioning descriptor. [Publisher release assets](https://github.com/GyanD/codexffmpeg/releases/expanded_assets/9.0.2)

Before copying a release, the installer downloads the original 115 MB archive directly from Gyan's release and verifies the complete archive and the extracted FFmpeg, ffprobe and licence. A failed download leaves the previous release selected. The verified tools live in the user's separate Studio data folder and are reused by applicable upgrades. Offline maintenance can activate an online-media release only when its pinned tools are already installed and verified. The default bundled-media path still requires matching redistribution inputs. Both variants still require clean Windows acceptance.

OBS itself remains a pinned, checksum-verified, isolated first-run provision. The payload includes `tools/windows-segment-watchdog.lua`, registered only in the managed OBS profile; its public frontend timer maintains duration splitting independently of Flutter, alongside native size splitting. Actual OBS Lua loading and continuous boundaries need Windows verification. Ordinary installation is per user; the app's explicitly explained firewall configuration step requires one-time UAC because reviewed OBS binds all network interfaces. No personal OBS configuration is changed. Internet is needed to provision OBS unless a future reviewed offline dependency package is supplied.

## Registered accounts and optional TDLib on Windows

Registered-account integrations are distributor build choices. Pass `-AccountConfiguration 'C:\private\registered-apps.json'`, or set `STUDIO_ACCOUNT_CONFIG` to that external file. Its allowed keys are `TELEGRAM_API_ID`, `TELEGRAM_API_HASH`, `TWITCH_CLIENT_ID`, `GOOGLE_CLIENT_ID_WINDOWS` and `GOOGLE_CLIENT_ID_IOS`; see `docs/SERVICE_ACCOUNT_CONFIG.example.json` for the empty template. Use IDs registered for this application. Personal account tokens, passwords, verification codes and TDLib sessions are never build inputs. Native public-client IDs and the Telegram application identity are compiled configuration and cannot be treated as extract-proof client secrets.

The build runs `prepare_account_config.py` before source fingerprinting and passes its ignored `.dart_tool/account-defines.json` through Flutter's documented `--dart-define-from-file` option. Generated definitions receive an owner/SYSTEM Windows ACL, values are not printed, and definitions are not copied into release/source archives. With no configuration file, an empty configuration is regenerated rather than reusing stale developer IDs. Account integrations without registered IDs remain unavailable; local recording and folder sharing do not require them.

When Telegram IDs are configured, a real native payload is mandatory:

```powershell
.\scripts\build-tdlib.ps1 `
  -WorkDirectory 'C:\release-build\tdlib' `
  -OutputDirectory 'C:\release-inputs\tdlib-1.8.71'

.\scripts\build-windows.ps1 `
  -MediaToolsDirectory 'C:\release-inputs\ffmpeg' `
  -VisualCRuntimeDirectory 'C:\trusted-vs-redist\x64\Microsoft.VC143.CRT' `
  -AccountConfiguration 'C:\private\registered-apps.json' `
  -TdlibDirectory 'C:\release-inputs\tdlib-1.8.71' `
  -OutputDirectory 'C:\release-output\qualified-0.3.1-accounts'
```

The TDLib builder pins **1.8.71**, source revision `d18edaa2992e9caf2968d44b5fb8bec52ebd1e66`, vcpkg revision `96ac27bee4d2dbb244f9216289b1666d35f6714b` and `x64-windows-static-md` dependencies. Windows qualification validates its `Build Receipt.json`, every file's byte count/SHA-256, required API header/licences and complete file set, rejecting traversal, case aliases, links, unexpected empty directories and unlisted files. The complete payload is copied under `tools/tdlib` and checked again. A no-account synchronous JSON-ABI probe verifies actual native version/revision and logging policy using the packaged C++ runtime search directory. No Telegram client/account or network connection is created by that check. This is separate from clean-machine dependency and real authentication testing.

The build receipt records only configured-feature booleans and public TDLib identity/probe results, never registered ID/hash values. Installer packaging revalidates that identity, includes every TDLib runtime/header/receipt file in the signed release hash inventory, and collects TDLib, OpenSSL and zlib texts beneath `THIRD_PARTY_LICENSES/native/TDLib` for the native About licence reader. Optional TDLib is omitted when neither configured nor explicitly supplied. Hashes establish identity to a reviewed build receipt, not independent publisher authentication: use the pinned source build and retain its provenance. Preserve the [documented Telegram terms obligations](TELEGRAM_COMPLIANCE.md) and complete genuine account/native acceptance checks before calling the distribution verified.

## Per-user installer

Inno Setup **7.1.1** is the reviewed compiler candidate, pinned in `packaging/windows/toolchain.psd1`. Obtain its compiler from the [official downloads](https://jrsoftware.org/inno-setup/downloads) and verify its upstream installer signature/checksum. Review the compiler's current licence for the intended use. The repository does not download or silently update it.

```powershell
.\scripts\package-windows.ps1 `
  -QualifiedDistribution 'C:\release-output\qualified-0.3.1' `
  -Version '0.3.1' `
  -InnoCompiler 'C:\Program Files\Inno Setup 7\ISCC.exe' `
  -OutputDirectory 'C:\release-output\installer-0.3.1' `
  -AllowUnsignedDevelopment
```

This explicitly unsigned development option is for private testing and will produce Windows reputation/signing warnings. For a signed release, omit it and provide `-SigningCertificateThumbprint` for a code-signing certificate in `Cert:\CurrentUser\My`, plus `-TimestampServer` for the reviewed HTTPS timestamp service. Private keys, PFX passwords and credentials stay outside the repository. The script signs project executables/scripts, the manifest and final installer, and checks returned signature status. It does not replace upstream FFmpeg signatures or misrepresent their publisher.

The installer source `packaging/windows/studio.iss` sets lowest privileges, Windows 11 x64 only, versioned payloads, a Start menu entry, uninstall registration, licence display and generated product/icon branding. It installs under `%LOCALAPPDATA%\Programs\MediaWorkspace`, independently of the display name. It never asks Restart Manager to close a recording or force-stops a process. The app's first-run OBS preparation supplies its own separate UAC explanation.

The native GUI launcher reads `current.version` and starts `versions\VERSION\studio_app.exe` without a console. It holds `Local\MediaWorkspaceLifecycle` for the application's lifetime; cooperating maintenance uses the same mutex. Installer/uninstaller guards additionally refuse any running `studio_app`, `obs64` or capture-probe process. The bundled Dart AOT maintenance CLI at `tools/engine-maintenance/bin/engine_maintenance.exe` connects only to the exact owned installation, checks recording/streaming state twice and requests a normal window close only while idle. It never force-kills OBS and does not open its ordinary interface. Qualification launches the packaged CLI with `--version` and records its executable hash and the complete adjacent `../lib` inventory, which can be empty for a self-contained executable. Packaging and maintenance verify the recorded file set. Active or unresponsive owned output blocks maintenance; an idle personal OBS instance also blocks it conservatively. Validate this UX on the real target before release.

Application data, credentials, database, journals and footage live under the separate stable internal root `%LOCALAPPDATA%\MediaWorkspace\Capture`. Install/uninstall scripts have no delete rule for that root, user recording folders or export locations. Removing the installed app does not automatically remove footage. Versioned payloads copied by the offline updater may remain until explicitly removed; no automatic retention cleanup is implemented.

## Integrity and offline maintenance

Packaging emits a per-file `RELEASE.psd1`, an installer, a normal ZIP update payload, matching `project-source.zip`, resolved `dependency-source.zip` and `ARTIFACTS.json` hashes. Full resolved Dart/Flutter/native licence texts are copied into payload `THIRD_PARTY_LICENSES`; missing licence text fails packaging. Native upstream source, especially the exact FFmpeg source archive/build recipe, remains a separate required qualified input. The manifest pins product ID, numeric version, byte counts, SHA-256 and the supported metadata-schema range. Signed manifests use Authenticode and restricted `Import-PowerShellDataFile`, never expression evaluation. Trust comes from an independently supplied expected certificate thumbprint and Windows signature validation; a hash alone does not establish publisher trust.

After extracting a trusted update ZIP to a new folder, maintenance is explicit:

```powershell
.\scripts\update-apply.ps1 -PayloadDirectory 'C:\release-inputs\payload-0.3.1' `
  -ExpectedThumbprint 'YOUR_TRUSTED_40_HEX_CERTIFICATE_THUMBPRINT'
.\scripts\update-rollback.ps1 `
  -ExpectedThumbprint 'YOUR_TRUSTED_40_HEX_CERTIFICATE_THUMBPRINT'
```

These developer commands are not an automatic updater service. Installed copies are in `INSTALL_ROOT\maintenance`. Unsigned private development maintenance requires the explicit `-AllowUnsignedDevelopment` switch; never use that switch to accept an untrusted download. No update server or credentials are needed.

Validation rejects traversal, reserved filenames, links/junctions, duplicate/case-aliased paths, missing files, unexpected files, changed sizes/hashes, an unexpected signer and a wrong product. Updates stage and reverify a new version before activation; they never overwrite an old version. `File.Replace` atomically updates the current pointer and retains the previous pointer. Failed preparation leaves the previous selected release and all user data in place.

Rollback revalidates the previous payload and inspects the closed SQLite header's schema version against that release's compatibility range. A nonempty WAL journal blocks maintenance until the current application checkpoints/closes safely. An incompatible rollback fails instead of reversing a migration or restoring stale metadata. No database, media or account-session backup is silently restored. A separate explicit migration/backup procedure is needed for an incompatible downgrade.

All release compatibility ranges must be reviewed when a migration changes. Native process/mutex behavior, power-loss pointer recovery, Windows antivirus/firewall interactions and installer rollback require actual Windows tests. Same-user tampering is outside the local filesystem trust boundary; these scripts are not a sandbox against a malicious process running as the user.

## Unsigned IPA for initial SideStore installation

Apple qualification now requires an installed iOS 17+ iPad Simulator as well as the device SDK. `build-ipados.sh` prepares Flutter/SwiftPM and resolves the real dependency graphs before computing its source fingerprint. It enforces generated app-version consistency, formatting, analysis and all Dart/widget/Python suites, runs CaptureCore XCTest plus hosted Runner bundle tests on an actual selected simulator, then compiles the unsigned release-device app. `STUDIO_TEST_SIMULATOR_UDID` can choose a compatible available iPad explicitly. Missing runtimes/schemes fail; native `.xcresult` bundles are retained. These commands have not run on this Linux host. The Linux full check separately retains the Lua watchdog and naïve media-baseline fixtures.

`scripts/apple_build_receipt.py` binds the exact unsigned app file inventory, source fingerprint, hashed generated account configuration/native payloads and retained Swift lockfiles. Receipt fixtures contain ordinary test files, not compiled Apple apps. A changed/missing input, lock or unsigned resource requires rebuilding. SideStore verifies the original and copied unsigned app before adding distribution notices. Archive/export verifies the qualified unsigned app first and rechecks inputs/locks after Xcode signing; signing necessarily changes app bytes, so the archive path does not claim byte equality with that unsigned bundle. No receipt proves capture hardware or account acceptance.

On a Mac with the project's Xcode/Flutter build tools, run `bash scripts/package-sidestore.sh /absolute/new/output-folder`. It rebuilds and qualifies the current unsigned device app, checks iPad-only bundle/framework/permission layout, rejects stale provisioning profiles/private-key files and unexpected entitlements/background modes, and writes an ordinary `Payload/Runner.app` IPA with a source/licence bundle and receipt. The unsigned IPA is **not directly installable**: SideStore must legitimately sign it with the installing user's own Apple account. No account credentials are embedded. No jailbreak, JIT or entitlement bypass is used. This helper has only syntax checks on Linux, not an actual Mac build or IPA result.

The builder deliberately accepts no arbitrary old app path; this preserves source/test correspondence. Signing renewal and app-data retention still require physical validation.

## Signed Apple archive and IPA

`scripts/build-ipados.sh` remains an unsigned compile/qualification helper. `scripts/archive-ipados.sh` adds an explicit signed archive/export path on macOS:

```sh
bash scripts/archive-ipados.sh "/absolute/path/ExportOptions.plist" "/absolute/new/output-folder" "YOURTEAMID"
```

Create/review the export options with the installed Xcode Organizer for the intended legitimate signing method. The helper deliberately supplies no guessed provisioning profile, bundle ID or export-method string. Configure the team and account in Xcode first. It runs qualification, archives for `generic/platform=iOS`, exports using `xcodebuild -exportArchive`, verifies the archived app's signature, and writes exported IPA hashes. It does not enter credentials, download profiles automatically, alter entitlements or upload to App Store Connect. Existing output folders are never replaced.

A successful local signing/export still does not establish SideStore installation, seven-day refresh, capture-card behavior or data retention. Use the user's own signing account and the [SideStore instructions](https://docs.sidestore.io/). A paid Apple developer distribution path can use the applicable Xcode export/TestFlight process. No jailbreak, JIT or entitlement bypass is required.

## Evidence and remaining gates

On Linux, the maintenance CLI was compiled with the pinned SDK using the documented `dart build cli --root-package studio_windows` bundle path and ran its expected unsupported-platform guard. This verifies host AOT compilation only. `dart compile exe` cannot be used directly with this workspace's build hooks; the packaging recipe preserves the actual CLI bundle layout.

On Linux, official PowerShell **7.7.0** was downloaded with its published SHA-256 verified (`c89d9c682d2c403dfe726f3df948e359675235a5bd6fab535776de69729ca0cb`). The final 0.3.1 source checks passed **49 portable policies** (14 distribution, 21 TDLib and 14 engine), **14 PowerShell AST parses**, **two embedded C# host compilations**, **six Bash syntax checks**, **13 Python AST checks**, **seven Apple property-list/privacy/settings parses** and **three Xcode XML parses**. [DISTRIBUTION_CHECK.log](DISTRIBUTION_CHECK.log) retains results. Policy fixtures are ordinary synthetic files/protocol boundaries, not runnable application binaries; the host C# checks did not load Windows DLLs.

Not executed here: Inno compilation, native launcher/probe compilation, Microsoft runtime/signature verification on Windows, clean-machine installation/uninstall, signed update/rollback, Xcode archive or IPA export. Do not infer a deliverable `.exe` or `.ipa` from this source. Run clean-machine install, source/notice review, signed upgrade, compatible/incompatible rollback, active OBS refusal, sudden-termination recovery and user-data retention before distribution.

## Upstream interfaces inspected

Reviewed official [Inno privileges](https://jrsoftware.org/inno-setup/documentation/topic_setup_privilegesrequired.htm), [architectures](https://jrsoftware.org/inno-setup/documentation/topic_setup_architecturesallowed.htm), [CloseApplications](https://jrsoftware.org/inno-setup/documentation/topic_setup_closeapplications.htm), [AppMutex](https://jrsoftware.org/inno-setup/documentation/topic_setup_appmutex.htm), [Pascal event functions](https://jrsoftware.org/inno-setup/documentation/topic_scriptevents.htm), Microsoft's [Get-AuthenticodeSignature](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.security/get-authenticodesignature) / [Set-AuthenticodeSignature](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.security/set-authenticodesignature), and Apple's [archive/distribution workflow](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases). Review date: 2026-12-02. Compiler, runtime and signing evidence must be attached to the first actual target artifact.

### Rehearsing the Windows installer

On a disposable Windows x64 build host with the pinned Flutter SDK, Git, Python and Visual Studio 2022 C++ tools, run the following from the source root in PowerShell.

```powershell
./scripts/rehearse-windows-installer.ps1 -WorkDirectory C:\StudioBuild\run01
```

Use a fresh folder outside the checkout. The script downloads the pinned FFmpeg archive for qualification and installs the verified Inno Setup 7.1.1 compiler into the work folder. Supply `-InnoCompiler` and `-ExternalMediaArchive` to reuse reviewed local inputs. The unsigned EXE in `installer` is for private testing. It requires internet access on first setup. A hosted rehearsal has no accounts configured. For local Telegram testing only, add `-AccountConfiguration` and `-TdlibDirectory` together using the private registration file outside the checkout and the verified Windows payload. Keep both the private input and that configured build out of CI.

## Private Windows setup with GitHub updates

The NSIS bootstrap checks a separate detached release signature. The initial private installer is still an unsigned Windows development installer. Never publish that installer. Older installers and the Inno setup do not acquire this bootstrap automatically.

On a trusted packaging Mac with Python 3.11+, OpenSSL and NSIS 3.13, prepare a private qualified payload with TDLib, application registration, voice libraries and final file hashes. Keep the release key outside the repository and back it up securely. Generate it once per distribution.

```sh
umask 077
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$PRIVATE/release.pem"
openssl rsa -in "$PRIVATE/release.pem" -noout -modulus | cut -d= -f2 | xxd -r -p | openssl base64 -A > "$PRIVATE/public.modulus"
python3 scripts/build-private-windows-setup.py "$PAYLOAD" "$PRIVATE/public.modulus" "$PRIVATE/setup"
```

For each update, build a newer four-part version with the same registration. Inspect the release tree and licence requirements before signing. Use a fresh output folder.

```sh
python3 scripts/sign-windows-update.py "$PAYLOAD" "$PRIVATE/release.pem" "$PUBLIC_OUTPUT"
```

Attach studio-windows.json and the versioned ZIP from the output directory to a draft GitHub Release on launchsites/cross-platform-media-app. Include required corresponding source and notices. Verify the assets before publishing as latest stable. Studio checks this repository at launch and from the Start menu. A push alone does not distribute an update. The manifest pins the registration bytes but the ZIP omits the file. A changed registration or lost signing key requires a new private setup. Never publish the private setup, account files, user data or keys.

The launcher opens the installed version on a declined or failed check. Accepted updates require Studio and OBS to be closed. The installed bootstrap verifies the RSA signature, archive size and digest, restores the local registration, checks the release tree and database compatibility, then uses update-apply.ps1 under the lifecycle mutex. The prior version remains available via the existing manual rollback procedure. Bootstrap changes require a new setup. Keep user data in the original account and support directories.

Run scripts/test_sign_windows_update.py and packaging/windows/test-online-update.ps1 for isolated fixtures. A signed test feed and synthetic release tree do not establish a successful live public upgrade.
