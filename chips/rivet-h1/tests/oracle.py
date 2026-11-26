"""Observable SHA-256 vectors and the common CPU, CUDA, and RTL workload."""

import hashlib
import json
from pathlib import Path
from typing import NamedTuple

from _sha2 import sha256 as builtin_sha256


ROOT = Path(__file__).resolve().parents[1]
MAGIC = "0x52495645545f4831"
PUBLICATION = {
    "receipt": {
        "path": ".vulcan/engineering/run-0002/attempt-0003/oracle-receipt.json",
        "sha256": "30d6725063a9c32b67ce6f3221ad973c403732932ed9030a51aab28f645e1f91",
    },
    "word": {
        "path": "tests/run-0002/rivet_h1_oracle_word.bin",
        "sha256": "f144c80f410832b9879b1ca0aeb775c15f23f5b8a08632973008e30f9de3d100",
    },
    "golden": {
        "path": "tests/run-0002/rivet_h1_golden.bin",
        "sha256": "5abfa3173a45716014bd060242ac32ab5f2063e26466c8c96fd49793e147935b",
    },
}


class Case(NamedTuple):
    name: str
    data: bytes
    digest: bytes
    error: int = 0
    raw_word: int | None = None


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(data):
    # CPython's built-in HACL* SHA-256, independent of the frozen reference and
    # timed CPU backend's hashlib/OpenSSL implementation.
    return builtin_sha256(data).digest()


def json_bytes(value):
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def file_binding(path):
    path = Path(path)
    return {"path": path.as_posix(), "sha256": hashlib.sha256((ROOT / path).read_bytes()).hexdigest()}


def frozen(golden, word):
    raw, generated = golden.read_bytes(), word.read_bytes()
    require(len(raw) == 7 * 33 and len(generated) == 4, "Invalid frozen tensor dimensions")
    for kind, data in (("golden", raw), ("word", generated)):
        require(hashlib.sha256(data).hexdigest() == PUBLICATION[kind]["sha256"],
                f"Run-0002 {kind} does not match the Runtime receipt")
    beats = (
        ("empty_ignored_lanes", 4294967295, 0), ("binary_zero", 0, 1),
        ("binary_ff", 4294967295, 1), ("binary_0080", 8454143, 2),
        ("abc", 1633837824, 3), ("full_word", 2147549183, 4),
        ("runtime_word", int.from_bytes(generated, "big"), 4),
    )
    result = []
    for i, (name, value, count) in enumerate(beats):
        data = value.to_bytes(4, "big")[:count]
        expected, error = raw[i * 33:i * 33 + 32], raw[i * 33 + 32]
        require(expected == sha256(data) == hashlib.sha256(data).digest() and error == 0,
                f"Independent frozen oracle disagreement: {name}")
        result.append(Case(name, data, expected, error, value))
    return result


def payload(label, size):
    return hashlib.shake_256(f"rivet-h1/v1/{label}".encode("ascii")).digest(size)


PUBLISHED = {
    "empty": (b"", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
    "abc": (b"abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
    "fips56": (b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
               "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
    "million_a": (b"a" * 1_000_000, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"),
}


def known(name):
    data, digest = PUBLISHED[name]
    expected = bytes.fromhex(digest)
    require(sha256(data) == expected, f"Published SHA-256 example disagrees: {name}")
    return Case(name, data, expected)


def case(name, data):
    return Case(name, data, sha256(data))


def board_cases():
    return [known(name) for name in ("empty", "abc", "fips56")] + [
        case(f"binary{size}", payload(f"board/{size}", size)) for size in (64, 65, 1024)
    ]


def matched_batches():
    for vector in board_cases():
        yield vector.name, (vector,)
    for size, count in ((64, 2048), (1024, 512), (8192, 64)):
        label = f"batch{size}"
        yield label, tuple(case(f"{label}_{i}", payload(f"{label}/{i}", size)) for i in range(count))


def behavior_cases():
    yield from (vector for _, batch in matched_batches() for vector in batch)
    yield from (case(f"byte_{i:02x}", bytes([i])) for i in range(256))
    boundaries = (3, 4, 5, 31, 32, 33, 54, 55, 56, 57, 62, 63, 64, 65, 66,
                  118, 119, 120, 121, 126, 127, 128, 129, 130)
    yield from (case(f"boundary_{n}", payload(f"boundary/{n}", n)) for n in boundaries)
    for residue in range(64):
        blocks = 1 + payload(f"residue_blocks/{residue}", 1)[0] % 8
        n = 64 * blocks + residue
        yield case(f"residue_{residue}", payload(f"residue/{residue}", n))
    yield known("million_a")


def write_stimulus(path, cases):
    with path.open("x", encoding="ascii") as output:
        output.write(f"{len(cases)}\n")
        for i, vector in enumerate(cases):
            output.write(f"{i} {len(vector.data)} {vector.digest.hex()} {vector.error}\n")
            if vector.raw_word is not None:
                output.write(f"{vector.raw_word:08x} {(0xF0 >> len(vector.data)) & 15:x}\n")
            elif not vector.data:
                output.write("ffffffff 0\n")
            else:
                for j in range(0, len(vector.data), 4):
                    chunk = vector.data[j:j + 4]
                    output.write(f"{chunk.ljust(4, bytes([0xA5])).hex()} {(0xF0 >> len(chunk)) & 15:x}\n")
