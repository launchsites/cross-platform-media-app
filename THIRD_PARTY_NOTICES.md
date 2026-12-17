# Third-party notices and release provenance

Original project code is GPL-2.0-or-later. For the combined application distribution, exercise that grant's later-version option under **GPL-3.0-or-later**, which is compatible with Apache-2.0 components ([Apache Software Foundation compatibility guidance](https://www.apache.org/licenses/GPL-compatibility.html)). The original grant remains unchanged. Full GPLv2 and GPLv3 texts are retained in `LICENSE` and `third_party/licenses/GPL-3.0.txt`. Third-party components retain their own licences.

This is a source/dependency ledger, not evidence that a native binary release has passed legal, signing or hardware qualification. `pubspec.lock` identifies exact resolved hosted dependencies. Native SDK versions and actual Swift resolution must be recorded with the first target build.

| Component | Version / licence | Actual integration and obligations |
| --- | --- | --- |
| Flutter / Dart | Flutter 3.50.1, Dart 3.14.0; BSD 3-Clause | Exact SDK revision in `scripts/toolchain.json`; retain runtime notices |
| material_ui | 1.12.0; BSD 3-Clause | Actual resolved LICENSE inspected; full text collected by the packaging script |
| OBS Studio / obs-websocket | OBS 33.0.3; GPL-2.0-or-later | Pinned original upstream Windows provision, SHA-256 verified. Preserve notices and exact corresponding-source availability if redistributed |
| FFmpeg / selected codecs | Build-dependent LGPL/GPL | Bundled Windows media requires the actual binary hashes, full licence, corresponding-source archive and build recipe. Optional online media setup downloads Gyan's pinned 9.0.2 GPLv3 essentials archive directly from the publisher and retains its licence in the local media tools directory. |
| SQLite / Dart sqlite3 | SQLite public domain; binding's own licence | Actual binding/native-assets versions in lockfile; target asset build must be tested |
| video_player_win | **3.3.2, BSD 3-Clause** | Actual package LICENSE inspected; native Windows Media Foundation playback, no added FFmpeg runtime through this plugin |
| url_launcher | **6.3.3, BSD 3-Clause** | Actual package LICENSE inspected; native platform link handling |
| qr | **4.0.1, BSD 3-Clause** | Actual package LICENSE inspected. Encodes sign-in QR codes locally |
| flutter_timezone | **5.1.1, Apache-2.0** | Actual package LICENSE inspected; native system timezone retrieval. Combined release uses GPLv3 later-version option |
| window_manager / nativeapi / nativeapi_flutter / cnativeapi | **0.7.2 / 0.6.3 / 0.6.3 / 0.6.3, MIT** | Actual resolved LICENSE texts inspected; Windows close-request protection through the pinned window manager's compatibility API. Full resolved notices/sources collected by packaging |
| HaishinKit | **2.3.3, BSD 3-Clause** | Native recording/RTMP composition integration source; exact tagged licence retained under `third_party/licenses` and native plugin resources |
| Logboard | **2.6.0, BSD 3-Clause** | Explicit exact compatible constraint; native licence retained with HaishinKit |
| TDLib | **1.8.71**, revision `d18edaa2992e9caf2968d44b5fb8bec52ebd1e66`; Boost Software License 1.0 | Optional native client source; account-configured Windows builds require a receipt-verified `tdjson.dll` payload plus TDLib/OpenSSL/zlib notices. No Windows binary has been built here |
| OpenSSL | Apple build **3.5.10 LTS**, revision `938b2b47eb2a7c2d12fd0f23aa14b560249883ca`; Apache-2.0 | Exact upstream licence inspected; pinned TDLib native dependency. Windows resolution follows its pinned vcpkg baseline and recorded build inventory |
| zlib / vcpkg dependencies | Actual versions/licences in the native build receipt | Retain full notices and exact source/build provenance; do not infer shipped versions from a generic host installation |
| Microsoft Visual C++ runtime | Microsoft redistributable terms | Supply licensed app-local CRT files from the trusted Visual Studio redistributable directory; packaging verifies Microsoft signatures and records hashes/version |
| Apple frameworks | Apple SDK/platform terms | System frameworks, no SDK redistribution |
| Inno Setup | Compiler candidate 7.1.1; upstream terms | Build tool only; verify official compiler/signature and the licence applicable to the intended use |

`scripts/distribution_sources.py` reads the actual resolved package configuration, collects full LICENSE/NOTICE texts (including inherited SDK licences), and creates indexed project and resolved dependency-source archives (including installed SDK framework package sources). Packaging fails if a resolved package lacks licence text. Windows installers/payloads include the collected notices; source ZIPs accompany release artifacts. The unsigned SideStore IPA includes the same notices, and native Swift resources retain their own credits before signing. Source fingerprints bind the Windows qualification receipt to the source being packaged; changed source requires rebuilding.

Native upstream source is distinct from this project's source ZIP. FFmpeg's exact corresponding-source archive and build instructions are mandatory when bundling its binaries. The online media installer and managed OBS retrieve their respective original archives directly from the publishers. Preserve corresponding-source availability if bundling those binaries. Do not distribute `--enable-nonfree` FFmpeg builds. Review codec patent obligations for the actual release and jurisdiction.

TDLib-enabled builds validate pinned native payload manifests and retain actual dependency notices in the package/About credits. Build/linking and real account behavior remain target checks. [TDLIB_NATIVE.md](docs/TDLIB_NATIVE.md) records source/provenance requirements. Twitch/YouTube support uses official HTTP/WebSocket APIs through Dart; it adds no third-party OAuth SDK or embedded OAuth client secret. Advanced iPad composition adds system WebKit/AVFoundation/CoreImage APIs, not another media runtime.

Swift pinning: direct HaishinKit 2.3.3 and Logboard 2.6.0 are exact; HaishinKit's manifest declares additional package ranges, including optional products not linked by this app. See [SWIFT_DEPENDENCIES.md](docs/SWIFT_DEPENDENCIES.md). No invented `Package.resolved` is supplied. A real Xcode resolver run, its lockfile, downloaded artifacts/licences and source provenance are release gates.

Full source snapshots, lockfiles and notices support reproducibility; they are not substitutes for reviewing the final binary inventory and matching source. No signed installer or IPA was built in this Linux session.
