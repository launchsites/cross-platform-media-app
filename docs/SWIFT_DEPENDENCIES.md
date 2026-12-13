# Swift dependency resolution

Reviewed 2026-12-03 from tagged upstream package manifests, not a guessed resolver output:

- [HaishinKit 2.3.3 Package.swift](https://github.com/HaishinKit/HaishinKit.swift/blob/2.3.3/Package.swift): Swift tools **6.0**, language modes 6/5. This requires an Xcode toolchain supporting Swift 6 even though the app/plugin sources use Swift 5 language mode.
- [Logboard 2.6.0 Package.swift](https://github.com/shogo4405/Logboard/blob/2.6.0/Package.swift): Swift tools 5.9.

Both application Swift package entry points constrain HaishinKit to **exact 2.3.3** and Logboard to **exact 2.6.0**. HaishinKit's core product links Logboard; RTMPHaishinKit links that core. The app selects only these products. This does not mean SwiftPM is free to ignore every other dependency during package resolution.

The tagged HaishinKit manifest additionally declares:

| Package | Upstream constraint |
| --- | --- |
| lottie-ios | from 4.6.1 |
| libaom-xcframework | from 3.15.4 |
| libvpx-xcframework | from 1.17.1 |
| libdatachannel-xcframework | from 0.25.0 |
| libsrt-xcframework | from 1.5.7 |
| swift-docc-plugin | from 1.4.5 |
| Logboard | 2.6.0 up to, excluding, 2.7.0; root exact 2.6.0 further constrains it |

Logboard also declares swift-docc-plugin from 1.4.5. Optional AOM/VPX/Lottie/SRT/RTC products are not selected by this application; do not list them as shipped runtime libraries without inspecting the actual build. Their resolution/download may still occur.

There is no Swift/Xcode resolver on this Linux host, so no generated `Package.resolved` or native build success is claimed. The Mac build helper now prepares Flutter's real SwiftPM project and resolves both Runner and CaptureCore graphs before source hashing. It retains actual `Package.resolved` files, requires nonempty revision-pinned lock content and binds them to its qualification receipt; packaging rejects later lock changes. Review every selected revision/artifact/licence from the first genuine resolution and enforce that reviewed lock in future builds. Do not handwrite revisions or copy an unrelated example's lockfile.

The standalone CaptureCore target and app plugin use explicit Swift 5 language mode; the dependency manifests still require a Swift 6-capable toolchain. Native CaptureCore XCTest and hosted Runner SwiftTesting actions are now part of the Mac qualification recipe, but neither has compiled/run here. A source parse, authored scheme or retained inventory fixture is not a passing native build.

Full exact HaishinKit/Logboard licence texts are stored in `third_party/licenses` and copied into native plugin resources. Remaining resolved dependencies need their actual build-time inventory before release. Upstream source pins are source reproducibility inputs, not evidence of compatibility with this app until Xcode compiles it.
