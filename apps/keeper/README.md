# RPS Keeper (Android)

The phone half of RPS. Holds one Android Keystore key per secret, answers
requests from paired computers over the LAN (Noise IK), and asks for your
biometric for every single key operation.

## Build

```bash
flutter pub get
flutter analyze
flutter test
flutter build apk --release   # signed with debug keys for now
```

minSdk 30 (Android 11). Install: `adb install build/app/outputs/flutter-apk/app-release.apk`.

## Layout

- `lib/keeper_controller.dart`: owns the rps_core `Keeper`, the TCP listener (port 7787), state persistence.
- `lib/platform/android.dart`: `AndroidKeystoreVault` (per-entry keys) and the OS bridge, both over method channels.
- `lib/ui/`: approval, phone-only secret display (FLAG_SECURE, auto-hide), on-phone input, pairing QR, policies.
- `android/.../RpsApplication.kt`: owns the Flutter engine, so the listener survives without an activity.
- `KeystoreBridge.kt`: AES-256-GCM, StrongBox if present, `setUserAuthenticationParameters(0, BIOMETRIC_STRONG)`,
  invalidated on biometric enrollment, unlocked-device-only. BiometricPrompt + CryptoObject per seal/open.
- `KeeperService.kt`: foreground service (`specialUse`), Wi-Fi lock, request notifications with a full-screen intent.

## Verified in CI / sandbox

- Dart logic: controller init, wrapped static key, persistence across restart, pairing + create + reveal over
  real TCP, phone-side policy change and delete (`test/controller_test.dart`).
- UI: approval screen wording (registry label as title, host text boxed as unverified), approve/deny/timeout,
  biometric-fail path, secure-window toggling, seed grid, auto-hide, on-phone input (`test/ui_test.dart`).
- Kotlin compiles, Android lint passes with 0 errors, and debug + release APKs build.

## NOT verified (needs a real phone)

- Keystore key generation with these parameters, StrongBox fallback, per-use auth actually being enforced.
- BiometricPrompt + CryptoObject flow, the `biometric+pin` two-prompt flow, key invalidation on enrollment.
- Full-screen intent behaviour (Android 14+ may require the user to allow it), notification permission flow.
- Foreground service + Wi-Fi lock surviving Doze and OEM battery savers. If the phone drops off the LAN when
  idle, set "Unrestricted" battery for the app.
- LAN address detection on real Wi-Fi.
