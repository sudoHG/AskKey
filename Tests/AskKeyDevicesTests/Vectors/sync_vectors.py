#!/usr/bin/env python3
"""Independent generator for sync.json (docs/specs/credential-sync.md, Testing Decisions, Vectors).

Every deterministic value comes from the Python 3 standard library: all 22 rows of the spec's table,
P-256 ECDSA with RFC 6979 nonces and low s, and AES-256-GCM. OpenSSL 3.5 or later makes the ML-DSA-65
halves (deterministic signing) and the ML-DSA-65 and ML-KEM-768 public keys from fixed seeds, as for
hybrid.json. The script refuses to write anything if any row differs from the spec's table, then
writes the rows the table assigns to T2 and the T2 fixtures. CI does not run it.

    OPENSSL=<path to openssl 3.5+> python3 sync_vectors.py   # rewrites sync.json beside it
"""

import base64
import hashlib
import hmac
import json
import os
import subprocess
import sys
import tempfile

OPENSSL = os.environ.get("OPENSSL", "openssl")


def H(data):
    return hashlib.sha256(data).digest()


def K(ikm, salt, info, n):
    prk = hmac.new(salt, ikm, hashlib.sha256).digest()
    out, block, counter = b"", b"", 1
    while len(out) < n:
        block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha256).digest()
        out, counter = out + block, counter + 1
    return out[:n]


def S(x):
    return b"AskKey sync " + x.encode() + b" v1\0"


def L(x):
    return b"AskKey " + x.encode() + b" v2\0"


def ID(s):
    return H(s.encode())[:16]


def u8(v): return v.to_bytes(1, "big")
def u16(v): return v.to_bytes(2, "big")
def u32(v): return v.to_bytes(4, "big")
def u64(v): return v.to_bytes(8, "big")
def var(x): return u32(len(x)) + x


def base32(data):
    return base64.b32encode(data).decode().rstrip("=").lower()


def b64(data):
    return base64.b64encode(data).decode()


# P-256 and ECDSA (FIPS 186-5, RFC 6979 nonces). Sync signers replace a high s with n - s.
P = 2**256 - 2**224 + 2**192 + 2**96 - 1
N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
G = (0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296,
     0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5)


def ec_add(p, q):
    if p is None:
        return q
    if q is None:
        return p
    if p[0] == q[0] and (p[1] + q[1]) % P == 0:
        return None
    if p == q:
        slope = (3 * p[0] * p[0] - 3) * pow(2 * p[1], -1, P) % P
    else:
        slope = (q[1] - p[1]) * pow(q[0] - p[0], -1, P) % P
    x = (slope * slope - p[0] - q[0]) % P
    return x, (slope * (p[0] - x) - p[1]) % P


def ec_mul(k, point=G):
    result = None
    while k:
        if k & 1:
            result = ec_add(result, point)
        point, k = ec_add(point, point), k >> 1
    return result


def compressed(d):
    x, y = ec_mul(d)
    return bytes([2 + (y & 1)]) + x.to_bytes(32, "big")


def ecdsa(d, message):
    """Returns the raw r || s signature with low s."""
    digest = H(message)
    e = int.from_bytes(digest, "big")
    key, v, k = b"\0" * 32, b"\1" * 32, 0
    seed = d.to_bytes(32, "big") + (e % N).to_bytes(32, "big")
    key = hmac.new(key, v + b"\0" + seed, hashlib.sha256).digest()
    v = hmac.new(key, v, hashlib.sha256).digest()
    key = hmac.new(key, v + b"\1" + seed, hashlib.sha256).digest()
    v = hmac.new(key, v, hashlib.sha256).digest()
    while True:
        v = hmac.new(key, v, hashlib.sha256).digest()
        k = int.from_bytes(v, "big")
        if 1 <= k < N:
            r = ec_mul(k)[0] % N
            s = pow(k, -1, N) * (e + r * d) % N
            if r and s:
                break
        key = hmac.new(key, v + b"\0", hashlib.sha256).digest()
        v = hmac.new(key, v, hashlib.sha256).digest()
    return r.to_bytes(32, "big") + min(s, N - s).to_bytes(32, "big")


