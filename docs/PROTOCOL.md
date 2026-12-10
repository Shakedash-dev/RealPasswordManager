# RPM wire protocol v1 (as implemented)

Fills in details that ARCHITECTURE.md section 5/6 leaves open. Does not change the design.

## Layers

```
TCP
 └ frame        u16 BE length | bytes            (1..65535; one frame = one Noise message)
   └ Noise      Noise_IK / Noise_IKpsk2 _25519_ChaChaPoly_SHA256, prologue "RPM/1"
     └ chunk    flag u8 (1 = more, 0 = final) | data   (data <= 65518)
       └ app    u32 BE json_len | JSON object (<= 64 KiB) | binary body
```

- First frame on a connection: `mode u8 | Noise msg1`. mode 1 = session (IK), 2 = pairing (IKpsk2),
  3 = key request and 4 = pairing by typed code (see below).
  The mode is also bound by the Noise protocol name, so lying about it fails the handshake.
- msg1/msg2 payloads are empty. IK msg1 is replayable, so it never carries a request.
- App messages are capped at 256 MiB (whole message held in memory in v1).
- Any decrypt failure is fatal for the connection.

## Session (IK)

Keeper reads msg1, learns the host static key, and closes WITHOUT sending msg2 if the key is not
in its trusted-host list. So an unknown host gets no keeper response bytes at all.

## Pairing (IKpsk2)

1. Phone opens a window: QR / code = `{"v":1,"pub":hex,"psk":hex,"addr":"ip:port","name":..}`, 2 min TTL.
2. Host connects with mode 2 and the psk.
3. IKpsk2 only proves psk knowledge to the responder when it decrypts the first transport
   message. The host therefore sends `pair_hello{name}` first; the keeper trusts nothing before
   decrypting it.
4. The offer is burnt before the user is asked (no two hosts can race one psk), and after 5 failed
   psk attempts.
5. Phone asks "Pair with <name>?". On yes the host static key is stored. The same channel then
   accepts normal requests.

### Typed fallback (no camera)

Added after the first device test, at the user's request. The phone also shows its address and
a 16-character code (`ABCD-EFGH-2345-WXYZ`, 80 random bits, RFC 4648 base32). On input, case,
spaces and dashes are ignored, and 0/1/8 are read as O/I/B. The user runs `realpm pair` and types both.

1. Host connects with first frame `3` (no msg1). If a pairing offer is open, the keeper answers
   one frame holding its 32-byte static key and closes. With no offer open it closes silently.
   This key is unauthenticated.
2. Host reconnects with mode 4: the same IKpsk2 flow as above, with
   `psk = SHA-256("rpm-pair-code-v1" | normalized code)`.
   - A man in the middle who swapped the key in step 1 cannot build msg2 without the psk, so
     the host's handshake fails.
   - A successful msg2 proves the keeper holds both the code and the key's private half.
3. Everything else matches the QR flow: pair_hello, burn before the prompt, 5 failed attempts
   shared with the QR psk, 2-minute TTL, and confirmation of the name.

Strength: a fake host can try to guess the code offline from one msg2. That is 2^80 work
inside a 2-minute window. The QR keeps its full 32-byte random psk, and modes 2 and 4 never
accept each other's psk.

## Requests

All requests carry `op` and `id`; responses echo `id` and carry `ok`.
Errors: `{"ok":false,"error":{"code":..,"message":..}}` with codes
`bad_request unknown_entry mismatch denied rate_limited policy busy internal not_paired cloned early_refused`.

Session additions (Dec 2026):
- First request of a session: `tok` (hex, the last `next`, absent before the first). Its response: `next`.
  `pair_hello`'s response carries the first `next`. A stale or missing token after the ratchet started -> `cloned`,
  and the host stays blocked until it is removed and paired again.
- Early data: msg1's payload may hold the first request (ops ping, unwrap, reveal, totp, delete, add_recovery,
  max 32 KB) with `ts` (ms since epoch). Outside +-5 minutes of the phone's clock, or a msg1 ephemeral already
  seen, -> `early_refused`; the host resends it in the session. A stale token in early data is also
  `early_refused` (not `cloned`), because a replay could carry one.
- Number pick: for wrap, unwrap, reveal, totp and delete the phone first sends an interim message `{id, code}`
  (2 digits, no `ok`) and the host shows the number. The phone offers it among 3 distinct random numbers in random
  order; the user taps one (one try), then the fingerprint. The final response follows.

