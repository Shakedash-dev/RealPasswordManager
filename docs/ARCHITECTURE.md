# RPM - Architecture

Goal: an infostealer on the **host** (laptop) must not get your vault by waiting for you to unlock it.
Model: secrets are ciphertext on the host. Keys live on the **keeper** (phone) and each secret needs its own
user-approved key operation. Attacker needs both devices, and gets only what you reveal while they are watching.
Encryption and decryption happen on the device that uses the secret, normally the host: the host types the secret,
encrypts it, and later decrypts it. The phone only wraps and unwraps a per-secret key and never sees host-released
secrets (owner's decision, Dec 2026; before that the phone encrypted and decrypted).

Name: RPM, Real Password Manager (owner's decision, Dec 2026; earlier drafts said RPS). The command-line tool is
`realpm`, because `rpm` is the system package manager on Red Hat-family Linux. The rename covers the protocol and
crypto labels, file formats, store folder and app ids too, so installs and data from before it are not compatible.

## 1. Threat model

| Attacker | Gets | Verdict |
|---|---|---|
| Smash-and-grab stealer on host (copies the files and leaves) | Ciphertext blobs + metadata index. The computer key is in the login keyring, not in the folder, where a keyring exists | Blocked if the key was in the keyring. If it was in the file (no keyring), the copy can open at most one session before the session ratchet blocks both copies (section 5); it still needs a fingerprint and the number pick for every secret |
| Same-user malware that also reads the unlocked keyring | The computer key | Not blocked by the keyring. The ratchet detects a copy used from another machine and blocks the computer; malware staying on the real computer is the RAT row |
| Resident malware on host (RAT), long window | Every secret revealed during the window, plus the ability to request reveals | Reduced, not blocked |
| Stolen phone, locked | Nothing (Keystore / Secure Enclave keys need biometric per use) | Blocked |
| Stolen phone + host | Entries the attacker can biometric-approve | Needs your biometric |
| Malware inside the keeper app on the phone | DEKs unwrapped while it is there, never the blobs (they live on the host), never host-released plaintext. Does see TOTP seeds and `phone_only` secrets when used (decrypted on the phone) | Blocked without the host's blobs |
| Relay operator / network attacker | Ciphertext, timing, IP addresses, sizes. Can drop or delay messages | Cannot read or forge (Noise end to end). Can deny service |
| Malicious host asks phone to reveal entry X while UI shows Y | Phone shows label from its OWN registry, not host text | Blocked |

| Recovery phrase alone, or a host backup alone | Nothing. A secret needs (phone OR phrase) AND (host OR host backup) | Blocked |
| Recovery phrase + host or host backup | Everything recoverable | How the phrase is stored is the owner's call; offline paper is safest |

Explicit non-goals (v1): cloud backup, defending against a RAT you actively feed, host-side metadata privacy
(labels/URLs in the index are plaintext). (iOS was a non-goal until Dec 2026; see section 5.)

Known residual risks (accepted, documented):
1. Plaintext exists on the host at the moment of use (autofill, clipboard, file write). Unavoidable for passwords.
2. Confused deputy: a RAT can request a reveal at a moment you expect a prompt. Mitigations: label from phone registry,
   requester name shown, per-entry rate limit, audit log, "phone-only" release policy for high-value entries.
3. Recovery (section 8) is 2-of-4: (phone OR recovery phrase) AND (host OR host backup). Phrase + backup = everything.
   During a restore, the new host supplies each entry's label, type and release policy and could downgrade them
   (e.g. drop `phone_only`); the phone shows them on each restore prompt for the user to check.
4. Keeper must be reachable: an Android foreground service keeps a subscription to the relay open (section 5).
   If the relay is down or the OS kills the subscription, requests fail until it is back. Relay sees metadata.

## 2. Components

```
packages/rpm_core     pure Dart. Formats, envelope crypto, Noise, protocol, keeper logic. No I/O of its own.
packages/rpm_ui       shared Flutter design: theme (cobalt, Red Hat fonts), widgets, Split Key logo.
apps/host             local store + `RpmHost` (every host operation) + the `realpm` CLI on top of it.
apps/desktop          Flutter desktop app (Linux, Windows, macOS) on the same `RpmHost`.
apps/keeper           Flutter (Android and iPhone). UI, pairing, approval, Keystore / Secure Enclave bridge.
docs/                 this file
```

Keeper logic (registry, policies, request handling) lives in `rpm_core` behind a `KeyVault` interface so it is
testable without a phone. Android supplies `AndroidKeystoreVault` (Kotlin platform channel). Tests use `SoftwareVault`.

## 3. Key hierarchy

```
Android Keystore key  K_e   one per entry, AES-256-GCM, non-exportable, StrongBox if present,
                            setUserAuthenticationRequired, per-use (timeout 0), invalidated on new biometric enroll
iPhone instead:       one Secure Enclave P-256 key per entry, non-exportable, biometryCurrentSet (Face ID /
                      Touch ID on every open, invalidated on new enrollment), +devicePasscode for biometric+pin.
                      Wrap = ECIES (X9.63 SHA-256, AES-GCM) of SHA-256(AAD) || DEK to its public key; open checks
                      the hash, so the AAD is bound as with GCM. The phone asks for Face ID before wrapping too.
DEK                   random 256-bit per entry, wrapped by K_e (AAD = entry_id || version)
payload               encrypted with DEK, chunked STREAM construction (XChaCha20-Poly1305), 64 KiB chunks
```

Why envelope: Keystore GCM cannot stream large files, and one biometric auth covers exactly one `K_e` operation. The
host makes the DEK and encrypts the payload; the keeper wraps the DEK with `K_e`. To read, the keeper unwraps the DEK
after approval and returns it; the host decrypts. Only the blob header (wrapped DEK) travels to the phone, so a 2 GB
file costs the same relay traffic as a password. A DEK opens exactly one blob, so releasing it to the host exposes no
more than releasing that blob's plaintext.
Exceptions, decrypted on the phone: TOTP seeds (the phone computes codes; the seed is never released) and
`phone_only` entries or `realpm show --show-on-phone` (shown on the phone, nothing returned).

No master key exists on any device. The offline recovery phrase can open every DEK when combined with the host blobs (section 8).

## 4. Blob format (`.rpmblob`, stored on host)

```
magic "RPM1" | version u8 | entry_id 16B | type u8 | chunk_size u32 | wrapped_dek (len-prefixed)
| [recovery_wrap (len-prefixed, optional)] | chunks...
```
- Header is authenticated: header bytes are AAD of every chunk (blocks swapping/truncating/reordering).
- Chunk nonce = 24B: 16B random stream prefix + u64 counter; last chunk flagged (truncation detection).
- Host cannot swap blobs between entries: `entry_id` in AAD and `K_e` differs per entry.

## 5. Transport and pairing

Revised after the first device test (user decision): the devices never connect to each other directly. Both keep an
outbound connection to an untrusted relay, so it works on any network (office Wi-Fi with client isolation, mobile
data, after restarts) with no addresses and no re-pairing.

- **Relay**: an ntfy-compatible pub/sub server, default `https://ntfy.sh` (free, no account), configurable so it can
  be self-hosted. The relay is a dumb pipe: it carries the same Noise messages as before and sees only ciphertext.
- **Noise is unchanged**: Noise_IK_25519_ChaChaPoly_SHA256 for sessions, IKpsk2 for pairing. Freshness (nonces,
  ephemeral keys), forward secrecy and host authentication come from Noise, not from the relay.
- **Topics**: per paired host, two random 128-bit topic names (host->keeper, keeper->host), chosen by the host and
  sent inside the encrypted `pair_hello`, then stored on both sides. Knowing a topic lets someone read ciphertext or post junk; junk from an unknown host static is
  dropped before any prompt, as before.
- **Sessions over the relay**: every relay message carries `{sid, seq, data}`. `sid` is random per `realpm` invocation, so
  several commands can run at once; `seq` orders chunks. Frames are split to fit the relay's message limit.
- **Pairing** (once): `realpm pair` prints a QR in the terminal = `{host_pub, one-time 32B psk, relay, pair_topic, name}`
  plus the same as a 16-character code for phones without a working camera. The phone scans it (or the user types
  the code) and posts its keeper public key to `pair_topic`. The host then runs IKpsk2 to that key with the psk; a
  relay that swapped the key cannot finish msg2 without the psk. The user confirms the computer's name and 2-digit
  confirms the computer's name on the phone. Single use, 2-minute TTL, 5 attempts.
- Later sessions: plain IK over the host's topics. Keeper rejects unknown host statics before any application data.
- **Large files**: the free relay rate-limits and caps message size, so v1 over ntfy.sh is meant for passwords, notes,
  TOTP and small files (limit in PROTOCOL.md). Big files need a self-hosted relay or a later attachment path.
- The direct-TCP transport stays in the code as a test and development transport only.

### Number pick (owner's decision, Dec 2026)

The old 2-digit match code was derived from the handshake, so a host-side attacker could compute it and show the
same number. Now, for every add, view (unwrap, show on phone, TOTP) and delete, the **phone** draws a random 2-digit
number (bias-free), sends it to the computer inside the encrypted session, and the computer shows it. The phone
offers it among two other distinct random numbers, in random order (as Google sign-in does). The user taps the one
the computer shows, then approves with the fingerprint; nothing is typed. One try: a wrong tap or cancel = denied,
audited as `code:wrong`. A request injected by other software on the computer has its own number, which is not
the one on the user's screen. Accepted weakness: a user who taps without looking passes 1 time in 3 (the owner
chose this over typing a 4-digit code). A RAT on the computer sees the number too, so it does not stop a RAT
(section 1). Pairing, restore and add_recovery do not ask for it (pairing has its own 80-bit code; the other two are
explicit maintenance flows).

### Session ratchet (copied computer files)

Every session's first request carries `tok`, the phone's answer carries `next` (16 random bytes); the computer
stores it in `session.json` and sends it next time. The phone keeps the current token plus up to 4 recent pending
ones (two local apps racing, a lost reply). A token older than that, or none once the ratchet started, means two
machines hold the same key: the host is marked `cloned`, both copies are refused before any prompt, and the phone
shows it. Re-presenting the current token is allowed so a lost reply cannot lock out the real computer; so after
the files are copied, the copy and the real computer can each get through about once before one falls behind and
is caught. Unblocking = remove the computer on the phone and pair again.

The computer key itself goes into the OS keyring when one is available; host.json then only names the entry:
the Secret Service login keyring (`secret-tool`) on Linux, the login keychain on macOS (Security.framework, so the
sandboxed app can use it too), and on Windows a DPAPI-sealed copy in `host.key` (bound to the Windows user on that
machine; a copy of the file opens nowhere else). An older host.json with the key is moved into the keyring on first use.
`RPM_KEYRING=0` keeps it in the file. The ratchet state is persisted on the phone, so restarting the app does not
reset it.

Limits (owner's decision, Dec 2026): no lockout after denied requests, and at most 100 prompts per computer per
minute (was 10 a minute plus a 5-minute pause after 3 denials). The lockout code stays, off by default.

### iPhone (owner's request, Dec 2026)

The keeper app also runs on iPhone. iOS does not let an app keep a connection open in the background, and push
notifications would need an Apple developer account and a push service (not set up yet). So an iPhone only
listens while RPM is open, and the protocol catches up (PROTOCOL.md, "Phones that wake on open"):
- The phone tells the computer at pairing and ping (`wake: open`). The computer then has the relay cache its
  messages to the phone, waits up to 80 s instead of 15 s, and asks the user to open RPM on the phone (CLI line,
  desktop overlay). When the app opens it subscribes with `since` = 90 s back and answers the waiting request.
- It skips relay ids it has handled (persisted) and anything older than 90 s, so no request is handled twice
  and none after the computer gave up.
- Same keys model as Android, on the Secure Enclave (section 3). The app is hidden in the app switcher on secret
  screens (Android: FLAG_SECURE). Files are in Application Support, excluded from backup (the enclave keys they
  refer to never leave the phone).
- Later, with an Apple developer account: push notifications ("Request from work-laptop") so the phone does not
  have to be opened first. The catch-up path stays and serves the tap on the notification.

### Speed

Measured problem: a command took about 10 relay round trips. Changes:
- The first request rides inside the Noise msg1 payload ("early data") for ping, unwrap, reveal, totp, delete and
  add_recovery (max 32 KB). It carries the computer's clock (`ts`); the phone keeps the msg1 ephemerals it has seen
  for 10 minutes and refuses early data outside +-5 minutes or seen before (`early_refused`, the computer then
  sends the request again inside the session). So a recorded msg1 cannot trigger a prompt again, with one gap: the cache is in memory,
  so in the 5 minutes after the app restarts a recording could raise one unwanted prompt. The attacker cannot read
  the code or the answer (no ephemeral private key), so the user cannot complete it. wrap stays in-session.
- Relay publishes are sent in parallel, the relay connection is warmed up, the desktop app keeps one subscription
  open, and session closes happen after the answer is shown instead of before.
- Modelled with a simulated relay (tests): CLI 10.3 -> 5.2 round trips, desktop unlock 11.4 -> 2.2. Real ntfy.sh
  latency was not measured (the sandbox is rate-limited there).

### Phone screen off (Android)

The foreground service already received requests with the screen off, but the prompt only appeared once the
screen was on. Now a request turns the screen on through a full-screen-intent notification and the approval
screen is shown over the lock screen (`showWhenLocked`, `turnScreenOn`) behind a cover, and the system unlock
screen (fingerprint / PIN) is asked for once the window has focus (`requestDismissKeyguard`; asked earlier, while
the screen was still turning on, Android cancelled it, so it only worked sometimes). After the unlock the app is on
top and goes straight to the request; tapping the cover asks again. The "running in the background" notification
that Android requires for the listener is on a minimum-importance channel (no status-bar icon, silent), and the
home screen has a button to turn that channel off. A partial wake lock is held while the
request is brought forward. The home screen has a setup card for battery optimisation and the Android 14+
full-screen-intent permission. Not verified on a device: Doze, OEM battery savers and lock-screen behaviour vary.

## 6. Protocol (inside Noise transport, CBOR-free: simple length-prefixed JSON v1)

| Request | Phone does | Returns |
|---|---|---|
| `wrap{type,label,release?,reason}` + DEK | New K_e, prompt, wrap the DEK (host made the DEK and encrypts the blob itself) | wrapped DEK, `entry_id`, recovery pub |
| `unwrap{entry_id,reason}` + blob header | Prompt (label from registry) -> unwrap. Refused for TOTP and `phone_only` | DEK (host decrypts) |
| `reveal{entry_id,reason}` + blob | Prompt -> unwrap -> decrypt -> show on phone | nothing |
| `totp{entry_id,blob}` | Prompt -> unwrap seed -> compute code | 6-8 digit code only. Seed never leaves |
| `delete{entry_id}` | Prompt -> delete K_e | ok |
| `add_recovery{entry_id}` + blob header | Prompt -> unwrap -> HPKE-wrap the DEK to the recovery public key (older entries only) | recovery wrap |
| `restore{entry_id,type,label,release}` + recovery wrap | Only in a restore session: prompt -> open the wrap with the phrase key -> new K_e -> wrap | ok (new wrapped DEK kept on the phone) |
| `ping` | none | keeper name, version, recovery status, restoring |

Entry policy (stored on phone, not host): `release = host | phone_only`, `auth = biometric | biometric+pin`,
`min_interval`. `phone_only` entries (seed phrases, recovery codes) are shown on the phone screen and never sent.
Types: `password`, `totp`, `note`, `seed_phrase`, `file`, `bytes`.

## 7. Host

- Store: `~/.local/share/rpm/` (Linux, macOS CLI; the sandboxed macOS app uses its container), `%LOCALAPPDATA%\RPM`
  (Windows) -> `index.json` (id, label, type, tags, url, created) + `blobs/<id>.rpmblob`. Mode 0700/0600.
- No secret ever cached. Plaintext buffers zeroed after use (best effort in Dart).
- Sinks for host-released secrets: `--stdout`, `--clip` (auto-clear 15 s), `--type`, `--out FILE` (0600).
  Clipboard: wl-copy / xclip / xsel, pbcopy on macOS, PowerShell on Windows (marked to stay out of clipboard history
  and cloud sync). Typing: wtype / ydotool / xdotool, osascript on macOS (needs Accessibility permission), PowerShell
  SendKeys on Windows. The secret always goes to the helper on stdin, never on its command line. On Windows the 0600
  modes do not apply; the store inherits the user profile's access rules (that user, SYSTEM, administrators).
- `realpm show` (text types) displays the host-released plaintext in the terminal's alternate screen and clears it on
  Enter, Ctrl-C or after 30 s, so it is not left in scrollback (owner's choice, Dec 2026; earlier `show` displayed on
  the phone). `realpm show --show-on-phone` uses reveal mode `phone`: the phone displays it and nothing is sent back.
  TOTP seeds and `phone_only` entries always go to the phone.
  Browser extension via native messaging is a later milestone.
- `realpm` never has a "list all secrets" command. `realpm ls` lists labels only.

### Desktop app

Owner's decision, Dec 2026: the host gets a desktop app (Flutter desktop, Linux first, built for Windows and macOS too)
and the CLI stays. Both call the same `RpmHost` API on the same store, so a computer is paired once for both (except on
macOS, where the sandboxed app keeps its own store inside its container). The app adds no new protocol and no new
trust: it never caches plaintext, decrypts one entry per approval, and wipes the buffer after use.

- Reveal shows the password for 30 s; Copy puts it on the clipboard and clears it after 20 s if it is still there
  (clipboard managers may keep their own history: outside our control).
- Every phone round trip shows a full-window overlay with the code to type on the phone.
- File entries are saved through the same 0600-before-write path as `realpm get --out`.
- The password generator uses `Random.secure()`, drops look-alike characters and keeps every enabled class.
- `apps/host/tool/demo_phone.dart` is a development-only simulated phone (keys in process memory). Never ship it.

Logo: Split Key (owner's decision, Dec 2026; may change later). Desktop and phone launcher icons use it.

## 8. Recovery (mandatory phrase + host backup)

Owner's decision, Dec 2026 (replaces the optional recovery key): recovery works like a crypto wallet, and the
posture stays 2-of-4: **(phone OR phrase) AND (host OR host backup)**. Nothing on the phone expects a backup and
nothing on the host expects the phrase.

- **Recovery phrase**: 24 words from the BIP39 English list (256-bit entropy + 8-bit checksum). The keypair is
  `HPKE X25519 derive("RPM recovery phrase v1" || entropy)`. Created on the phone at first run, shown once
  (screenshots and a Copy button allowed: the owner decides how to store it, Dec 2026), 3 words checked back, then wiped: the phone keeps only the public key. The app shows
  nothing else until this is done, and `wrap` is refused until it is. The phrase cannot be changed or turned off
  (a swap would split secrets across two phrases). RPM never asks for it on a host.
- **Every new blob** carries `recovery_wrap = HPKE(recovery_pub, DEK)`, info `RPM1 recovery`, aad = the K_e wrap AAD + `|type|release`, so a host cannot relabel the type or drop `phone_only` on restore
  without the wrap failing to open (restore tries both release values the host could honestly have).
  Wraps made before this change (aad = K_e wrap AAD only) still open, but such an entry is restored as `phone_only`,
  because the host's claimed type and release cannot be checked.
  The host builds it from the public key in the `wrap` answer, so no extra prompt. Entries made before the phrase get
  it via `realpm add-recovery` (one prompt each); the wrap is then kept in `index.json`.
- **Host backup**: `realpm backup FILE` writes index + blobs (no host identity, no pairing keys) to one 0600 file. Store
  it wherever you trust; it is ciphertext and useless without the phone or the phrase. `realpm ls`/`realpm add` warn when
  the backup is older than the last change.
- **Lost host**: on the new host `realpm restore-backup FILE` (empty store only), then `realpm pair`. The phone's keys and
  registry are unchanged, so everything works again.
- **Lost phone**: on the new phone choose Restore and type the phrase. The phone holds the phrase's private key in
  memory only, for 30 minutes or until Finish. On the host (with its store or a restored backup) `realpm pair`, then
  `realpm restore`: for each entry the phone opens the recovery wrap, makes a new K_e, approves with biometric and keeps
  the new wrapped DEK in its own registry, so host blobs stay byte-identical. `restore` is exempt from the
  per-minute prompt limit (one prompt per entry).
- Trade-off: phrase + host blobs = everything. That is the accepted cost of not losing data.

## 9. Milestones

| M | Scope | Verified by |
|---|---|---|
| 1 | core: envelope crypto, blob format | KATs, tamper/truncate/reorder tests |
| 2 | core: Noise IK/IKpsk2, framing, protocol | Noise test vectors + Python interop |
| 3 | core: keeper logic, `KeyVault`, `SoftwareVault` | policy + confused-deputy tests |
| 4 | host CLI + store + TCP client | e2e: real host <-> in-process keeper over localhost |
| 5 | Keeper Flutter app, Keystore bridge, pairing, foreground service | analyze, widget tests, APK build; device test needs a real phone |
| 6 | Recovery key, audit log, rate limits | tests |
| 7 | UI/UX pass | screenshots, design review |
| 8 | Desktop app, phone home + approval redesign | controller + widget tests against a software phone, real Linux binary under Xvfb, CI builds |
| 9 | iPhone keeper, Windows and macOS hosts | catch-up tests, simulator integration test of the Swift bridge, e2e + keyring + in-app tests on Windows and macOS runners |

## 10. Future: groups and sharing (not v1, but v1 must not block it)

Sketch, so v1 formats leave room:
- Each user has a keeper identity keypair (X25519 + Ed25519 signing). Public keys exchanged in person (QR) or via a signed directory.
- Sharing an entry = the owner's keeper unwraps the DEK (one biometric), re-wraps it to each recipient's public key (HPKE),
  and adds a `share_wrap` to the blob header. The payload is not re-encrypted, so sharing a 2 GB file is cheap.
- Group = named set of member public keys. Adding a member = one new wrap per shared entry. Each member still decrypts
  on their own keeper with their own biometric, so the per-secret model holds for every user.
- Revocation: removing a member requires DEK rotation and payload re-encryption. A removed member who kept the old
  blob and wrap can still read the old version. This is inherent and must be documented in the UI.
- Needs a sync channel for blobs (the cloud vault or a self-hosted relay), a signed membership log, and roles
  (owner / editor / read-only / reveal-only).
- v1 prep: blob header already carries a version and a list of wraps, `entry_id` is globally unique, and key
  identities are public keys, not device names.

## 11. What cannot be verified in this sandbox

Real Android Keystore + biometric behaviour, StrongBox, foreground service survival under Doze, FLAG_SECURE on the secret
screens. Those need a physical phone. Same on iPhone for the Secure Enclave and Face ID: CI runs the Swift bridge on a
simulator, which has neither, so software keys without user presence stand in there (simulator builds only).
Windows and macOS are checked in CI on real runners: `realpm` end to end against a software phone, the OS keyring
(DPAPI, keychain) and clipboard tests, and an integration test inside the real desktop app (sandboxed on macOS). Not
covered there: typing into another window (needs a desktop session and, on macOS, Accessibility permission).
Code is written against documented APIs and kept thin so the untested surface is small.
