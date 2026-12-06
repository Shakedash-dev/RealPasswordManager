"""Reference Noise peer for interop tests (uses the independent `noiseprotocol` lib).

Line protocol on stdin/stdout, hex encoded, one item per line.

  responder: reads msg1, prints msg2, prints hash, then ROUNDS times: reads
             transport ct, prints ct of reversed plaintext. Prints payload1.
  initiator: prints msg1, reads msg2, prints hash, then ROUNDS times: prints
             ct of b"ping-from-python-<i>", reads reply ct, prints decrypted
             reply. Prints payload2.
"""
import sys
from noise.connection import NoiseConnection, Keypair

ROUNDS = 3  # >1 so nonce encoding for n>0 is exercised
role, psk_hex, priv_hex, remote_hex = sys.argv[1:5]
name = b"Noise_IKpsk2_25519_ChaChaPoly_SHA256" if psk_hex != "-" else b"Noise_IK_25519_ChaChaPoly_SHA256"
c = NoiseConnection.from_name(name)
if psk_hex != "-":
    c.set_psks(bytes.fromhex(psk_hex))
c.set_prologue(b"RPS/1")
c.set_keypair_from_private_bytes(Keypair.STATIC, bytes.fromhex(priv_hex))


def out(b):
    sys.stdout.write(b.hex() + "\n")
    sys.stdout.flush()


def inp():
    return bytes.fromhex(sys.stdin.readline().strip())


if role == "responder":
    c.set_as_responder()
    c.start_handshake()
    payload1 = c.read_message(inp())
    out(c.write_message(b"resp-payload"))
    assert c.handshake_finished
    out(c.get_handshake_hash())
    for _ in range(ROUNDS):
        pt = c.decrypt(inp())
        out(c.encrypt(pt[::-1]))
    out(payload1)
else:
    c.set_as_initiator()
    c.set_keypair_from_public_bytes(Keypair.REMOTE_STATIC, bytes.fromhex(remote_hex))
    c.start_handshake()
    out(c.write_message(b"init-payload"))
    payload2 = c.read_message(inp())
    assert c.handshake_finished
    out(c.get_handshake_hash())
    for i in range(ROUNDS):
        out(c.encrypt(b"ping-from-python-%d" % i))
        out(c.decrypt(inp()))
    out(payload2)
