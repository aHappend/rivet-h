"""Independent raw-message fixtures for the Rivet-H1 board stress campaign."""

import hashlib
from _hashlib import openssl_sha256
from _sha2 import sha256 as cpython_sha256

STRESS_SIZES = (1, 55, 63, 119, 120, 128, 8192, 32768, 65536)


def stress_payload(vector_id, size):
    label = f"rivet-h1/v3.0/board-stress/v1/{vector_id}/{size}"
    return hashlib.shake_256(label.encode("ascii")).digest(size)


def digest(payload):
    reference = cpython_sha256(payload).digest()
    if reference != hashlib.sha256(payload).digest() or reference != openssl_sha256(payload).digest():
        raise ValueError("CPython and hashlib/OpenSSL SHA-256 disagree")
    return reference
