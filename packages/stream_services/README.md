# Streaming service accounts

`studio_stream_services` implements explicit, local public-client connections to
Twitch and YouTube. It uses the official HTTPS OAuth/API endpoints and Twitch's
official read-only IRC WebSocket interface. It does not host a backend, start a
livestream, create a channel/broadcast, change broadcast privacy, send chat, or
change a local recording. Construction makes no network requests.

Implemented and covered by local HTTP/WebSocket integration tests:

- Authorization-code PKCE with a secure random state/verifier, SHA-256 challenge,
  exact callback-origin/path matching, bounded lifetime, and single-use callbacks.
- Public-client token exchange without an embedded client secret, secure-store
  callbacks, serialized refresh-token rotation, session restoration, revocation,
  logout/write race protection, cancellation, bounded HTTP requests, and disposal.
- Twitch validation on restoration and every hour while running. Call
  `validateSession()` after foreground resumption, since iPad timers can suspend.
- Official title updates, existing broadcast enumeration, read-only ingest-key
  retrieval, explicit permission/eligibility failures, and subscriber/viewer
  counters. YouTube title updates preserve other writable snippet properties.
- YouTube live-chat pages/cursors and server-directed polling intervals, plus
  Twitch read-only WebSocket chat, PING/PONG, message deletion and user moderation
  events. Streams stop with a visible safe error after a connection failure;
  the application may offer a bounded Retry action.

These tests establish request, response, persistence and lifecycle behavior. No
real account, service-console registration, native authorization session,
subscription eligibility, or live broadcast has been verified in this Linux
environment. External account and target-device verification remains required.

## Required application configuration

Register application-specific public client IDs before enabling a Connect action.
IDs are public configuration, not personal credentials. Register separate Google
Desktop and iOS clients, enable YouTube Data API v3, configure the OAuth consent
screen, and complete any required sensitive-scope verification. Google test-mode
user restrictions, token lifetimes, quota, channel creation and live-streaming
eligibility remain provider-controlled.

Register Twitch as a **Public** client. Its current official PKCE flow explicitly
supports desktop/mobile public clients without a client secret. Public refresh
tokens currently expire 30 days after generation; an expired/revoked grant asks
the user to connect again. Redirect URLs must exactly match console registration.

For Windows, open the authorization URL in the system browser and receive the
callback through a loopback IP HTTP listener. This package accepts explicit
`127.0.0.1`/`::1` ports only. Google's Desktop client supports an ephemeral port;
Twitch's exact registered callback normally needs a configured fixed port. Bind
the listener before launching the browser, enforce a deadline, and close it on
cancel/completion. A port conflict is an actionable failure, not a fallback to an
untrusted listener.

For iPadOS, use the registered iOS custom callback scheme and an external browser
authorization session, such as `ASWebAuthenticationSession`. Configure the URL
scheme in the native application's Info.plist and use Google's registered iOS
client/reversed-client-ID scheme. Do not use an embedded web view or a desktop
loopback redirect on iOS. Google's TV/limited-input device flow is not used.
The package validates the custom-scheme callback shape, but that does not prove
Twitch's developer console accepts a chosen scheme. Console acceptance and a
physical OAuth round trip must be recorded before advertising Twitch iPad sign-in
as verified. Use an approved registered redirect strategy if the console refuses
the proposed custom scheme.

## Application integration

```dart
final service = StreamServiceClient(
  config: StreamServiceConfig(
    platform: StreamPlatform.youtube,
    clientId: configuredPublicClientId,
    clientPlatform: OAuthClientPlatform.desktop,
    manageBroadcasts: true,
    readChat: false,
    readSubscribers: false,
    readStreamKey: false,
  ),
  tokenStore: platformSecureStore,
);
final attempt = service.beginAuthorization(actualRegisteredRedirectUri);
// The app owns the system-browser/native authorization session and its cancel UI.
final callbackUri = await externalBrowser.authorize(attempt.authorizationUri);
final account = await service.completeAuthorization(attempt, callbackUri);
```

