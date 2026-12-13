# Studio

A local-first, open-source recording and collaborative media application for Windows 11 x64 and USB-C iPads. Flutter provides the shared interface, OBS the Windows media engine, and AVFoundation/HaishinKit the native Apple integrations. “Studio” is temporary display branding; internal identities stay independent.

**Source version 0.3.1+4 passed shared-code qualification; it is not a production release.** The final Linux run passed **525 Dart/widget tests**, with **one Windows-only test skipped**, plus **31 Python tests**, clean formatting/analysis and media/OBS policy fixtures. The source audit fixes lifecycle races, export/payload integrity and native build preparation. Features include personal-account TDLib sharing, official YouTube/Twitch controls, multilayer overlays, clean Windows recording, measured drift correction, resumable exports and iPad finished-video splitting. Native target compilation, genuine accounts/live APIs, capture hardware, signed packaging, long sessions and external editors remain unverified. No installer or IPA was built here.

The intended workflow is one recording, automatic sharing of completed playable parts, a combined workspace library, and one-action preparation of synchronised footage/audio for an external editor. Local operation requires no backend. Optional Telegram sharing uses actual TDLib and explicitly selected private channels. Distributors register application credentials once; ordinary users connect their own accounts. Builds without configured native dependencies/application IDs retain local recording and folder sharing.

| Path | Responsibility |
| --- | --- |
| `apps/studio` | Shared interface, onboarding, application coordination and maintenance CLI source |
| `packages/core` | Recording state, timing, clock measurement and diagnostics policy |
| `packages/database` | Metadata, identities, migrations, manifests and recovery |
| `packages/storage` | Providers, persistent transfers and remote index reconstruction |
| `packages/media` | Media validation, waveform alignment, thumbnails and desktop exports |
| `packages/platform_bridge` | Typed native recording, streaming, storage and export interfaces |
| `packages/telegram`, `packages/stream_services` | Personal-account TDLib provider and official streaming-account APIs |
| `packages/design_system` | Shared visual components and tokens |
| `engines/windows`, `engines/ipados` | Platform media integration |
| `packaging/windows`, `scripts` | Qualification, packaging, signing, update/rollback and source/notices recipes |

Start with [implementation status](IMPLEMENTATION_STATUS.md), [development](DEVELOPMENT.md), [architecture](ARCHITECTURE.md), [testing](TESTING.md), [distribution](docs/DISTRIBUTION.md) and [the user guide](USER_GUIDE.md). Exact 0.3.1 evidence is retained in the [verification receipt](docs/VERIFICATION_RESULTS.json), [full check log](docs/SHARED_CHECK.log) and [distribution checks](docs/DISTRIBUTION_CHECK.log).

Display identity is centralised in `branding/brand.json`. Run `python3 scripts/apply_branding.py` after changing it. User recordings are never automatically deleted. Only completed, validated capture parts are automatically shared; destinations and consent are explicit. Timing confidence is preserved instead of presenting clock estimates as frame-perfect alignment.

Original source is **GPL-2.0-or-later**; see [LICENSE](LICENSE). The combined release uses the later-version option under **GPL-3.0-or-later** for compatibility with Apache-2.0 components; full GPLv3 text is retained under `third_party/licenses`. Dependencies retain their own licences. Read [third-party notices](THIRD_PARTY_NOTICES.md) and [security](SECURITY.md) before distribution.
