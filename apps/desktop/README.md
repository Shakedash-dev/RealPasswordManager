# RPS desktop

Your secrets, encrypted on this computer, unlocked one at a time by your phone.
Same store and same code (`RpsHost`) as the `rps` CLI, so pair once and use both.

## Run

Linux build dependencies (Debian/Ubuntu):

```bash
sudo apt-get install -y ninja-build libgtk-3-dev clang cmake pkg-config
```

```bash
flutter build linux --release
```

```bash
build/linux/x64/release/bundle/rps-desktop
```

The store is `$RPS_HOME`, else `$XDG_DATA_HOME/rps`, else `~/.local/share/rps`.
Windows and macOS builds come from CI (`.github/workflows/ci.yml`, artifacts
`rps-windows`, `rps-macos`). They compile there but have not been run.

## Try it without a phone

`apps/host/tool/demo_phone.dart` is a simulated phone (development only, keys
in memory, approves everything after 1.5 s):

```bash
cd ../host && RPS_HOME=/tmp/rps-demo dart run tool/demo_phone.dart --samples
```

```bash
RPS_HOME=/tmp/rps-demo build/linux/x64/release/bundle/rps-desktop
```

## Tests

```bash
flutter test
```

Controller and UI tests run against a real software keeper over a local relay.
`flutter test --update-goldens test/screens_test.dart` renders review
screenshots into `test/goldens/`.

Shortcuts: Ctrl+F search, Ctrl+N new secret.
