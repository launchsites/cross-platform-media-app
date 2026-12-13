# Shared application

Run from this directory with the Flutter SDK pinned in `../../scripts/toolchain.json`.

See the repository [development guide](../../DEVELOPMENT.md), [implementation status](../../IMPLEMENTATION_STATUS.md) and [user guide](../../USER_GUIDE.md). Windows and iPadOS native qualification is outstanding. This source is not an installer or signed IPA.

Use `flutter test --no-pub` from this package directory; invoking app tests from the workspace root omits app-specific native assets and shader bundles.