| op | JSON | body in | body out |
|---|---|---|---|
| `ping` | - | - | - (`name`, `version`, `recovery` = fingerprint or null, `recovery_pub` hex or null, `restoring` bool, `wake` = `"open"` for a phone that wakes on open) |
| `pair_hello` | `name` | - | - |
| `wrap` | `type`, `label`, `release`?=phone_only, `reason`? | new DEK, exactly 32 bytes | wrapped DEK (`entry_id`, `type`, `release`, `recovery_pub` hex). Refused (`policy`) until the phone has a recovery phrase |
| `unwrap` | `entry_id`, `reason`? | blob header (or whole blob) | DEK, 32 bytes |
| `reveal` | `entry_id`, `reason`? | whole blob | - (`shown_on_phone`: true); the phone displays it |

The host encrypts and decrypts (`rpm_core/lib/src/host_crypto.dart`): for `add` it makes a random DEK, sends it in
`wrap`, and builds the blob itself with `sealBlob(entry_id, type, wrapped_dek, dek, plaintext, recovery_wrap)`,
where `recovery_wrap = HPKE(recovery_pub, DEK)` when the phone returned a key. For `get`/`show` it sends the
header in `unwrap` and opens the blob with the returned DEK. The blob format is unchanged, so blobs created when
the phone did the encryption still open. The phone never receives or returns a host-released plaintext; the old
`create` and host-mode `reveal` are gone (`bad_request`).
| `totp` | `entry_id`, `reason`? | blob | - (`code`, `valid_for`) |
| `delete` | `entry_id`, `reason`? | - | - |
| `add_recovery` | `entry_id`, `reason`? | blob header | recovery wrap = HPKE(recovery_pub, DEK), for entries made before the phrase |
| `restore` | `entry_id`, `type`, `label`, `release`?, `reason`? | recovery wrap | - . Only during a restore session; `bad_request` `exists` if the entry is already on this phone, `mismatch` if the wrap is not for this phrase |

Keeper rules (all enforced in `rpm_core/lib/src/keeper.dart`, tested in `keeper_test.dart`):
- Prompt label and host name come from the phone's registry / pairing record. `reason` is shown as
  untrusted "host says" text, control chars stripped, 200 chars max.
- Before prompting: blob header must parse, its `entry_id` and `type` must match the registry.
  After prompting: DEK unwrap is bound to the entry (per-entry K_e + AAD), payload is authenticated.
- `unwrap` is refused (`policy`, before any prompt) for TOTP seeds (only codes leave the phone) and for
  `phone_only` entries (message `phone_only`; the host then sends `reveal`, which shows it on the phone).
  Host may make policy stricter, never looser. A TOTP seed's format is checked on the host before `wrap`.
- `min_interval` per entry is checked before each prompt (in-memory clock).
- All user prompts are serialized globally across connections.
- Per host: at most 100 prompts per minute. No pause after denials (owner's decision, Dec 2026; the
  mechanism remains in `KeeperLimits.denialsBeforeLockout`, 0 = off).

## Recovery phrase, backup and restore

- **Phrase**: 24 BIP39 English words = 256-bit entropy + first byte of SHA-256(entropy) as checksum (BIP39
  layout; the BIP39 PBKDF2 seed is not used). Keypair = `HpkeKeyPair.derive(utf8("RPM recovery phrase v1") ||
  entropy)` (RFC 9180 DeriveKeyPair, X25519). Pinned test vector: all-zero entropy -> public key
  `664d21755c985840e7d6be880c9a17e3b963ec43e0a6b3d71f30c986e94a681d`.
- Made on the phone at first run; only the public key is stored. Setting it is one-way: the same key again is a
  no-op, a different key is refused.
- **Recovery wrap**: `HPKE(recovery_pub, DEK)`, RFC 9180 base mode, DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 /
  ChaCha20-Poly1305, info = "RPM1 recovery", aad = `magic | version | entry_id | "|" type | "|" release`. A wrap under the older aad
  (`magic | version | entry_id`) is still accepted; `restore` then forces `phone_only`. Put in the blob header by `add`;
  for older entries `add_recovery` returns it and the host keeps it in `index.json` (`recovery_wrap`, base64).
- **Backup file** (`realpm backup FILE`, mode 0600): JSON `{"rpm_backup":1, "created", "entries":[index entry +
  "blob": base64]}`. No `host.json` (host identity) or `keeper.json` (pairing). `realpm restore-backup FILE` needs an
  empty store and checks each blob header's entry id and type against its index entry.
- **Restore session**: typing the phrase on the phone calls `beginRestore`: sets the recovery public key (same
  rule as above) and holds the private key in memory for 30 minutes or until the user taps Finish, then wipes it.
  `realpm restore` sends one `restore` per entry that has a recovery wrap. The phone opens it, creates a new K_e,
  wraps the DEK (one biometric per entry) and stores the new wrapped DEK in its registry (`wrapped_dek`), which is
  used instead of the blob header's from then on. Host blobs are not changed. `restore` skips the per-minute host
  prompt limit. Policy = the type's default, made `phone_only` if the host asks; the prompt shows label, type and
  "(phone only)" so the user can spot a host that changed them.

## Audit log (M6)