Implement `StreamTokenStore.read/write/delete` using Keychain on iPad and Windows
credential protection. Writes must atomically replace the complete value. The
package serializes writes/deletion and stores rotated refresh credentials before
using them. No token store backed by plaintext settings or metadata SQLite is
provided. Never log the stored JSON, HTTP headers/body, callback URL, authorization
code, stream key, verifier, or chat payloads. Public exceptions contain fixed safe
messages/codes and optional status/retry interval; raw provider messages are not
exposed. Secret-bearing objects use redacted string representations.

Subscribe to `accountChanges` with an `onError` handler for hourly validation and
account changes. Restore optional accounts separately from the offline recording
startup path; an unavailable account must not prevent local recording.

`ServiceCancellation` cancels active requests, chat sockets and interval waits.
`dispose()` closes account clients/chat and hourly timers, retaining saved session
credentials for the next launch. `logout()` revokes remotely where possible and
removes local credentials even if the revocation network request fails. A failed
remote revocation is still reported; the user may remove the app grant in their
provider's account settings. None of these methods stops native RTMP output.

Optional scopes are requested only when enabled. Reconnect after enabling a
feature whose scope was not previously granted. Twitch uses
`channel:manage:broadcast`, `chat:read`, `channel:read:subscriptions`, and
`channel:read:stream_key` for the corresponding flags. Google requires the broader
documented `youtube.force-ssl` scope for title updates, or `youtube.readonly` when
management is disabled; it has no narrow stream-title-only scope.

Choose an existing `ServiceBroadcast` explicitly. `ingest(broadcastId: ...)`
retrieves its existing secure destination and key when stream-key access is
enabled; it never creates or starts a broadcast. YouTube's RTMPS address comes
from `liveStreams.cdn.ingestionInfo.rtmpsIngestionAddress`. Twitch supplies its
authorized stream key, and the application separately chooses its official
configured ingest endpoint. The native engine stores these secrets securely.

`checkEligibility()` reports what the API actually established. A returned key or
configured broadcast is not a guarantee that a platform will accept a stream.
Account setup, 2FA, waiting periods, disabled live streaming and provider rules
cannot be bypassed. YouTube's API often requires a broadcast/stream to be set up
first in YouTube Studio. Custom RTMP destinations do not use this package and
must not display unsupported title/account controls.

## Overlays and rate control

`counters()` returns a measurement time and nullable counts. Hidden/unavailable
counts stay null, rather than becoming zero. YouTube subscriber counts are marked
rounded and are never presented as precise instantaneous totals. Twitch's
subscriber API requires the connected broadcaster's permission/eligibility.

`watchChat(channelOrLiveChatId: ...)` returns message and moderation events. The
app must remove deleted messages/authors and clear overlays on `clearChat`;
display received strings as plain text. Twitch limits this connection to the
connected user's channel and sends no PRIVMSG/chat messages. YouTube requires the
explicitly selected broadcast's `liveChatId`; it carries page cursors, waits at
least the server's `pollingIntervalMillis`, and bounds deduplication memory.
The newer YouTube `streamList` push API is recommended upstream for large-scale
chat clients; this implementation uses the still-documented list method with its
5-unit per-call quota cost and correct polling interval. Keep chat optional and
stop polling when the overlay/account is inactive. Do not assume the default API
quota permits an unlimited live-chat session. No hidden retries expend quota.

HTTP 429/Retry-After/Twitch reset headers produce a bounded retry interval and
block early repeated requests. Quota exhaustion, unavailable chat, unauthorized
accounts and streaming restrictions produce distinct safe codes. Requests do not
follow redirects with bearer credentials, response bodies are limited to 1 MiB,
and timeouts/cancellation close their network clients.

## Tests and dependencies

Run from this directory:

```sh
dart run test test --reporter expanded
dart analyze lib test
```

Tests route the production IO HTTP transport to actual local HTTP servers using a
test-zone `HttpOverrides`; no service endpoint substitution exists in production.
Chat tests use an injected connector to an actual local WebSocket server. No
external account or personal credential is used. Dart `dart:io` supplies the HTTP
and WebSocket implementations; the sole runtime package dependency is
`crypto 3.0.8`. Tests pin `test 1.32.0`.

See [UPSTREAM_REVIEW.md](UPSTREAM_REVIEW.md) for the exact official references and
the outstanding credential/native/provider acceptance checks.
