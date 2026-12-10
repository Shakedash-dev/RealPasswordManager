<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/logos/splitkey-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/logos/splitkey.svg">
  <img src="docs/logos/splitkey-icon.svg" alt="RPM Split Key logo" width="120">
</picture>

# RPM: Real Password Manager

**Password managers are supposed to protect you. They don't. RPM does.**

Your vault sits on your computer as ciphertext. The keys stay on your phone.<br>
Each secret needs its own fingerprint, and you approve each one.

![version](https://img.shields.io/badge/version-0.1.3-2D4BF0?style=flat-square)
![platforms](https://img.shields.io/badge/desktop-Linux%20%7C%20Windows%20%7C%20macOS-0E1116?style=flat-square)
![phone](https://img.shields.io/badge/phone-Android%20%7C%20iPhone-0E1116?style=flat-square)
![crypto](https://img.shields.io/badge/transport-Noise%20IK-2D4BF0?style=flat-square)
![master key](https://img.shields.io/badge/master%20key-none-success?style=flat-square)

</div>

---

## 💀 The problem

Almost every password manager works the same way. You type one master password, the **whole vault** is decrypted
into memory, and it stays open until it locks again.

That is exactly what an **infostealer** waits for.

```text
  You:        "unlock"  ──►  🔓 the whole vault is decrypted in RAM
  Malware:    (waiting) ──►  📤 copies every password, TOTP seed and note
  You:        "why is my bank account empty?"
```

- **One unlock opens everything.** One mistake loses every secret, not one.
- **The master password protects the file, not the session.** Once the vault is open, any process running as you can read it.
- **"Encrypted at rest" doesn't help** when the attacker waits for you to unlock.
- **2FA in the same vault** means the stealer gets your second factor too.

> The weak spot isn't the encryption. It's that one unlock opens the whole vault.

---

## 🔑 The solution: split the key

RPM splits **where the data lives** from **where the keys live**, and has no master key at all.

| | 💻 Computer (host) | 📱 Phone (keeper) |
|---|---|---|
| **Holds** | Encrypted blobs + a label index | One hardware key per secret (Android Keystore / StrongBox, iPhone Secure Enclave) |
| **Can do alone** | Nothing: it only has ciphertext | Nothing: it doesn't have the blobs |
| **Unlocks** | — | **One** secret per fingerprint, with no time window |

```mermaid
sequenceDiagram
    autonumber
    participant U as 🧑 You
    participant H as 💻 Computer
    participant R as ☁️ Relay (untrusted)
    participant P as 📱 Phone
    U->>H: realpm get "GitHub"
    H->>R: Noise-encrypted request + wrapped key
    R->>P: (ciphertext only)
    P->>U: "Send GitHub to work-laptop?"<br/>Pick the number your computer shows
    U->>P: tap 47 + 👆 fingerprint
    P->>P: Keystore unwraps the key for THIS secret only
    P->>R: per-secret key (encrypted)
    R->>H: (ciphertext only)
    H->>U: 🔓 GitHub password, and nothing else
```

### Why this beats an infostealer

| Attacker | With a normal password manager | With RPM |
|---|---|---|
| 🦠 Stealer copies your files and leaves | Offline brute force of the master password | **Ciphertext only.** The computer key lives in the OS keyring, and copied files are caught by the session ratchet |
| 🐀 Malware waits for you to unlock | **Everything** | Only the secrets you approve while it's there |
| 📱 Phone stolen (locked) | n/a | Nothing: every Keystore / Secure Enclave key needs a fingerprint or Face ID per use |
| 🌐 Relay operator / network attacker | n/a | Can't read or forge anything (Noise end to end) |
| 🎭 Malware asks for "Bank" while showing "Wiki" | n/a | The phone shows the label from **its own** registry, never from the computer |

---

## 🛡️ How it stays honest

<table>
<tr>
<td width="50%" valign="top">

**🔢 Number pick**<br>
For every add, view or delete, the **phone** draws a random 2-digit number and the computer shows it. The phone
offers it among three choices; you tap the one on your screen, then use your fingerprint. A request that other
software sends in the background gets its own number, which isn't the one on your screen.

</td>
<td width="50%" valign="top">

**🔁 Session ratchet**<br>
Every session swaps a fresh token. If someone copies the computer's files and uses them on another machine, the
two copies fall out of step, the phone marks the computer as **cloned**, and both are blocked.

</td>
</tr>
<tr>
<td valign="top">

**🧩 One key per secret**<br>
Each entry has its own random key (DEK), wrapped by its own Keystore key. The payload is encrypted with
XChaCha20-Poly1305 in 64 KiB chunks, with the header authenticated, so a 2 GB file costs the same phone traffic as a password.

</td>
<td valign="top">

**📵 Phone-only secrets**<br>
Seed phrases and recovery codes can be marked `phone_only`: they are shown on the phone screen and **never** sent to
the computer. TOTP seeds never leave the phone either; only the 6-digit code does.

</td>
</tr>
<tr>
<td valign="top">

**🌍 Works on any network**<br>
Both devices keep an outbound connection to an untrusted ntfy-style relay (self-hostable). No open ports, and it
works on office Wi-Fi, mobile data and after restarts. The relay sees only ciphertext.

</td>
<td valign="top">

**🧯 Recovery without a master key**<br>
2-of-4: **(phone OR 24-word phrase) AND (computer OR backup file)**. Lose the laptop? Restore the backup and
pair again. Lose the phone? Type the phrase on a new one. Neither one alone opens anything.

</td>
</tr>
</table>

---

## 📸 A look

<div align="center">
<img src="docs/screens/home.png" alt="Phone home screen" width="23%">
&nbsp;
<img src="docs/screens/seed.png" alt="Seed phrase shown on the phone only" width="23%">
&nbsp;
<img src="apps/desktop/test/goldens/entry.png" alt="Desktop app entry view" width="48%">
</div>

---

## 📦 What's here

```text
apps/keeper      📱 Android + iPhone app: one hardware key per secret, a fingerprint / Face ID for each use
apps/desktop     🖥️ Desktop app (Linux, Windows, macOS)
apps/host        ⌨️ the `realpm` command line tool, same store as the desktop app
packages/rpm_core  🔐 protocol + crypto (Noise IK/IKpsk2, envelope crypto, keeper logic)
packages/rpm_ui    🎨 shared design (theme, fonts, Split Key logo)
docs/            📚 ARCHITECTURE.md · PROTOCOL.md · DESIGN.md
```

---

## 🚀 Install

### 📱 Phone

**Android:** install `rpm-keeper.apk` (from the CI artifacts or a release). After pairing, open the **"Works with the
screen off"** card on the home screen and allow both items (battery and full-screen alerts). Otherwise requests only
show up once you turn the screen on.

**iPhone:** build and install from `apps/keeper` with Xcode (`flutter build ios`, then run on your phone with your
Apple ID as the signing team), or through TestFlight once it is published. Each secret lives in the **Secure
Enclave** and every unlock asks for **Face ID / Touch ID**.

> [!NOTE]
> iPhone apps can't listen in the background. When your computer asks, it says **"Open RPM on your iPhone"** and
> waits about a minute; open the app and the request is there. (Push notifications are planned.)

### 💻 Computer

**Ubuntu / Debian** (desktop app + `realpm`, with a start-menu entry and icon):

```bash
sudo apt install ./realpm_0.1.3_amd64.deb
```

**Any Linux, no root** (installs to `~/.local`):

```bash
tar xzf rpm-linux-x64.tar.gz && ./rpm/install.sh
```

Uninstall with `sudo apt remove realpm` or `./rpm/install.sh --remove`.

**Windows:** unzip `rpm-windows` (from the CI artifacts or a release) and run `rpm_desktop.exe`; `realpm.exe` is
the command line tool. Your computer's key is sealed to your Windows account with DPAPI, and the store lives in
`%LOCALAPPDATA%\RPM`.

**macOS:** open `RPM.app` from `rpm-macos` (it is not notarized yet: right-click → Open the first time). The CLI
is `realpm` in the same download. The computer's key goes into your login keychain. For `realpm get --type`,
allow your terminal under *System Settings → Privacy & Security → Accessibility*.

Then open **RPM**, or pair from the terminal:

```bash
realpm pair
```

> [!IMPORTANT]
> The phone and the computer must run the same version. The protocol changed in Dec 2026 (number pick, session
> ratchet, iPhone catch-up), so update both together. Existing pairings keep working.

### ⌨️ Everyday use

```bash
realpm add "GitHub"            # phone asks you to approve, the secret is encrypted on the computer
realpm ls                      # labels only; there is no "dump everything" command
realpm get "GitHub" --clip     # approve on the phone; the clipboard clears after 15 s
realpm totp "AWS root"           # the phone computes the code; the seed never leaves it
realpm show "Chase" --show-on-phone   # the secret appears on the phone; nothing goes to the computer
realpm backup ~/rpm-backup.bin # ciphertext only, useless without the phone or the phrase
```

---

## ⚖️ Honest limits

RPM doesn't promise more than it does:

- A plaintext secret exists on the computer **at the moment you use it** (clipboard, autofill, typing). For passwords that can't be avoided.
- Malware that stays on your computer gets **what you approve while it's there**, not the rest of your vault.
- The relay can delay or drop messages (denial of service), but it can't read or forge them.
- Recovery phrase + host backup = everything. Store the phrase offline.
- Real Android Keystore, iPhone Secure Enclave / Face ID, Doze and OEM battery-saver behaviour still need testing on real phones. Windows and macOS are tested in CI on real machines (except typing into other windows).

The full threat model is in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md), and the wire format is in [`docs/PROTOCOL.md`](docs/PROTOCOL.md).

<div align="center">
<br>
<img src="docs/logos/splitkey-icon.svg" width="40" alt=""><br>
<sub><b>Your computer holds the data. Your phone holds the keys. You approve every secret.</b></sub>
</div>
