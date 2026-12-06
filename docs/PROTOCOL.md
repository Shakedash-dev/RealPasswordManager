# RPS wire protocol v1 (as implemented)

Fills in details that ARCHITECTURE.md section 5/6 leaves open. Does not change the design.

## Layers

```
TCP
 └ frame        u16 BE length | bytes            (1..65535; one frame = one Noise message)
   └ Noise      Noise_IK / Noise_IKpsk2 _25519_ChaChaPoly_SHA256, prologue "RPS/1"
     └ chunk    flag u8 (1 = more, 0 = final) | data   (data <= 65518)
       └ app    u32 BE json_len | JSON object (<= 64 KiB) | binary body
```

- First frame on a connection: `mode u8 | Noise msg1`. mode 1 = session (IK), 2 = pairing (IKpsk2).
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

## Requests

All requests carry `op` and `id`; responses echo `id` and carry `ok`.
Errors: `{"ok":false,"error":{"code":..,"message":..}}` with codes
`bad_request unknown_entry mismatch denied rate_limited policy busy internal not_paired`.

| op | JSON | body in | body out |
|---|---|---|---|
| `ping` | - | - | - (`name`, `version`, `recovery` = fingerprint or null) |
| `pair_hello` | `name` | - | - |
| `create` | `type`, `label`, `input`=host/phone, `release`?=phone_only, `reason`? | plaintext (input=host) | blob (`entry_id`, `type`, `release`, `recovery` bool) |
| `reveal` | `entry_id`, `mode`=host/phone, `reason`? | blob | plaintext if released to host, else empty (`shown_on_phone`) |
| `totp` | `entry_id`, `reason`? | blob | - (`code`, `valid_for`) |
| `delete` | `entry_id`, `reason`? | - | - |

Keeper rules (all enforced in `rps_core/lib/src/keeper.dart`, tested in `keeper_test.dart`):
- Prompt label and host name come from the phone's registry / pairing record. `reason` is shown as
  untrusted "host says" text, control chars stripped, 200 chars max.
- Before prompting: blob header must parse, its `entry_id` and `type` must match the registry.
  After prompting: DEK unwrap is bound to the entry (per-entry K_e + AAD), payload is authenticated.
- `phone_only` entries are displayed on the phone whatever `mode` says. TOTP seeds are never
  released to a host (`policy` error); only codes are. Host may make policy stricter, never looser.
- `min_interval` per entry is checked before each prompt (in-memory clock).
- All user prompts are serialized globally across connections.
- Per host: at most 10 prompts per minute, and 3 consecutive denials pause that host for 5 minutes
  (no prompt is shown while paused). The user can lift the pause on the phone.

## Recovery (optional, M6)

- Generated on the phone. The private key is shown once as 56 base32 chars in 14 groups (32-byte
  X25519 key + 3-byte checksum) and must be retyped in part. Only the public key is stored.
- Blobs created afterwards carry `recovery_wrap = HPKE(pub, DEK)`, RFC 9180 base mode,
  DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / ChaCha20-Poly1305,
  info = "RPS1 recovery", aad = `magic | version | entry_id`. KAT-tested against the RFC vectors.
- `rps recover --out DIR` decrypts every wrapped blob with the key. No phone is involved.
  Older blobs are not covered (re-wrapping them would cost one biometric each; not implemented).

## Audit log (M6)

The phone appends one record per pairing attempt, unknown-host connection, request outcome and
recovery change: time, action, outcome, host name / key prefix, registry label, entry id. It never
records secrets or host notes. Records are SHA-256 hash-chained (`prev`, `hash`), and the app warns
if the chain does not verify. The last 2000 records are kept.
