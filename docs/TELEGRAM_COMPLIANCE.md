# Telegram integration and terms implementation

Reviewed **2026-12-03** against the current [Telegram API terms](https://core.telegram.org/api/terms), [TDLib getting started](https://core.telegram.org/tdlib/getting-started) and pinned [TDLib schema](https://github.com/tdlib/td/blob/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/td/generate/scheme/td_api.tl). Source 0.3 replaces the earlier disabled integration with an actual personal-account TDLib client/provider. This record describes engineering obligations; it does not claim Telegram endorsement or successful real-account verification.

## Product scope

The optional integration shares genuine ordinary media/project files between consenting users in explicitly chosen private destinations. It does not operate a public storage service, create extra accounts, bypass size/rate restrictions, or hide account actions. Distributors register an application-specific API ID/hash once. Users sign in to their own accounts through TDLib's actual authorization states; local recording remains independent of account availability.

## Terms mapped to behavior

| Obligation | Source behavior |
| --- | --- |
| Privacy, expected client behavior and consent | Explicit account/destination selection; automatic sharing is opt-in; encrypted private sessions, correct foreground online state and explicit visible-message actions. No ghost/read-status workaround or unrelated action. |
| Content compatibility | Normal playable MP4/project documents, readable names/captions and a separate JSON index. Official clients retrieve original files without this application. |
| Registration/transparency | Distributor-owned API registration; Telegram is identified in account/sharing setup. Store descriptions must disclose it and preserve branding rules. |
| Channel sponsored content | Requests actual official responses for the selected visible channel; renders returned text/attribution/media with service labels. Views follow viewport visibility; clicks/opening follow taps. Empty responses add no advertising. |
| Current restrictions | Preserve flood waits, membership/posting/content-saving rules and actual authorization requirements. No AI-training/scraping use is implemented. |

The channel UI supports explicit history/text actions alongside media sharing. Synchronization is confined to workspace-associated private destinations. Native sessions, content and links are not exposed to unrelated users. The application adds no advertising of its own; actual official service content is disclosed when that integration is used.

## Delivery and recovery

TDLib is pinned to **1.8.71**, commit `d18edaa2992e9caf2968d44b5fb8bec52ebd1e66`. Production loads its real JSON C ABI and rejects a missing/mismatched library; test peers are never a runtime fallback. The provider keeps media and readable index documents separate, waits for confirmed delivery of both, and journals ambiguous sends before dispatch. Cancellation does not delete a possibly delivered message. History reconstructs only bounded validated entries whose referenced original messages remain available.

Normal files are limited conservatively to 1.8 GB. Supported oversized media can be prepared as independently playable parts; projects/archives are not arbitrarily fragmented. Upload success never deletes original footage. Telegram history and delivered files are not guaranteed permanent backups.

## Evidence and remaining checks

The final 0.3.1 shared aggregate includes **32 Telegram package tests**; sponsored-section widgets also pass within the application suite. See [testing evidence](../TESTING.md) and [the package guide](../packages/telegram/README.md). They exercise schema-checked requests, local bytes, persistence, cancellation, generation ordering, actual FFI fixture lifetime and visible-content reporting. They do not authenticate an account or prove service delivery/official-client playback.

Before distribution is called verified, build/link actual native libraries, supply legitimate registered configuration, and record real login/two-step/terms handling, private-channel rights, ordinary-file playback, official sponsored responses where returned, network/flood-wait recovery, logout and secure sessions on both targets. These are service/native acceptance checks, not an additional invented permission gate. Recheck terms when changing client behavior or dependencies and preserve required content/consent behavior.

See [native integration](TDLIB_NATIVE.md), [developer registration](../DEVELOPMENT.md) and [provider evidence](../packages/telegram/README.md).
