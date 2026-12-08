# RPM Keeper (Android)

The phone half of RPM. Holds one Android Keystore key per secret (it wraps and
unwraps each secret's key; the computer encrypts and decrypts), answers
requests from paired computers through an encrypted relay (Noise IK over
ntfy pub/sub, any network), and asks for your
biometric for every single key operation.

## Build

```bash
flutter pub get
flutter analyze
flutter test
flutter build apk --release --split-per-abi   # signed with debug keys for now
```

minSdk 30 (Android 11). Install: `adb install -r build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`.
(The fat APK is ~69 MB because the bundled ML Kit QR model ships for three ABIs; arm64 alone is ~27 MB.)

## Layout

- `lib/keeper_controller.dart`: owns the rpm_core `Keeper`, the relay subscription (`RelayKeeperListener`), the
  relay URL (`relay.txt`), state persistence.
- `lib/platform/android.dart`: `AndroidKeystoreVault` (per-entry keys) and the OS bridge, both over method channels.
- `lib/ui/phrase_screen.dart`: first-run recovery phrase (create: show once, copy allowed, check 3 words; or restore on a
  replacement phone). Nothing else in the app is reachable until it is done.
- `lib/ui/`: approval, phone-only secret display (FLAG_SECURE, auto-hide), pairing (QR scan via mobile_scanner, or typed code), policies.
- `android/.../RpmApplication.kt`: owns the Flutter engine, so the relay subscription survives without an activity.
- `KeystoreBridge.kt`: AES-256-GCM, StrongBox if present, `setUserAuthenticationParameters(0, BIOMETRIC_STRONG)`,
  invalidated on biometric enrollment, unlocked-device-only. BiometricPrompt + CryptoObject per seal/open.
- `KeeperService.kt`: foreground service (`specialUse`), Wi-Fi lock, request notifications with a full-screen intent.

## Verified in CI / sandbox

- Dart logic: controller init, wrapped static key, persistence across restart, pairing + create + reveal through
  an in-memory relay, switching to a self-hosted relay from the QR, relay errors surfaced on the status line,
  phone-side policy change and delete (`test/controller_test.dart`).
- Recovery phrase: setup gate, only the public key stored, phrase wiped, typo errors, restore session and
  Finish (`test/controller_test.dart`, `test/screens_test.dart`, `test/ui_test.dart`). Full lost-phone and
  lost-computer flows end to end in `apps/host/test/e2e_test.dart`.
- Pair screen with a fake camera: scan, typed code, bad code, leaving cancels (`test/screens_test.dart`).
- The same relay code against the real ntfy.sh from the sandbox (`packages/rpm_core`, `-t live`): pairing about
  3 s, create + reveal about 3 s. Some runs failed with ntfy.sh's daily quota for the sandbox IP.
- UI: approval screen wording (registry label as title, host text boxed as unverified), approve/deny/timeout,
  biometric-fail path, secure-window toggling, seed grid, auto-hide (`test/ui_test.dart`).
- Kotlin compiles, Android lint passes with 0 errors, and debug + release APKs build.

## NOT verified (needs a real phone)

- Keystore key generation with these parameters, StrongBox fallback, per-use auth actually being enforced.
- BiometricPrompt + CryptoObject flow, the `biometric+pin` two-prompt flow, key invalidation on enrollment.
- Full-screen intent behaviour (Android 14+ may require the user to allow it), notification permission flow.
- The relay stream staying open under Doze and OEM battery savers (Samsung especially). If requests stop
  arriving when the phone is idle, set the app's battery usage to "Unrestricted".
- FLAG_SECURE actually blocking screenshots/recents on the phone-only secret screen (the phrase screens allow them).
- Camera scanning (mobile_scanner / ML Kit) and the CAMERA permission prompt.
- ntfy.sh quota from a real phone and home IP. If the status line says the relay refused a reply, that is it.