# AES-256 (FIPS 197) and GCM (SP 800-38D).
def _sbox():
    box, p, q = [0] * 256, 1, 1
    while True:
        p = (p ^ (p << 1) ^ (0x1B if p & 0x80 else 0)) & 0xFF
        q ^= q << 1
        q ^= q << 2
        q ^= q << 4
        q &= 0xFF
        if q & 0x80:
            q ^= 0x09
        rot = [((q << i) | (q >> (8 - i))) & 0xFF for i in range(1, 5)]
        box[p] = q ^ rot[0] ^ rot[1] ^ rot[2] ^ rot[3] ^ 0x63
        if p == 1:
            break
    box[0] = 0x63
    return box


SBOX = _sbox()


def xtime(a):
    return ((a << 1) ^ (0x1B if a & 0x80 else 0)) & 0xFF


def aes_round_keys(key):
    words, rcon = [list(key[i:i + 4]) for i in range(0, 32, 4)], 1
    for i in range(8, 60):
        word = list(words[i - 1])
        if i % 8 == 0:
            word = [SBOX[b] for b in word[1:] + word[:1]]
            word[0] ^= rcon
            rcon = xtime(rcon)
        elif i % 8 == 4:
            word = [SBOX[b] for b in word]
        words.append([a ^ b for a, b in zip(words[i - 8], word)])
    return [sum(words[r * 4:r * 4 + 4], []) for r in range(15)]


def aes_block(round_keys, block):
    state = [b ^ k for b, k in zip(block, round_keys[0])]
    for rnd in range(1, 15):
        state = [SBOX[b] for b in state]
        state = [state[(i + 4 * (i % 4)) % 16] for i in range(16)]
        if rnd < 14:
            mixed = []
            for c in range(4):
                a = state[4 * c:4 * c + 4]
                t = a[0] ^ a[1] ^ a[2] ^ a[3]
                mixed += [a[i] ^ t ^ xtime(a[i] ^ a[(i + 1) % 4]) for i in range(4)]
            state = mixed
        state = [b ^ k for b, k in zip(state, round_keys[rnd])]
    return bytes(state)


def _gmul(x, y):
    z = 0
    for i in range(127, -1, -1):
        if (y >> i) & 1:
            z ^= x
        x = (x >> 1) ^ (0xE1 << 120) if x & 1 else x >> 1
    return z


