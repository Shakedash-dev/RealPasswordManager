# RPM Keeper - design notes (M7)

## Plan

1. The approval screen is the product. It must answer: what is being released, to which computer, and what happens if I say yes.
2. Every label on a prompt comes from the phone's registry. Text from the host is only shown in a dashed "not verified" box, in quotes.
3. Number matching: the computer and the phone both show the same 2-digit code (derived from the Noise handshake hash and the request id). It defeats blind approval and MFA-fatigue spam.
4. Danger is shown through colour: cobalt for normal releases, red for delete, a night theme for secret display.
5. Prompts deny themselves after a timeout. Deny is always on the left and the same size as Approve.
6. Nothing secret is selectable or copyable on the phone. Seed phrases appear in a numbered grid with a "Hide now" button and a progress bar.

## Type and colour

- Red Hat Display for headings, Red Hat Text for body, Red Hat Mono for codes (all OFL, bundled in `apps/keeper/assets/fonts`).
- One accent colour, cobalt `#2D4BF0`, with tonal surfaces. Red is reserved for destructive actions.
- Large key-tag card for the entry name, so the user reads the name before anything else.

## Research

- [CISA - Implementing number matching in MFA apps](https://www.cisa.gov/sites/default/files/publications/fact-sheet-implement-number-matching-in-mfa-applications-508c.pdf)
- [Microsoft - How number matching works in MFA push notifications](https://learn.microsoft.com/en-us/entra/identity/authentication/how-to-mfa-number-match)
- [Ping Identity - Prevent fraudsters from using MFA fatigue](https://www.pingidentity.com/en/resources/blog/post/prevent-fraudsters-mfa-fatigue.html)
- [Authsignal - Push authentication best practices, and why number matching alone is not enough](https://authsignal.com/blog/articles/push-authentication-best-practices-and-why-number-matching-alone-is-not-enough)
- [Google Design - Expressive design research](https://design.google/library/expressive-material-design-google-research)

## Screens

Rendered by `flutter test --update-goldens test/screens_test.dart` (fixture data, no device).

| Home | Approve | Approve (dark) | Delete |
|---|---|---|---|
| ![](screens/home.png) | ![](screens/approval.png) | ![](screens/approval_dark.png) | ![](screens/delete.png) |

| Seed phrase | Pair | Activity |
|---|---|---|
| ![](screens/seed.png) | ![](screens/pair.png) | ![](screens/activity.png) |

## Not verified

These are widget renders. They were not checked on a real phone: system font scaling, the biometric sheet over the approval screen, full-screen intents on the lock screen, and FLAG_SECURE behaviour.
