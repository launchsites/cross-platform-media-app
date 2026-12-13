# Security and privacy

This is development source. A complete product security review and target-platform release validation have not been completed. Do not distribute it as a hardened consumer recorder yet.

## Intended defaults

Local-first operation requires no server or account. There is no application-added advertising, default analytics or hidden telemetry. Explicitly connected Telegram channel views support the service's actual official Sponsored/Recommended responses; that is disclosed separately from application monetization. Sharing requires an explicit workspace destination and user opt-in. A remembered source must be resolved by identity; unavailable equipment must not silently switch to another camera or microphone. Recording and livestream indicators must remain visible.

Never automatically delete original footage after transfer completion. Local deletion and remote deletion must be distinct, and destructive remote actions require confirmation. Third-party services are not guaranteed permanent backups.

## Trust boundaries

Treat received metadata, filenames, remote messages and filesystem contents as untrusted. Validate schema versions, bounds, identities, relative paths and integrity before indexing or exporting. Filesystem paths must remain inside the intended destination; direct and ancestor symlink cases require tests. Do not pass filenames through a command shell. The media processor uses native process argument arrays; production executable paths must come from verified packaging.

Remote index entries are bound to the explicitly selected provider; incoming workspace identifiers do not choose the sharing destination. Download jobs persist their selected remote metadata and reject changed references rather than silently substituting content. Media validation and SQLite publication happen separately from transfer completion; a corrupt import must not prevent other jobs progressing.

Personal-account TDLib validates the selected private destination and posting rights on operations, bounds history/JSON, confirms actual message delivery and reconciles ambiguous sends before retrying. It does not use remote deletion to cancel a raced upload. Official clients can retrieve ordinary uploaded files without this application. Index reconstruction never expands synchronization to unrelated channels. Account/channel content is untrusted; views and link taps must reflect actual visible user interaction.

OAuth uses a public native PKCE client with per-attempt state/verifier, exact callback validation and a bounded lifetime. Windows binds loopback before opening the browser; iPad uses an external native authorization session. Optional scopes, official eligibility and registered redirect acceptance are not bypassed. Chat is bounded plain text; no remote message becomes executable overlay code. User-selected HTTPS browser layers are an external-network boundary and may contain secret-bearing URLs: persist only opaque secure-store references in normal settings, keep resolved addresses out of diagnostics, and never grant page microphone/camera access implicitly.

A local-folder provider assumes the user has authorised access to that folder. A hostile same-user process or privileged filesystem actor can mutate paths during an operation; path checks alone are not an isolation boundary. Network shares also have permission, availability and durability properties outside this application. Native security-scoped bookmarks and Files permissions remain necessary for arbitrary iPad folder access.

## Credentials

Apple credentials belong in Keychain; Windows secrets require OS protection. The Apple plugin includes Keychain operations and the managed OBS script stores the canonical WebSocket credential using current-user DPAPI. OBS itself requires a plaintext secret in its configuration; its managed directory is restricted with ACLs. Validate those ACLs and Windows firewall policy on the actual target machine. Do not call the listener safe merely because the application connects through `127.0.0.1`.

Do not log authorization codes, passwords, stream keys, account sessions, OAuth callback URLs, PKCE verifiers or raw secret-bearing configuration. Tokens/stream credentials use native secure storage and diagnostics apply an actual redactor; both need target validation. TDLib stores a random database-encryption key in Keychain/DPAPI, owns the private session directory and suppresses native file/stderr logging. A missing encryption key does not authorize replacing an existing session.

Distributors supply legitimate application IDs through private build configuration, not Git. Nonempty registered inputs must resolve outside the checkout; the preparation helper refuses them inside the source tree. Generated defines/native framework inputs are excluded from source distribution and bound by hashes in Apple qualification receipts without logging account values. Public OAuth client IDs are not personal secrets and public clients embed no OAuth client secret. Telegram application API configuration can be recovered from a distributed client; it is not a boundary protecting a user's session. Personal account credentials/tokens are never build inputs. Real secure-store/session permissions, logout and archive/source exclusions still require target verification.

## Dependency distribution

Use upstream HTTPS sources, pin exact releases and verify published checksums or signatures. OBS and native TDLib/OpenSSL build inputs are pinned; target build/linking and package qualification remain unverified. FFmpeg release provisioning still requires a reviewed supplied binary/source manifest. No updater may silently replace tested dependencies with “latest”. Preserve corresponding source, notices and build configuration for redistributed native dependencies. Native payload validators must reject a Telegram-enabled build missing its exact runtime or receipts.

## Reporting

A public vulnerability-reporting contact and repository URL have not been configured. Before publication, add the maintainer's private reporting route and response policy here and in the central branding/repository metadata. Do not publish real capture files or credentials in a report; use synthetic fixtures and redacted diagnostics.

## Release review gates

Validate: native permission descriptions; selected source safety; secure-store behavior and account logout; OBS local isolation; archive and media path handling; diagnostic redaction; installer/update integrity; destructive-action confirmation; corrupted metadata handling; and dependency licences. The current automated tests cover only the specific cases described in [TESTING.md](TESTING.md).