def aes_gcm_seal(key, nonce, plaintext, aad):
    """Returns nonce || ciphertext || tag, CryptoKit's combined form."""
    round_keys = aes_round_keys(key)
    h = int.from_bytes(aes_block(round_keys, b"\0" * 16), "big")
    j0 = nonce + b"\0\0\0\1"
    out = bytearray()
    for i in range(0, len(plaintext), 16):
        counter = nonce + u32(2 + i // 16)
        stream = aes_block(round_keys, counter)
        out += bytes(a ^ b for a, b in zip(plaintext[i:i + 16], stream))
    tag = 0

    def absorb(data):
        nonlocal tag
        for i in range(0, len(data), 16):
            tag = _gmul(tag ^ int.from_bytes(data[i:i + 16].ljust(16, b"\0"), "big"), h)
    absorb(aad)
    absorb(bytes(out))
    absorb(u64(len(aad) * 8) + u64(len(out) * 8))
    tag ^= int.from_bytes(aes_block(round_keys, j0), "big")
    return nonce + bytes(out) + tag.to_bytes(16, "big")


def self_test():
    keys = aes_round_keys(bytes(range(32)))
    assert aes_block(keys, bytes.fromhex("00112233445566778899aabbccddeeff")).hex() == "8ea2b7ca516745bfeafc49904b496089"
    sealed = aes_gcm_seal(b"\0" * 32, b"\0" * 12, b"\0" * 16, b"")
    assert sealed[12:].hex() == "cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919"


# OpenSSL ML-DSA-65 and ML-KEM-768.
def openssl(*args, data=None):
    return subprocess.run([OPENSSL, *args], input=data, check=True, capture_output=True).stdout


def lattice_key(algorithm, seed, size, message=None):
    """The raw public key from a seed, or, given a message, the deterministic ML-DSA signature over it."""
    with tempfile.TemporaryDirectory() as tmp:
        key = os.path.join(tmp, "key.pem")
        openssl("genpkey", "-algorithm", algorithm, "-pkeyopt", "hexseed:" + seed.hex(), "-out", key)
        public = openssl("pkey", "-in", key, "-pubout", "-outform", "DER")[-size:]
        if message is None:
            return public
        path = os.path.join(tmp, "message")
        with open(path, "wb") as handle:
            handle.write(message)
        return openssl("pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", path, "-pkeyopt", "deterministic:1")


class Signer:
    """A Mac with fixed P-256 scalars and ML-DSA and ML-KEM seeds."""

    def __init__(self, scalars, seeds, created):
        self.message, self.agreement, self.approval = scalars
        self.message_seed, self.recipient_seed, self.approval_seed = seeds
        body = bytes([2, 1]) + u64(created) + b"".join(compressed(d) for d in scalars)
        body += lattice_key("ML-DSA-65", self.message_seed, 1952) + lattice_key("ML-KEM-768", self.recipient_seed, 1184)
        body += lattice_key("ML-DSA-65", self.approval_seed, 1952)
        self.card = body + self.pair(L("device card") + body)
        assert len(self.card) == 8570
        self.device_id = H(b"AskKey device id v1\0" + compressed(self.message))[:16]

    def pair(self, preimage):
        curve = ecdsa(self.message, preimage)
        lattice = lattice_key("ML-DSA-65", self.message_seed, 1952, preimage)
        assert len(lattice) == 3309
        return curve + lattice


# The spec's table, copied verbatim. The generator stops on any difference.
EXPECTED = {
    "contentKeyLabel": "41736b4b65792073796e6320636f6e74656e74206b657920763100",
    "linkHash": "5697161ba49e3d1e1348b7053e736573ef593ae21866898144f2f40adb6ea8d3",
    "linkTextLength": 194,
    "joinerCommitment": "7eb7193393b2f11b366471db88f2aaf5061a4d3d2c35fee937bdda0dba7bd5d2",
    "transcript": "e333af19f1a1b61e3fa7e13341fd84c11c5557694d3d45d800c4442c341994be",
    "joinerCode": "383 668",
    "memberCode": "205 159",
    "enrollmentTag": "8c10db99044112da0c75212274fa2433d131ce094f64763eed2830e494e2eb96",
    "confirmationHash": "a6c419c2393b4d7fcd2a95e5d76ee91881717192fc299e09570a680616d67bfd",
    "contentKey": "47d60916defd043f7b488221e22fe8f1199cb3e372d31a5152ce842395306bd9",
    "membershipRecordKey": "72179fdefb39e92f82bb3b72a66c782500413ddcadbb5c09567daca2cfb48b1b",
    "itemAADHash": "55dfee8417293354c34704b40a1f3fbc0e8b94ac6fe1271d6d2b3f16969abe50",
    "envelopeInfoHash": "3d445bb9885c8d1a39a8aa112a62f422227d38d5d0ef5b0f4e58229238c53600",
    "envelopePSK": "cf9cc2884bc1d56cc714f46c0a3c4f88a27d14741eb0f089b1000e593e085914",
    "recoveryP256Candidate": "decb4f50d3521239b5583f80991b58d964fe842cab2494e1901be876f485f9d6",
    "recoveryMLKEMSeed": "b73765b46af800234410845256de1bb58e7540d87fc13425827445e80f1488b6"
                         "d48e05ca92f713452285d5b294e44aa32013ad3b8b98ea6dbd62199c446c5f82",
    "recoveryAnchorKey": "d3f258b26354f381ac80597cfa0f43b391dee6553a9cf11df921470dcd43d18b",
    "recoveryRecipientID": "28c9d61de7183193af8bb2dabaf6380b",
    "recoveryAnchor": "15d94bd2f544af0663b5b976c77543048bc5d73d095617fa40b2b03101d2e7d0",
    "recoveryStatementDigest": "c9fbd1052e0a2a106e0d31b501f93f6bd97e41f18556a85fea63e6fc094cf225",
    "recoveryMessagePreimageHash": "bbdbf83b7e954dad6ddf637c3b6ee74940c722239ecb715cd950401329382fa0",
    "recoveryApprovalPreimageHash": "6d21f8e5f97d60d94e728c523bc52e2e150c4211fc4b3c4ead801c92c779029c",
    "localTableKey": "02b8b3cf34f12ea0e5b422f933fc4761894fb50ca0f843b58f90f587f2889745",
    "zone": "library_w4mpcnkpojdtclwkbbwzuask7y",
    "padding": [{"inner": n, "padded": b, "field": f} for n, b, f in
                [(1, 4096, "body"), (4092, 4096, "body"), (4093, 8192, "body"), (524284, 524288, "body"),
                 (524285, 1048576, "asset")]],
}

# The rows the table assigns to T2. T3a and T5 write theirs when they add their code.
T2_ROWS = ("contentKeyLabel", "contentKey", "membershipRecordKey", "itemAADHash", "localTableKey", "zone", "padding")
LIBRARY = ID("library")


def code(qr_secret, transcript, label):
    value = int.from_bytes(K(qr_secret, transcript, S(label), 4), "big") % 1_000_000
    return f"{value // 1000:03d} {value % 1000:03d}"


def padded(n):
    size = 4096
    while size < n + 4:
        size *= 2
    return size


def check_adr_0015():
    """The ADR 0015 vectors this generator's primitives must reproduce."""
    session, secret = ID("session"), bytes(range(32))
    qr = b"\2" + session + secret + u64(1_800_000_300) + ID("M") + H(L("QR card") + b"M" * 8570)
    assert H(qr).hex() == "17427299acb0ed45f0e7f78be89221b90dcf3e23340c04f297cd68d51590e39d"
    reveal = secret[::-1]
    commitment = H(L("pairing commitment") + session + reveal)
    transcript = H(L("pairing transcript") + qr + b"P" * 8570 + commitment + b"M" * 8570 + b"N" * 32 + reveal)
    assert transcript.hex() == "9d39035c31fb32ac20ecdabd5e05c1b94473b6dd7ae08795484d1d7e67220f07"
    value = int.from_bytes(K(secret, transcript, L("comparison code"), 4), "big") % 1_000_000
    assert value == 540_778


def rows():
    out = {"contentKeyLabel": S("content key").hex()}
    session, qr_secret, joiner_secret = ID("session"), bytes(range(32)), bytes(range(31, -1, -1))
    member_card = b"M" * 8570
    link = (b"\2" + session + qr_secret + u64(1_800_000_300) + ID("M") + H(L("QR card") + member_card)
            + b"\1" + LIBRARY)
    assert len(link) == 122
    out["linkHash"] = H(link).hex()
    text = "https://askkey.sudohg.com/pair#" + base64.urlsafe_b64encode(link).decode().rstrip("=")
    out["linkTextLength"] = len(text)
    commitment = H(L("pairing commitment") + session + joiner_secret)
    out["joinerCommitment"] = commitment.hex()
    transcript = H(S("enrollment transcript") + link + b"J" * 8570 + commitment + member_card + b"N" * 32
                   + joiner_secret)
    out["transcript"] = transcript.hex()
    out["joinerCode"] = code(qr_secret, transcript, "joiner code")
    out["memberCode"] = code(qr_secret, transcript, "member code")
    out["enrollmentTag"] = H(S("enrollment tag") + transcript).hex()
    confirmation = S("enrollment confirmation") + LIBRARY + ID("J") + transcript
    assert len(confirmation) == 103
    out["confirmationHash"] = H(confirmation).hex()
    out["contentKey"] = K(b"E" * 32, LIBRARY, S("content key") + u32(1), 32).hex()
    out["membershipRecordKey"] = K(b"K" * 32, LIBRARY, S("membership record key"), 32).hex()
    aad = record_aad(1, "i_" + base32(ID("item")), 1, 1)
    assert len(aad) == 74
    out["itemAADHash"] = H(aad).hex()
    header = b"\1\1" + ID("J") + transcript
    context = header + LIBRARY + H(b"A" * 33 + b"K" * 1184 + b"E" * 1088)
    assert (len(header), len(context)) == (50, 98)
    out["envelopeInfoHash"] = H(S("envelope HPKE") + context).hex()
    out["envelopePSK"] = K(b"Z" * 32, b"", S("envelope ML-KEM psk") + context, 32).hex()
    recovery = bytes(range(16))
    candidate = K(recovery, LIBRARY, S("recovery P-256") + u8(0), 32)
    assert 0 < int.from_bytes(candidate, "big") < N
    out["recoveryP256Candidate"] = candidate.hex()
    out["recoveryMLKEMSeed"] = K(recovery, LIBRARY, S("recovery ML-KEM-768"), 64).hex()
    anchor_key = K(recovery, LIBRARY, S("recovery anchor key"), 32)
    out["recoveryAnchorKey"] = anchor_key.hex()
    keys = b"A" * 33 + b"K" * 1184
    out["recoveryRecipientID"] = H(S("recovery recipient") + keys)[:16].hex()
    body_head = b"\1" + u32(0) + keys
    prefix = (b"\1\6" + LIBRARY + u32(5) + H(b"pred") + H(b"signer") + u64(1_800_000_000)
              + u32(len(body_head) + 32) + body_head)
    assert len(prefix) == 1320
    anchor = hmac.new(anchor_key, S("recovery anchor") + LIBRARY + H(b"found") + prefix, hashlib.sha256).digest()
    out["recoveryAnchor"] = anchor.hex()
    signed = prefix + anchor + b"\0" + H(b"recovery envelope")
    assert len(signed) == 1385
    out["recoveryStatementDigest"] = H(S("statement digest") + signed).hex()
    out["recoveryMessagePreimageHash"] = H(S("statement") + signed).hex()
    out["recoveryApprovalPreimageHash"] = H(S("statement approval") + signed).hex()
    out["localTableKey"] = K(b"V" * 32, b"", S("local table key"), 32).hex()
    out["zone"] = "library_" + base32(LIBRARY)
    out["padding"] = [{"inner": n, "padded": padded(n), "field": "asset" if padded(n) + 28 > 900_000 else "body"}
                      for n in (1, 4092, 4093, 524_284, 524_285)]
    return out


def record_aad(record_type, name, format_version, epoch):
    return (S("record") + LIBRARY + u8(record_type) + u8(len(name)) + name.encode() + u16(format_version)
            + u32(epoch))


def vector(counters):
    return u16(len(counters)) + b"".join(device + u64(n) for device, n in sorted(counters.items()))


def item(signer, kind, item_id, origin, counters, resolves, content_format, content):
    signed = (b"\1" + u8(kind) + LIBRARY + item_id + origin + signer.device_id + H(b"found") + u32(1)
              + u64(1_800_000_000) + vector(counters) + u8(len(resolves)) + b"".join(sorted(resolves))
              + u16(content_format) + var(content))
    return signed + signer.pair(S("item") + signed), H(S("item digest") + signed), H(S("item") + signed)


def fixtures():
    signer = Signer((7, 8, 9), (b"m" * 32, b"r" * 64, b"a" * 32), 1_800_000_000)
    me, other = signer.device_id, ID("J")
    credential = json.dumps({
        "components": [{"delivery": {"name": "EXAMPLE_TOKEN", "type": "environmentVariable"}, "masked": True,
                        "name": "EXAMPLE_TOKEN", "value": {"text": "synthetic-token-value", "type": "text"}}],
        "createdAt": "2027-01-15T08:00:00Z", "deletedAt": None, "expiresAt": None, "group": "Work",
        "name": "Example API", "payloadKind": "text", "permission": "ask", "privateNotes": "",
        "updatedAt": "2027-01-15T08:00:00Z", "usageInstructions": "",
    }, sort_keys=True, separators=(",", ":")).encode()
    group = json.dumps({"name": "Work", "present": True}, sort_keys=True, separators=(",", ":")).encode()
    zero = b"\0" * 16
    made = {
        "credential": item(signer, 1, ID("item"), zero, {me: 3, other: 2}, [], 1, credential),
        "group": item(signer, 2, ID("group"), zero, {me: 1}, [], 1, group),
        "branch": item(signer, 3, ID("branch"), ID("item"), {me: 4, other: 2}, [], 1, credential),
    }
    resolves = [made["credential"][1], made["branch"][1]]
    made["cleanup"] = item(signer, 3, ID("branch"), ID("item"), {me: 6, other: 2}, resolves, 0, b"")
    versions = [(ID(name), counters, made[key][1]) for name, key, counters in
                [("item", "credential", {me: 3, other: 2}), ("group", "group", {me: 1}),
                 ("branch", "branch", {me: 4, other: 2})]]
    signed = (b"\1" + LIBRARY + ID("head") + me + H(b"found") + u64(5) + u32(1) + u32(0) + H(b"found")
              + u64(1_800_000_060) + u32(len(versions))
              + b"".join(i + vector(c) + d for i, c, d in sorted(versions)) + u16(1) + ID("item") + ID("branch"))
    head = (signed + signer.pair(S("head") + signed), H(S("head digest") + signed), H(S("head") + signed))
    key = bytes.fromhex(EXPECTED["contentKey"])
    inner = made["credential"][0]
    plaintext = u32(len(inner)) + inner + b"\0" * (padded(len(inner)) - 4 - len(inner))
    item_name, head_name = "i_" + base32(ID("item")), "h_" + base32(ID("head"))
    sealed_item = aes_gcm_seal(key, bytes(range(12)), plaintext, record_aad(1, item_name, 1, 1))
    sealed_head = aes_gcm_seal(key, bytes(range(12, 24)), head[0], record_aad(2, head_name, 1, 1))
    entry = lambda made: {"bytes": b64(made[0]), "digest": made[1].hex(), "preimageHash": made[2].hex()}
    return {
        "signer": {"card": b64(signer.card), "scalars": [7, 8, 9], "messageSeed": b64(signer.message_seed),
                   "recipientSeed": b64(signer.recipient_seed), "approvalSeed": b64(signer.approval_seed)},
        "items": {name: entry(value) for name, value in made.items()},
        "head": entry(head),
        "sealedItem": {"name": item_name, "epoch": 1, "body": b64(sealed_item)},
        "sealedHead": {"name": head_name, "epoch": 1, "body": b64(sealed_head)},
    }


def main():
    self_test()
    check_adr_0015()
    computed = rows()
    wrong = [(name, expected, computed[name]) for name, expected in EXPECTED.items() if computed[name] != expected]
    for name, expected, actual in wrong:
        print(f"row {name}: spec {expected}, computed {actual}", file=sys.stderr)
    if wrong:
        sys.exit(1)
    document = {"rows": {name: computed[name] for name in T2_ROWS}, **fixtures()}
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sync.json")
    with open(path, "w") as handle:
        json.dump(document, handle, indent=1, sort_keys=True)
        handle.write("\n")


if __name__ == "__main__":
    main()
