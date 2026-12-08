# RPM - Real Password Manager
Password managers are supposed to protect you. They don't. RPM does.

## What's here

- `apps/keeper` - the Android app. It holds one hardware key per secret and asks for your fingerprint for each use.
- `apps/desktop` - the desktop app (Linux; Windows and macOS builds from CI).
- `apps/host` - the `realpm` command line tool, same store as the desktop app.
- `packages/rpm_core` - protocol and crypto, `packages/rpm_ui` - shared design.
- `docs/ARCHITECTURE.md` - how it works and what it protects against.

## Install

Phone: install `rpm-keeper.apk` (from the CI artifacts or a release). After pairing, open the "Works with the screen
off" card on the home screen and allow both items (battery and full-screen alerts), or requests only show up once you
turn the screen on.

Ubuntu / Debian (desktop app + `realpm`, with start-menu entry and icon):

```bash
sudo apt install ./realpm_0.1.2_amd64.deb
```

Any Linux, no root (installs to `~/.local`):

```bash
tar xzf rpm-linux-x64.tar.gz && ./rpm/install.sh
```

Then open "RPM" from the app menu, or run `realpm pair`. Uninstall: `sudo apt remove realpm`, or
`./rpm/install.sh --remove`. Phone and computer must run the same version: the protocol changed in Dec 2026
(number pick, session ratchet), so update both together. Existing pairings keep working.
