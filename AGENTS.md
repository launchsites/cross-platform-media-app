# Contributor instructions

This is an unfinished native Windows/iPadOS application. Do not represent buildable source, test doubles, or Linux checks as verified target-device functionality.

- Keep display branding in branding/brand.json, generated with scripts/apply_branding.py.
- Keep native media implementations out of Flutter widgets. Fail explicitly for unavailable capabilities.
- Never delete original footage automatically. Publish only closed, validated files.
- No credentials, recording content, or private identities in logs or fixtures.
- Pin dependencies, inspect upstream API sources, and record evidence in docs/UPSTREAM_REVIEW.md.
- Run relevant Dart tests/analyzers plus media fixture checks. Windows and Xcode builds require their target toolchains.
- IMPLEMENTATION_STATUS.md is the source of truth for feature readiness. Physical and editor checks must have recorded evidence before being called verified.
- Packages may not depend on the app. Avoid cycles. Mock implementations belong only in tests.
