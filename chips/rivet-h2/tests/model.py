"""Independent FIPS 180-4 compression and version-1 context serialization."""

import hashlib
import hmac
import struct
from functools import lru_cache

IV = (0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
      0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19)
K = (
    0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
    0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
    0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
    0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
    0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
    0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
    0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
    0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
)
MASK = (1 << 32) - 1
SHA_LIMIT = (1 << 61) - 1
HMAC_LIMIT = SHA_LIMIT - 64


def ror(x, n):
    return (x >> n) | ((x << (32 - n)) & MASK)


def compress(chain, block):
    words = list(struct.unpack(">16I", block))
    for i in range(16, 64):
        x, y = words[i - 15], words[i - 2]
        words.append((words[i - 16] + (ror(x, 7) ^ ror(x, 18) ^ (x >> 3))
                      + words[i - 7] + (ror(y, 17) ^ ror(y, 19) ^ (y >> 10))) & MASK)
    a, b, c, d, e, f, g, h = chain
    for k, w in zip(K, words, strict=True):
        t1 = h + (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) + ((e & f) | (~e & g)) + k + w
        t2 = (ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) + ((a & b) | ((a | b) & c))
        a, b, c, d, e, f, g, h = (t1 + t2) & MASK, a, b, c, (d + t1) & MASK, e, f, g
    return tuple((x + y) & MASK for x, y in zip(chain, (a, b, c, d, e, f, g, h), strict=True))


def absorb(chain, data):
    end = len(data) - len(data) % 64
    for i in range(0, end, 64):
        chain = compress(chain, data[i:i + 64])
    return chain, data[end:]


def finish(chain, tail, count):
    padding = b"\x80" + bytes((55 - count) % 64) + (8 * count).to_bytes(8, "big")
    chain, rest = absorb(chain, tail + padding)
    if rest:
        raise ValueError("Invalid tail/count for SHA padding")
    return struct.pack(">8I", *chain)


@lru_cache(maxsize=256)
def key_seeds(key):
    key = hashlib.sha256(key).digest() if len(key) > 64 else key
    block = key.ljust(64, b"\0")
    return tuple(compress(IV, bytes(x ^ pad for x in block)) for pad in (0x36, 0x5C))


def context(prefix, key=None, *, mode=None, count=None):
    if mode is None:
        mode = key is not None
    inner, outer = key_seeds(key) if key is not None else ((0,) * 8,) * 2
    chain, tail = absorb(inner if mode else IV, prefix)
    count = len(prefix) if count is None else count
    if len(tail) != count % 64:
        raise ValueError("Context tail/count mismatch")
    ctl = (int(mode) | (int(key is not None) << 1))
    return int.from_bytes(
        bytes(17) + tail.ljust(64, b"\0") + struct.pack(">24I", *outer, *inner, *chain)
        + bytes([len(tail)]) + struct.pack(">QBBI", count, ctl, 1, 0x52485632), "big")


def crosscheck():
    for size in (0, 3, 55, 56, 63, 64, 65, 119, 120, 255, 1024):
        msg = hashlib.shake_256(b"context-model-self-check").digest(size)
        chain, tail = absorb(IV, msg)
        if finish(chain, tail, size) != hashlib.sha256(msg).digest():
            raise ValueError(f"Compression model differs from hashlib at {size} bytes")
        for key in (b"", b"\xa5" * 64, b"\x5a" * 65):
            inner, outer = key_seeds(key)
            chain, tail = absorb(inner, msg)
            digest = finish(outer, finish(chain, tail, 64 + size), 96)
            if digest != hmac.digest(key, msg, "sha256"):
                raise ValueError(f"Context model differs from hmac at {size}/{len(key)} bytes")
