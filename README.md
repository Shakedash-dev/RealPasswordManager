# RPM - Real Password Manager
Password managers are supposed to protect you. They don't. RPM does.

## What's here

- `apps/keeper` - the Android app. It holds one hardware key per secret and asks for your fingerprint for each use.
- `apps/desktop` - the desktop app (Linux; Windows and macOS builds from CI).
- `apps/host` - the `realpm` command line tool, same store as the desktop app.
- `packages/rpm_core` - protocol and crypto, `packages/rpm_ui` - shared design.
- `docs/ARCHITECTURE.md` - how it works and what it protects against.