The phone appends one record per pairing attempt, unknown-host connection, request outcome and
recovery change: time, action, outcome, host name / key prefix, registry label, entry id. It never
records secrets or host notes. Records are SHA-256 hash-chained (`prev`, `hash`), and the app warns
if the chain does not verify. The last 2000 records are kept.

## Relay transport (v2)

Replaces direct TCP between host and keeper (ARCHITECTURE.md section 5). Everything inside Noise is unchanged:
the relay carries the same u16-length-prefixed frame stream a TCP socket would.
Code: `packages/rpm_core/lib/src/relay.dart`, `ntfy.dart`.

Relay: ntfy-compatible HTTP pub/sub, default `https://ntfy.sh`, configurable (`realpm --relay URL`, or a QR naming
another relay). Publish = `POST {relay}/{topic}` with headers `Cache: no` (the server keeps no copy, so only live
subscribers get it) and `Firebase: no`. Subscribe = streaming `GET {relay}/{t1,t2,...}/json`. The keeper keeps one
open for all its hosts' topics; the host opens one for the duration of one command, and subscribes before it sends.
Topic names: `rpm-` + 26 base32 characters (128 random bits).

Relay message body (UTF-8 JSON, under ntfy's 4096-byte limit):

```
{"v":2, "s":"<16 hex session id>", "n":seq, "d":"<base64, at most 2400 raw bytes>", "c":true?}
```

- The framed byte stream is cut into chunks of at most 2400 bytes; `n` counts chunks per session and direction,
  and the receiver reorders by it and drops duplicates. `c` marks the end of the session.
- Each host has two topics, h2k (host to keeper) and k2h. A new `s` with `n`=0 on an h2k topic is a new connection
  handed to `Keeper.serve` (at most 8 at once per topic).
- Only the host sends `c`. The keeper never does (saves one relay message per command), and a keeper session that
  sent nothing (unknown host at msg1) sends nothing at all.
- Replays: a replayed IK msg1 gets a msg2 the attacker cannot use (no ephemeral private key); replayed transport
  chunks fail Noise decryption (nonce mismatch) and end that session.
- When the keeper re-subscribes (host added or removed), it opens the new subscription and closes the old one only
  once the new one is ready, so nothing falls in a gap. It subscribes to a new host's topics before it answers ok
  to pairing, so the first command after pairing has a listener.

Pairing over the relay:

1. Host makes a random 16-character base32 code (80 bits) and shows a QR `rpm2:CODE` (or `rpm2:CODE@relay-url`),
   plus the code as text for a phone without a camera.
   psk = SHA256("rpm-pair-psk-v2|" + CODE). Pairing topic = `rpm-` + base32(SHA256("rpm-pair-topic-v2|" + CODE))
   cut to 26 characters; `{topic}-h` is host to keeper, `{topic}-k` keeper to host.
2. Phone posts `{"v":2,"keeper_pub":hex}` to `{topic}-k`.
3. Host runs IKpsk2 (mode 2) to that key over the pairing topics, then sends
   `pair_hello{name, ..., relay:{h2k, k2h}}` with two fresh random topics. A swapped keeper key cannot complete
   msg2 without the psk, so the host skips it and waits for the next announcement.
4. Phone confirms the name, stores host static + topics, subscribes to them, answers ok. The pairing
   topics are dropped.

### Phones that wake on open (iPhone, Dec 2026)

An iPhone app cannot keep a connection open in the background, so the keeper only listens while the app is
open. It says so with `wake: "open"` in the `pair_hello` and `ping` responses; the host stores it
(`keeper.json` `"wake": "open"`).

- Host: every message of a session to such a phone is published with `Cache: yes`, so the relay keeps it
  (ntfy.sh keeps messages 12 hours). The host waits up to 80 s for the handshake (`RPM_OPEN_WAIT_MS`) instead of
  15 s, does not resend (a second copy would be picked up later as a stale prompt), and after 3 s asks the user
  to open RPM on the phone. Messages from the phone stay `Cache: no`.
- Phone: every (re)subscribe asks for `since=<now - 90 s>` (Unix seconds). It skips relay message ids it has
  handled (kept in `relay_seen.json` across restarts) and messages older than 90 s by the relay's time, so the
  computer has always given up on a request before the phone would act on it.
- Replays are no easier than before: a cached msg1 is the same ciphertext the relay could already record, the
  early-data freshness window and ephemeral cache still apply, and handled ids are never served twice.

Limits of the public ntfy.sh server: a daily message quota per IP (the number is not documented; the sandbox
hit it during development), rate limits, 4 KB messages. One command costs roughly 4 to 8 relay messages; large
files cost one per 2400 bytes. No size cap for relayed files is enforced yet. If the relay refuses the keeper's
reply, the phone's status line says so; the host only sees no answer. A self-hosted ntfy removes the quota.
