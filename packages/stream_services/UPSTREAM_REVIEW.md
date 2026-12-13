# Official service API review

Inspected 3 December 2026. No real account action or remote API mutation was made.
Provider documentation can change; recheck it before distribution and record the
application-specific client registrations and service acceptance evidence.

| Reference | Implementation decision |
| --- | --- |
| [Twitch OAuth token flows](https://dev.twitch.tv/docs/authentication/getting-tokens-oauth/) | Current PKCE-enhanced authorization-code flow explicitly covers public desktop/mobile clients. S256, secure per-attempt verifier/state, code exchange without client secret for a Public app. Device/implicit/confidential flows are not substituted. |
| [Twitch app registration](https://dev.twitch.tv/docs/authentication/register-app/) | Application-specific public client ID and exactly registered redirect are required; developer account registration requires provider prerequisites. Documentation does not itself establish acceptance of an arbitrary native custom scheme. |
| [Twitch refresh](https://dev.twitch.tv/docs/authentication/refresh-tokens/) | Public clients omit client_secret; refresh reactively once on HTTP 401, serialize refresh, persist rotated credentials. Public refresh tokens currently expire after 30 days. |
| [Twitch validate](https://dev.twitch.tv/docs/authentication/validate-tokens/) | Validate at application-session restoration and hourly; compare client_id/user_id, use returned granted scopes. Foreground resumption requires another validation after suspended timers. |
| [Twitch revoke](https://dev.twitch.tv/docs/authentication/revoke-tokens/) | POST form client_id/token. Local logout still completes if remote revocation fails, while reporting the failure. |
| [Twitch channels](https://dev.twitch.tv/docs/api/reference/channels/) | PATCH helix/channels with the authorized broadcaster ID and title only; channel:manage:broadcast, 140-character limit. |
| [Twitch streams](https://dev.twitch.tv/docs/api/reference/streams/) | Read own stream/viewer state and stream key; channel:read:stream_key is an explicit optional grant. HTTP 403 can mean additional account streaming setup is required. |
| [Twitch subscriptions](https://dev.twitch.tv/docs/api/reference/subscriptions/) | Read own broadcaster subscription total with channel:read:subscriptions. Do not infer subscriber count from points or return a fabricated zero when unavailable. |
| [Twitch IRC](https://dev.twitch.tv/docs/chat/irc/) | Official wss://irc-ws.chat.twitch.tv:443, chat:read only, PASS/NICK/capability negotiation, own-channel JOIN, CRLF/partial frame handling, PING/PONG, PRIVMSG/CLEARMSG/CLEARCHAT. No messages are sent. EventSub is recommended upstream for richer bots, but IRC remains documented and sufficient for this read-only overlay. |
| [Google native OAuth](https://developers.google.com/identity/protocols/oauth2/native-app) | Public native PKCE; Desktop loopback IP redirect, registered iOS custom scheme through an external browser host. Code-exchange client_secret is documented optional; iOS refresh explicitly does not use one. No Google TV/limited-input device grant is used for Windows/iPad. |
| [Google iOS sign-in](https://developers.google.com/identity/sign-in/ios/sign-in) | Native app URL registration/external authorization handling remains the host's responsibility. Package unit/integration tests do not verify native Google sign-in. |
| [YouTube broadcast list](https://developers.google.com/youtube/data/live/reference/rest/v3/liveBroadcasts/list) | Enumerate mine=true existing broadcasts, independently preserve each broadcast identity, liveChatId and boundStreamId, bound pagination, never create a broadcast implicitly. |
| [YouTube stream list](https://developers.google.com/youtube/data/live/reference/rest/v3/liveStreams/list) | Resolve the selected owned broadcast's bound stream, verify channel identity, read its RTMPS ingestion address and stream name. |
| [YouTube videos update](https://developers.google.com/youtube/data/reference/rest/v3/videos/update) | Read snippet first; verify connected channel ownership; update snippet.title while retaining categoryId/description/tags/default languages. Omitted mutable properties can be cleared, so never submit a title-only snippet. Google may reject title updates during a Title Test & Compare experiment. |
| [YouTube channel list](https://developers.google.com/youtube/data/reference/rest/v3/channels/list) | Resolve connected channel and statistics; retain hidden count state and rounded subscriber-count meaning. |
| [YouTube chat list](https://developers.google.com/youtube/data/live/reference/rest/v3/liveChatMessages/list) | Official liveChat/messages list cursor, pollingIntervalMillis, message and moderation details; optional polling explicitly consumes quota. Upstream now recommends streamList for push delivery. |
| [YouTube live chat resources](https://developers.google.com/youtube/data/live/reference/rest/v3/liveChatMessages) | Parse text/display messages, deletion and ban details, timestamps; plain text only and no chat persistence or writes. |
| [YouTube API errors](https://developers.google.com/youtube/data/live/docs/errors) | Distinguish liveStreamingNotEnabled, insufficientLivePermissions, unavailable/ended chat, quota exhaustion and rate limits without echoing provider response bodies. |

Runtime versions: Dart SDK >=3.12.0 <4.0.0 (tested Dart 3.14.0), `crypto 3.0.8`;
test dependency `test 1.32.0`. No native OAuth SDK is bundled by this package.
`dart:io` implements the real network transport. This package introduces no
service backend or third-party account credentials.

Remaining verification: registered app client IDs and consent/verification setup,
actual accepted Twitch redirects on both platforms, native external-browser
callbacks on physical Windows/iPad, Keychain/DPAPI persistence and rotation on
those targets, legitimate account eligibility, provider quota behavior during an
extended chat session, title changes in the actual provider UI, and actual
RTMPS/native overlay behavior. These require credentials/target hardware and are
not marked verified by local protocol tests.
