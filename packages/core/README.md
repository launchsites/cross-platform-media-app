# Shared recording domain

The recording controller serializes commands and reconciles native engine state after ambiguous acknowledgements. Capture clocks, audio tracks and remote integrity evidence are typed metadata; elapsed UI time never substitutes for pipeline timestamps. Names and provider concepts do not determine recording identity.

## Optional clock observation

`NetworkClockProbe` is idle by default. Only call `measure(host, timeout:, cancellation:)` after explicit user opt-in and server selection. It sends one UDP request to the chosen host (port 123 unless specified), performs no retries or background polling, and never changes the system clock. Offline recording requires none of this.

The implementation was inspected against primary protocol specifications:

- [RFC 4330, sections 4–5](https://www.rfc-editor.org/rfc/rfc4330.html#section-5): SNTP header, timestamp exchange and response validation.
- [RFC 5905, sections 6–8](https://www.rfc-editor.org/rfc/rfc5905.html#section-8): NTP timestamp eras, packet fields, offset and round-trip calculations.

It uses T1 (local send), T2 (server receive), T3 (server transmit), T4 (local receive). Offset is `((T2-T1)+(T3-T4))/2`; network round-trip delay is `(T4-T1)-(T3-T2)`. The estimate's sign is the amount to **add** to local UTC to approximate the server clock. UTC samples retain microsecond representation; NTP era selection is anchored to local date and offsets over one day are rejected. A monotonic stopwatch detects large local wall-clock changes during the exchange.

The result records all four timestamps, observation time, actual server address, protocol version, stratum, offset, round trip and estimated uncertainty. Uncertainty includes half the measured round trip, advertised root dispersion/delay, server precision and a local timestamp margin. `isUsable` evaluates age, round trip and uncertainty against explicit thresholds; its default limits are 10 minutes, 250 ms and 100 ms.

This is unauthenticated SNTP. Matching source address/port and unpredictable originating timestamp bits reject unrelated responses but do not prove server identity or truthful time. Network asymmetry, malicious servers and OS scheduling can defeat the estimated uncertainty; it is a quality indicator, not a verified accuracy bound. No result is proof of frame-perfect cross-device synchronization. Preserve original UTC/monotonic metadata and observation provenance. Do not silently rewrite recording timestamps or promote an unmeasured clock to trusted confidence.

Packets must be ordinary 48-byte server responses (NTP v3/v4), synchronized leap state, stratum 1–15, matching originate timestamp, useful precision/dispersion and consistent receive/transmit ordering. Authenticated extensions, NTS, broadcast/control modes, kiss-of-death/unsynchronized replies and out-of-range measurements are refused. No service is configured by default. Timeouts cover DNS/bind/response; cancellation and every completion close the socket. Loopback tests exercise real UDP exchange, known offset, malformed packets, matching origin, timeout and cancellation. No public time service was contacted for tests.

## Diagnostic export

`redactDiagnostics(value, secrets:, privatePaths:)` recursively redacts known credential/personal/path field names, supplied exact secrets and sandbox paths. `DiagnosticRedactor.redactText` also strips common credential headers, stream URLs, login-code patterns and local paths. Depth, item and string limits bound untrusted logs; oversized values are omitted rather than exposing a truncated secret prefix.

Use this before writing an explicit user-selected diagnostic export. Continue to avoid placing credentials or recording content in logs in the first place. Pass the secure credential values and private storage prefixes already known to the exporting component; generic redaction cannot discover arbitrary unknown secrets. No diagnostics are transmitted automatically.
