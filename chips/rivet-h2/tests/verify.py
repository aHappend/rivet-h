#!/usr/bin/env python3
"""Entrypoint for the seven admitted Rivet-H2 independent checks."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import hashlib
import hmac
import json
import math
import os
from pathlib import Path
import random
import re
import resource
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parent.parent
TESTS = ROOT / "tests"
CORE = [f"rtl/rivet_h2_{name}.sv" for name in
        ("schedule", "compress", "stream", "hmac", "context", "top")]
PLATFORM = ROOT / "platform-inputs/netsys17"
BOARD_IDS = ("sha_abc", "sha_pad_56", "hmac_long_key")
MAGIC = "0x52495645545f4832"
NVCC = "/usr/local/cuda-12.8/bin/nvcc"
GPU_UUID = "GPU-72785cc7-7de4-f849-e712-a03528e46823"
LIMITS = {"behavior": 6000, "compatibility": 2400, "integration": 9000,
          "defects": 5400, "matched_cpu": 1800, "matched_gpu": 3600, "board_contract": 600}
SEEDS = (17, 89, 2027)


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def digest_file(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def reference(message, key):
    return hashlib.sha256(message).digest() if key is None else hmac.digest(key, message, "sha256")


@dataclass(frozen=True)
class Vector:
    id: str
    data: bytes
    key: bytes | None
    expected: bytes


def read_oracle(path):
    generated = path.with_name("rivet_h2_oracle_message.bin").read_bytes()
    frozen = path.read_bytes()
    require(len(frozen) == 297 and len(generated) == 65,
            f"Oracle shape: expected [9,33] and [65], got {len(frozen)} and {len(generated)} bytes")
    domain = {"dtype": "|u1", "generator": "shake256/v1", "name": "generated_message",
              "seed": "a4dc7b6f0e2d91385ce0a7f64b3f198dee21c56a079e34fb3d17a98062c5e1b4", "shape": [65]}
    require(generated == hashlib.shake_256((json.dumps(domain, sort_keys=True) + "\n").encode()).digest(65),
            "Frozen generated_message differs from the admitted SHAKE256 challenge")
    msg = lambda size: bytes(size - 4) + b"\x01\x02\x03\x04"
    key = lambda size: bytes(size - 4) + b"\x04\x03\x02\x01"
    rows = (("sha_empty", b"", None), ("sha_abc", b"abc", None),
            ("sha_pad_55", msg(55), None), ("sha_pad_56", msg(56), None),
            ("sha_block_64", msg(64), None), ("hmac_empty_key", b"abc", b""),
            ("hmac_block_key", msg(65), key(64)), ("hmac_long_key", msg(65), key(65)),
            ("hmac_seeded_65", generated, key(65)))
    vectors = []
    for i, (name, data, secret) in enumerate(rows):
        answer = frozen[33*i:33*i+32]
        require(frozen[33*i+32] == 0, f"Frozen oracle has nonzero error byte in {name}")
        require(answer == reference(data, secret), f"Frozen oracle differs from hashlib/hmac in {name}")
        vectors.append(Vector(name, data, secret, answer))
    return vectors


class Deadline:
    def __init__(self, check):
        now = time.time()
        limit = min(LIMITS[check], float(os.environ.get("VULCAN_PATROL_CHECK_TIMEOUT_S",
                                                        LIMITS[check])))
        self.end = min(now + limit, float(os.environ.get("VULCAN_EXECUTION_DEADLINE", now + limit)))
        require(math.isfinite(self.end) and self.end > now, "No live verification deadline")

    def timeout(self, tasks_left=1):
        left = self.end - time.time()
        require(left > 0, "Verification execution deadline elapsed")
        # Share the remaining budget among unfinished waves, keeping 1.5x headroom.
        return left / (1.5 * max(1, tasks_left))


def cpu_slots():
    return max(1, len(os.sched_getaffinity(0)))


def parallel(function, items, *, workers):
    with ThreadPoolExecutor(max_workers=min(len(items), workers)) as pool:
        return list(pool.map(function, items))


def run(argv, folder, name, deadline, *, cwd=ROOT, timeout=None, failure=None):
    path = folder / f"{name}.log"
    argv = [str(x) for x in argv]
    with path.open("x", encoding="utf-8") as log:
        log.write(json.dumps({"argv": argv, "cwd": str(cwd)}) + "\n")
        log.flush()
        result = subprocess.run(argv, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                timeout=timeout if timeout is not None else deadline.timeout(),
                                check=False)
    text = path.read_text(errors="replace")
    if failure is None:
        require(result.returncode == 0, f"{name} exited {result.returncode} ({path}):\n{text[-3500:]}")
    else:
        require(result.returncode != 0 and f"ASSERT {failure} " in text,
                f"{name} did not fail the required assertion {failure} ({path}):\n{text[-3500:]}")
    return text.split("\n", 1)[1]


def build_sim(folder, top, sources, script, deadline, *, defines=(), vendor=False, jobs=4,
              tasks_left=1):
    budget = deadline.timeout(tasks_left)
    argv = [sys.executable, "-m", "vulcan_agent.vulcan_kit.simulation", "--project", ROOT,
            "--top", top, "--target", "bedrock-longspeak-arria10", "--jobs", str(jobs),
            "--timeout-s", str(min(86400, budget / 1.05)), f"--plusarg=+script={script}"]
    for source in sources:
        argv.extend(("--input", source))
    for define in defines:
        argv.extend(("--define", define))
    if vendor:
        argv.extend(("--vendor-lib", "altera_mf.v"))
    log = folder / f"{top}.runner.log"
    with log.open("x") as handle:
        handle.write(json.dumps([str(x) for x in argv]) + "\n")
        handle.flush()
        result = subprocess.run(argv, cwd=ROOT, stdout=handle, stderr=subprocess.STDOUT,
                                timeout=budget, check=False)
    raw = log.read_text().split("\n", 1)[1]
    if not raw.startswith("{"):
        raise ValueError(f"{top} simulator returned no receipt ({log}): {raw[-3000:]}")
    receipt = json.loads(raw)
    stages = receipt["phases"]
    for phase in ("build", "run"):
        if phase not in stages or stages[phase]["result"]["status"] != "passed":
            phase_rec = stages.get(phase, {})
            tail = "\n".join(Path(phase_rec[key]).read_text(errors="replace")[-3500:]
                             for key in ("stdout", "stderr") if key in phase_rec)
            raise ValueError(f"{top} {phase} failed ({receipt['receipt']}):\n{tail}")
    require(result.returncode == 0 and receipt["inputs_current"] and receipt["status"] == "passed",
            f"Invalid or stale simulator receipt: {receipt['receipt']}")
    return receipt


def observe_sim(receipt, first, others, folder, deadline):
    output = [Path(receipt["phases"]["run"]["stdout"]).read_text()]
    binary = Path(receipt["workspace"]) / "obj/sim"

    def shard(script):
        return run([binary, f"+script={script}"], folder, script.stem, deadline, cwd=folder)

    if others:
        output.extend(parallel(shard, others, workers=min(12, max(1, cpu_slots() // 2))))
    return [{"script": str(path.relative_to(ROOT)), "sha256": digest_file(path), "text": text}
            for path, text in zip([first, *others], output, strict=True)]


class CorePlan:
    def __init__(self, seed=17, partial=False):
        self.rng = random.Random(seed)
        self.partial = partial
        self.ops = []
        self.results = {}
        self.saves = self.restores = self.faults = 0

    def op(self, *fields):
        self.ops.append(" ".join(map(str, fields)))

    def label(self, name):
        self.name = name
        self.op("L", name)

    def stream(self, data, *, key=False, final=True, gaps=True, terminator=False):
        require(not terminator or self.partial, "A nonempty zero terminator requires mode 1")
        index = 0
        while index < len(data):
            step = self.rng.randint(1, 4) if self.partial else 4
            piece = data[index:index+step]
            index += len(piece)
            self.op("K" if key else "B", piece.ljust(4, b"\0").hex(),
                    f"{(15 << (4-len(piece))) & 15:x}",
                    int(final and index == len(data) and not terminator),
                    self.rng.randrange(3) if gaps else 0)
        if final and (not data or terminator):
            self.op("K" if key else "B", "00000000", 0, 1, 0)

    def init(self, key):
        self.op("C", 5)
        if key is not None:
            self.op("C", 1)
            self.stream(key, key=True)
        self.op("C", 0 if key is None else 2)

    def answer(self, expected):
        require(self.name not in self.results, f"Repeated case label: {self.name}")
        self.results[self.name] = expected.hex()
        self.op("D", expected.hex(), self.rng.randrange(2, 8))

    def save(self, slot, expected):
        self.op("S", slot, f"{expected:0384x}")
        self.saves += 1

    def restore(self, slot):
        self.op("R", slot)
        self.restores += 1

    def fault(self):
        self.op("F")
        self.faults += 1

    def vector(self, vector):
        from model import context

        self.label(vector.id)
        self.init(vector.key)
        if vector.id in ("sha_pad_56", "hmac_seeded_65"):
            self.stream(vector.data[:12], final=False)
            self.save(0, context(vector.data[:12], vector.key))
            self.op("C", 5)
            self.restore(0)
            self.stream(vector.data[12:])
        else:
            self.stream(vector.data)
        self.answer(vector.expected)

    def write(self, path):
        path.write_text("\n".join(self.ops) + "\n", encoding="ascii")
        return path

    def report(self, text):
        rows = re.findall(r"^DIGEST case=(\S+) observed=([0-9a-f]{64}) error=0 cycles=(\d+)$", text, re.M)
        require(len(rows) == len(self.results) and {n: d for n, d, _ in rows} == self.results,
                "Missing, duplicate, or different core digest observations")
        totals = re.search(r"^PASS CORE partial=(\d+) digests=(\d+) saves=(\d+) restores=(\d+)"
                           r" faults=(\d+) launches=(\d+) cycles=(\d+)$", text, re.M)
        require(totals is not None, "Missing core completion record")
        partial, digests, saves, restores, faults, launches, cycles = map(int, totals.groups())
        require((partial, digests, saves, restores, faults) ==
                (int(self.partial), len(self.results), self.saves, self.restores, self.faults),
                "Core completion record does not match the scheduled cases")
        return {"sha_hmac": [{"id": n, "output_hex": d, "error": 0, "core_cycles": int(c)}
                             for n, d, c in rows],
                "saves": saves, "restores": restores, "faults": faults,
                "compressor_launches": launches, "simulation_cycles": cycles}


def vector(name, message, key=None):
    return Vector(name, message, key, reference(message, key))


def rfc_vectors():
    long_key = b"\xaa" * 131
    return [
        vector("rfc4231_1", b"Hi There", b"\x0b" * 20),
        vector("rfc4231_2", b"what do ya want for nothing?", b"Jefe"),
        vector("rfc4231_3", b"\xdd" * 50, b"\xaa" * 20),
        vector("rfc4231_4", b"\xcd" * 50, bytes(range(1, 26))),
        vector("rfc4231_5", b"Test With Truncation", b"\x0c" * 20),
        vector("rfc4231_6", b"Test Using Larger Than Block-Size Key - Hash Key First", long_key),
        vector("rfc4231_7", b"This is a test using a larger than block-size key and a larger "
               b"than block-size data. The key needs to be hashed before being used by the HMAC algorithm.",
               long_key),
    ]


def core_directed(vectors, partial):
    from model import HMAC_LIMIT, SHA_LIMIT, IV, context, finish, key_seeds

    plan = CorePlan(partial=partial)
    for case in [*vectors, *rfc_vectors()]:
        plan.vector(case)
    require(plan.results["rfc4231_5"].startswith("a3b6167473100ee06e0c796c2955552b"),
            "RFC 4231 case 5 truncation prefix does not match RFC")
    if not partial:
        plan.label("sha_million_a")
        plan.init(None)
        plan.op("T", 249999, "61616161")
        plan.stream(b"aaaa")
        plan.answer(reference(b"a" * 1_000_000, None))
    plan.label("command_stream_priority")
    plan.op("P")
    plan.stream(b"abc")
    plan.answer(vectors[1].expected)
    plan.label("cancel_at_digest_completion")
    plan.stream(b"abc")
    plan.op("A")
    plan.stream(b"abc")
    plan.answer(vectors[1].expected)
    plan.label("async_reset_during_hash")
    plan.stream(b"abc")
    plan.op("N")
    plan.stream(b"abc")
    plan.answer(vectors[1].expected)

    for operation in (6, 7, 2):
        plan.label(f"illegal_command_{operation}")
        plan.op("C", 5)
        plan.op("C", operation)
        plan.fault()
    for mask, final in [(1, 1), (10, 1), (7, 0), (0, 0)] + ([] if partial else [(8, 0)]):
        for key in (False, True):
            plan.label(f"invalid_keep_{mask}_{final}_{int(key)}")
            plan.init(None)
            if key:
                plan.op("C", 1)
            plan.op("K" if key else "B", "aabbccdd", f"{mask:x}", final, 0)
            plan.fault()
    plan.label("terminator_after_data")
    plan.init(None)
    plan.stream(b"abcd", final=False)
    plan.op("B", "00000000", 0, 1, 0)
    if partial:
        plan.answer(reference(b"abcd", None))
    else:
        plan.fault()
    plan.label("key_terminator_after_data")
    plan.init(None)
    plan.op("C", 1)
    plan.stream(b"abcd", key=True, final=False)
    plan.op("K", "00000000", 0, 1, 0)
    if partial:
        plan.op("C", 2)
        plan.stream(b"abc")
        plan.answer(reference(b"abc", b"abcd"))
    else:
        plan.fault()
    for bit in (0, 32, 42, 1400, 112, 888, 40, 120, 376):
        plan.label(f"reject_context_bit_{bit}")
        plan.init(None)
        plan.op("X", f"{context(b'abcd') ^ (1 << bit):0384x}")
        plan.fault()
    for mode, limit, key in (("sha", SHA_LIMIT, None), ("hmac", HMAC_LIMIT, b"context-key")):
        tail = b"q" * 62
        ctx = context(tail, key, count=limit-1)
        plan.label(f"{mode}_exact_maximum")
        plan.init(None)
        plan.op("X", f"{ctx:0384x}")
        plan.stream(b"z")
        if key is None:
            plan.answer(finish(IV, tail + b"z", limit))
        else:
            inner, outer = key_seeds(key)
            plan.answer(finish(outer, finish(inner, tail + b"z", limit + 64), 96))
        plan.label(f"{mode}_whole_beat_overflow")
        plan.init(None)
        plan.op("X", f"{ctx:0384x}")
        plan.op("B", "00010203", "f", 1, 0)
        plan.fault()
    plan.label("key_whole_beat_overflow_deposit")
    plan.init(None)
    plan.op("C", 1)
    plan.op("Y")
    plan.fault()
    plan.op("N")
    plan.vector(vector("reset_clears_fault", b"abc"))
    return plan


def core_seed(seed, partial):
    from model import context

    plan = CorePlan(seed, partial)
    rng = plan.rng
    sizes = [0, 1, 2, 3, 4, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129]
    for mode in ("sha", "hmac"):
        for i in range(100):
            size = sizes[i] if i < len(sizes) else rng.randrange(1025)
            key_size = sizes[i] if i < len(sizes) else rng.randrange(145)
            key = None if mode == "sha" else rng.randbytes(key_size)
            plan.vector(vector(f"{mode}_{i:03d}", rng.randbytes(size), key))

    keys = [None, b"", rng.randbytes(64), rng.randbytes(65)]
    data = [rng.randbytes(25 * 8 + 4 + i) for i in range(4)]
    for slot in range(4):
        plan.label(f"context_init_{slot}")
        plan.init(keys[slot])
        plan.save(slot, context(b"", keys[slot]))
    for fence in range(25):
        for slot in rng.sample(range(4), 4):
            plan.label(f"context_switch_{fence:02d}_{slot}")
            plan.op("C", 5)
            plan.restore(slot)
            plan.stream(data[slot][fence*8:(fence+1)*8], final=False)
            plan.save(slot, context(data[slot][:(fence+1)*8], keys[slot]))
    for slot in range(4):
        plan.label(f"context_final_{slot}")
        plan.op("C", 5)
        plan.restore(slot)
        plan.stream(data[slot][25*8:])
        plan.answer(reference(data[slot], keys[slot]))
    return plan


def four_state(folder, deadline):
    binary = folder / "four-state.vvp"
    run(["iverilog", "-g2012", "-DFOUR_STATE", "-s", "core_tb", "-o", binary,
         *CORE, "tests/core_tb.sv"], folder, "four-state-build", deadline)
    output = run(["vvp", binary], folder, "four-state-pass", deadline)
    require("PASS FOUR_STATE" in output, "Four-state assertion smoke did not complete")
    for mode in ("x", "z"):
        run(["vvp", binary, f"+inject_{mode}"], folder, f"four-state-{mode}", deadline,
            failure="UNKNOWN_ACTIVE_INGRESS")
    return {"tool": "iverilog/vvp", "idle_unknowns": "pass", "active_x": "detected", "active_z": "detected"}


def behavior(vectors, folder, deadline):
    from model import crosscheck

    crosscheck()

    def variant(partial):
        work = folder / f"partial-{int(partial)}"
        work.mkdir()
        plans = [core_directed(vectors, partial), *(core_seed(seed, partial) for seed in SEEDS)]
        scripts = [p.write(work / f"{name}.txt") for p, name in
                   zip(plans, ("directed", *SEEDS), strict=True)]
        # Compile and exercise one seed in the helper, then reuse the executable.
        receipt = build_sim(work, "core_tb", [*CORE, "tests/core_tb.sv"], scripts[1],
                            deadline, defines=("PARTIAL_MODE",) if partial else (),
                            jobs=min(12, max(1, cpu_slots() // 2)), tasks_left=2)
        order = [1, 0, 2, 3]
        observed = observe_sim(receipt, scripts[1], [scripts[i] for i in order[1:]], work, deadline)
        for row, i in zip(observed, order, strict=True):
            row.update(plans[i].report(row.pop("text")), seed=None if i == 0 else SEEDS[i-1])
        return {"partial_beats": int(partial), "simulation_receipt": receipt["receipt"], "cases": observed}

    return {"context_model_crosschecked": True,
            "four_state": four_state(folder, deadline),
            "cells": parallel(variant, [False, True], workers=min(2, cpu_slots()))}


def compatibility(vectors, folder, deadline):
    ref = TESTS / "reference"
    provenance = json.loads((ref / "h1_provenance.json").read_bytes())
    paths = sorted(ref.glob("rivet_h1_*.sv"))
    require(len(paths) == 5 and {p.name: digest_file(p) for p in paths} == provenance["rtl_sha256"],
            "Pinned H1 SHA reference is absent or differs from its accepted input binding")
    plan = CorePlan(89)
    rng = plan.rng
    directed = [v for v in vectors if v.key is None]
    sizes = [1, 2, 4, 57, 63, 65, 119, 120, 128, 129]
    directed += [vector(f"common_{i:03d}", rng.randbytes(sizes[i] if i < len(sizes) else rng.randrange(1025)))
                 for i in range(100)]
    for case in directed:
        plan.label(case.id)
        plan.stream(case.data)
        plan.answer(case.expected)
    for i, (keep, last) in enumerate(((1, 1), (10, 1), (12, 0), (0, 0), (0, 1))):
        plan.label(f"compat_invalid_{i}")
        if keep == 0 and last:
            plan.stream(b"abcd", final=False)
        plan.op("B", "11223344", f"{keep:x}", last, 0)
        plan.fault()
        plan.op("N")
    plan.label("compat_reset_in_flight")
    plan.stream(b"old")
    plan.op("W", 12)
    plan.op("N")
    plan.stream(b"abc")
    plan.answer(vectors[1].expected)
    script = plan.write(folder / "compat.txt")
    receipt = build_sim(folder, "compat_tb", [*CORE, *(p.relative_to(ROOT).as_posix() for p in paths),
                                               "tests/compat_tb.sv"], script, deadline, jobs=min(12, cpu_slots()))
    text = Path(receipt["phases"]["run"]["stdout"]).read_text()
    rows = re.findall(r"^COMPAT case=(\S+) h1=([0-9a-f]{64}) h2=([0-9a-f]{64}) error=00$", text, re.M)
    require(len(rows) == len(plan.results) and {n: v for n, v, _ in rows} == plan.results
            and all(a == b for _, a, b in rows)
            and f"PASS COMPAT digests={len(rows)} faults={plan.faults}" in text,
            "H1/H2 compatibility observations did not match all expected rows and fault cases")
    return {"h1_reference": provenance, "simulation_receipt": receipt["receipt"],
            "matched_sha_jobs": len(rows), "directed_faults": plan.faults,
            "observations": [{"id": n, "h1": a, "h2": b, "error": 0} for n, a, b in rows]}


class ShellPlan:
    def __init__(self):
        self.ops = []
        self.results = {}
        self.batches = []
        self.saves = self.restores = self.faults = 0

    def op(self, *fields):
        self.ops.append(" ".join(map(str, fields)))

    def label(self, name):
        self.name = name
        self.op("L", name)

    def stream(self, data, *, key=False, final=True):
        require(final or len(data) % 4 == 0, "Invalid non-final programmed beat")
        for offset in range(0, max(1, len(data)), 4):
            part = data[offset:offset+4]
            self.op("K" if key else "B", part.ljust(4, b"\0").hex(),
                    f"{(15 << (4-len(part))) & 15:x}", int(final and offset + len(part) == len(data)))

    def initiate(self, key, *, load=True):
        if key is not None and load:
            self.op("C", 1)
            self.stream(key, key=True)
        self.op("C", 2 if key is not None else 0)

    def expect(self, digest, count, source=0):
        self.results[self.name] = (digest.hex(), count, source)
        self.op("D", digest.hex(), count)

    def save(self, slot, expected):
        self.saves += 1
        self.op("S", slot, f"{expected:0384x}")

    def restore(self, slot):
        self.restores += 1
        self.op("R", slot)

    def fault(self, code, suppress=True):
        self.faults += 1
        self.op("F", code, int(suppress))

    def write(self, path):
        path.write_text("\n".join(self.ops) + "\n", encoding="ascii")
        return path

    def report(self, text, width):
        rows = re.findall(r"^SHELL case=(\S+) digest=([0-9a-f]{64}) error=0 bytes=(\d+)"
                          r" role_cycles=(\d+) source=(\d+)$", text, re.M)
        require(len(rows) == len(self.results) and
                {name: (hexval, int(size), int(source)) for name, hexval, size, _, source in rows}
                == self.results and all(int(cycles) for _, _, _, cycles, _ in rows),
                "Unmatched SoftShell digest, byte counter or transport observation")
        batches = re.findall(r"^BATCH id=(\S+) cycles=(\d+) ddr_stalls=(\d+) pcie_stalls=(\d+)"
                             r" ingress_stalls=(\d+)$", text, re.M)
        require([row[0] for row in batches] == self.batches, "Incomplete SoftShell batch counters")
        require(f"PASS SHELL width={width} digests={len(rows)} saves={self.saves} restores={self.restores} "
                f"faults={self.faults} batches={len(batches)}" in text, "Incomplete SoftShell execution record")
        return {"vectors": [{"id": name, "output_hex": value, "error": 0, "accepted_bytes": int(size),
                             "cycles_since_last_command_or_restore": int(cycles), "source": int(source)}
                            for name, value, size, cycles, source in rows],
                "saves": self.saves, "restores": self.restores, "faults": self.faults,
                "batches": [{"id": n, "simulated_cycles": int(c), "ddr_stall_cycles": int(d),
                             "pcie_stall_cycles": int(p), "programmed_ingress_stall_cycles": int(i)}
                            for n, c, d, p, i in batches]}


def shell_directed(oracle):
    from model import context

    test = ShellPlan()
    for row in oracle:
        test.label(row.id)
        test.op("Z")
        test.initiate(row.key)
        if row.id == "sha_pad_56":
            test.stream(row.data[:28], final=False)
            test.save(0, context(row.data[:28]))
            test.op("Z")
            test.restore(0)
            test.op("W", "57", 0)
            test.stream(row.data[28:])
            test.expect(row.expected, len(row.data) - 28)
        else:
            test.stream(row.data)
            test.expect(row.expected, len(row.data))
    for name, ddr, pcie in (("ddr_offline", 1, 0), ("pcie_offline", 0, 1), ("both_offline", 1, 1)):
        test.label(name)
        test.op("H", ddr, pcie)
        test.op("Z")
        test.op("W", 8, 0)
        test.initiate(None)
        test.op("U", "30")
        test.op("W", 7, 1)
        test.stream(b"abc")
        test.expect(oracle[1].expected, 3)
    test.op("H", 0, 0)
    test.label("isolated_bus_reset_mid_programmed_ingress")
    test.op("Z")
    test.initiate(None)
    test.stream(b"abcd", final=False)
    test.op("H", 1, 1)
    test.stream(b"e")
    test.expect(reference(b"abcde", None), 5)
    test.op("H", 0, 0)

    def bulk(name, source, address, length, style, interrupt=None):
        test.label(name)
        test.op("Z")
        test.op("G", name)
        test.batches.append(name)
        test.op("T", source, f"{address:x}", length, "10000040", style, int(interrupt is not None))
        if interrupt is not None:
            test.op("I", interrupt)
            test.faults += int(interrupt != 3)
        else:
            msg = bytes(((a >> 8) ^ (a >> 3) ^ (a * 77) ^ 0x5a) & 255
                        for a in range(address, address + length))
            test.expect(reference(msg, None), length, source)
        test.op("Q")

    bulk("ddr_same_edge", 1, 0x1000, 257, 0)
    bulk("ddr_stalled_page_split", 1, 0xfc0, 513, 1)
    bulk("ddr_last_legal_result_line", 1, 0x7fffff80, 64, 1)
    bulk("ddr_empty", 1, 0x7fffffc0, 0, 1)
    bulk("pcie_same_edge", 2, 0x2000, 193, 0)
    bulk("pcie_stalled_page_split", 2, 0xfe0, 577, 1)
    bulk("pcie_empty", 2, 0x1fe0, 0, 0)
    bulk("cancel_ddr_read", 1, 0x1000, 255, 1, 0)
    bulk("cancel_pcie_read", 2, 0x2000, 255, 1, 0)
    bulk("reset_ddr_read", 1, 0x1000, 255, 1, 1)
    bulk("reset_pcie_read", 2, 0x2000, 255, 1, 2)
    bulk("reset_core_read", 1, 0x1000, 255, 1, 3)
    bulk("error_pcie_read", 2, 0x2000, 255, 1, 4)
    bulk("recover_pcie_then_new_job", 2, 0x3fc0, 201, 1)

    for name, mode, addr, size, dest in (
        ("reserved_line_overflow", 1, 0x7fffffc0, 1, 0x80),
        ("address_overflow", 2, 0xffffffffffffffe0, 64, 0x80),
        ("ddr_alignment", 1, 0x1020, 100, 0x80),
        ("pcie_alignment", 2, 0x1001, 100, 0x80),
        ("job_length_overflow", 2, 0x1000, 0x3ffffe1, 0x80),
        ("host_result_alignment", 1, 0x1000, 1, 0x81),
    ):
        test.label(name)
        test.op("Z")
        for register, value in ((8, mode), (9, addr), (10, size), (11, dest), (7, 1)):
            test.op("W", f"{register:x}", f"{value:x}")
        test.fault(4)
    for name, register, value, failure in (("early_ack", 6, 1, 5), ("invalid_write", 0, 0, 1),
                                           ("invalid_source", 8, 3, 4)):
        test.label(name)
        test.op("Z")
        test.op("W", f"{register:x}", value)
        test.fault(failure)
    test.label("occupied_ingress")
    test.op("Z")
    test.stream(b"abc")
    test.op("U", "82")
    test.op("W", 5, "1e61626300")
    test.op("W", 5, "1e61626300")
    test.fault(2, suppress=False)
    test.op("Z")
    test.label("post_fault_programmed_recovery")
    test.stream(b"abc")
    test.expect(oracle[1].expected, 3)
    return test


def shell_performance(group, repetitions, warmup):
    from model import context

    plan = ShellPlan()
    for rep in range(-warmup, repetitions):
        name = f"{group.id}_{'warm' + str(-rep) if rep < 0 else rep}"
        plan.op("G", name)
        plan.batches.append(name)
        plan.op("Z")
        live_key = -1
        for stage in group.stages:
            for chunk in stage:
                job = group.jobs[chunk.job]
                item = job.vector
                slot = chunk.job % 4
                plan.label(f"{item.id}_{rep}")
                if not chunk.first:
                    plan.op("Z")
                    plan.restore(slot)
                    live_key = job.key_slot
                elif live_key != job.key_slot:
                    plan.op("Z")
                    plan.initiate(item.key)
                    live_key = job.key_slot
                else:
                    plan.initiate(item.key, load=False)
                plan.stream(item.data[chunk.start:chunk.end], final=chunk.last)
                if chunk.last:
                    plan.expect(item.expected, chunk.end - chunk.start)
                else:
                    plan.save(slot, context(item.data[:chunk.end], item.key))
        plan.op("Q")
    return plan


def integration(vectors, folder, deadline):
    from perf import corpus, encode_corpus, sample_stats

    profile, groups = corpus(vectors)
    warmup = profile["warmup_batches"]
    repetitions = profile["sample_batches"]
    data = folder / "workloads.txt"
    encode_corpus(data, profile, groups)
    manifest = json.loads((ROOT / "rtl/longspeak_sources.json").read_bytes())
    require(manifest["schema"] == "vulcan-longspeak-sources/v1", "Invalid platform RTL manifest")
    manifest_sources = manifest["sources"]
    require(len(manifest_sources) == len(set(manifest_sources)) and
            set(manifest_sources) == {str(p.relative_to(ROOT)) for p in (ROOT / "rtl").glob("*.sv")}
            | {"rtl/vulcan_role.sdc"}, "Incomplete or out-of-scope RTL manifest")
    sources = ["fpga/longspeak/Types/ShellTypes.sv",
               *(p for p in manifest_sources if p.endswith(".sv")),
               "fpga/longspeak/longspeak_dma_cdc.sv", "fpga/longspeak/SoftShell.sv", "tests/shell_tb.sv"]
    plans = [shell_directed(vectors), *(shell_performance(g, repetitions, warmup) for g in groups)]
    scripts = [p.write(folder / f"{n}.txt") for p, n in zip(plans, ["directed", *(g.id for g in groups)], strict=True)]

    def variant(width):
        work = folder / str(width)
        work.mkdir()
        # A board-corpus shard establishes the build; the other work stays independent of a directed failure.
        receipt = build_sim(work, "shell_tb", sources, scripts[-1], deadline,
                            defines=("USE_ECC_DDR",) if width == 512 else (), vendor=True,
                            jobs=min(12, max(1, cpu_slots() // 2)), tasks_left=2)
        first, *others = observe_sim(receipt, scripts[-1], scripts[:-1], work, deadline)
        rows = [*others, first]
        for detail, plan in zip(rows, plans, strict=True):
            detail.update(plan.report(detail.pop("text"), width))
        for detail, group in zip(rows[1:], groups, strict=True):
            samples = [10 * row["simulated_cycles"] for row in detail["batches"][warmup:]]
            require(len(samples) == repetitions and all(samples), "Incomplete FPGA estimate samples")
            detail.update(id=group.id, workload_sha256=group.sha256, message_bytes=group.message_bytes,
                          batch_jobs=len(group.jobs), key_loads=len(group.keys),
                          context_checkpoints=sum(not c.last for stage in group.stages for c in stage),
                          simulated_100mhz_estimate=sample_stats(samples),
                          message_bytes_per_second_100mhz_estimate=group.message_bytes * 1e9 /
                          sorted(samples)[len(samples)//2])
        return {"ddr_bits": width, "simulation_receipt": receipt["receipt"],
                "directed": rows[0], "workloads": rows[1:]}

    return {"clock_hz_estimate_basis": 100_000_000, "metrics_not_measured_on_board": True,
            "corpus_sha256": digest_file(data), "warmup_batches": warmup, "sample_batches": repetitions,
            "variants": parallel(variant, [512, 576], workers=min(2, cpu_slots()))}


def board_projection(vector):
    return {"inputs": {"message_hex": vector.data.hex(),
                       "key_hex": None if vector.key is None else vector.key.hex(),
                       "save_prefix_bytes": 28 if vector.id == "sha_pad_56" else 0}}


def file_binding(path):
    return {"path": path.relative_to(ROOT).as_posix(), "sha256": digest_file(path)}


def board_contract(vectors, golden):
    reference_file = PLATFORM / "host-board-reference.json"
    spec = json.loads(reference_file.read_bytes())
    shape = spec["board_hil_json_contract"]["required_top_level_fields"]
    profile = TESTS / "platform_config.json"
    config = json.loads(profile.read_bytes())
    require(config == spec["platform_config_template"], "Platform config differs from official template")
    require((TESTS / "collector.py").read_text() == spec["collector_entrypoint"]["exact_python_source"],
            "Collector is not the exact managed Runtime shim")
    for item in ("prior_campaign", "prior_campaign_result", "prior_image"):
        expected = config.get(f"{item}_sha256", spec["prior_image_sha256"])
        require(digest_file(ROOT / config[item]) == expected, f"NETSYS17 input identity mismatch: {item}")
    descriptor = json.loads((ROOT / "fpga/board_hil.json").read_bytes())
    require(set(descriptor) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"},
            "Unexpected board descriptor fields")
    require(descriptor["expected_magic_hex"] == MAGIC and descriptor["runs"] == 3,
            "Wrong board identification or run count")
    collector = shape["native_collector"] | {
        "configuration": file_binding(profile), "api_sources": [file_binding(reference_file)],
        "workload_sources": {"business_script": file_binding(TESTS / "business-test.ps1"),
                             "companion": file_binding(TESTS / "Workload.cs")},
    }
    require(descriptor["native_collector"] == collector, "Managed collector bindings differ")
    plan = descriptor["experiment_plan"]
    require(set(plan) == {"protocol", "workload_protocol", "vectors"} and
            (plan["protocol"], plan["workload_protocol"]) == ("reviewed-native-v1", "softreg-readback/v1"),
            "Wrong board workload protocol")
    by_id = {v.id: v for v in vectors}
    require([row["id"] for row in plan["vectors"]] == list(BOARD_IDS), "Wrong or repeated board vectors")
    for row in plan["vectors"]:
        name = row["id"]
        input_path = TESTS / "board_vectors" / f"{name}.json"
        output_path = input_path.with_suffix(".bin")
        require(row == {"id": name, "input": file_binding(input_path),
                        "expected": file_binding(output_path), "oracle_source": file_binding(golden),
                        "comparison": {"format": "bytes"}}, f"Invalid board bindings: {name}")
        require(json.loads(input_path.read_bytes()) == board_projection(by_id[name]) and
                output_path.read_bytes() == by_id[name].expected, f"Wrong frozen projection: {name}")
    return {"physical_execution": False, "managed_board_owner": True,
            "expected_magic": MAGIC, "runs": 3, "vectors": plan["vectors"]}


def bound_inputs(check, golden):
    paths = [Path(__file__), golden, golden.with_name("rivet_h2_oracle_message.bin")]
    if check == "board_contract":
        paths += [ROOT / "fpga/board_hil.json", *PLATFORM.glob("*.json"), PLATFORM / "prior-image.rpd",
                  *(TESTS / name for name in ("collector.py", "platform_config.json", "business-test.ps1",
                                               "Workload.cs")), *sorted((TESTS / "board_vectors").glob("*"))]
    else:
        paths.append(TESTS / "model.py")
    if check in {"behavior", "compatibility", "integration", "defects"}:
        paths += sorted((ROOT / "rtl").glob("*.sv"))
    if check in {"behavior", "defects"}:
        paths.append(TESTS / "core_tb.sv")
    if check == "defects":
        paths.append(TESTS / "defects.py")
    if check == "compatibility":
        paths += [TESTS / "compat_tb.sv", *sorted((TESTS / "reference").glob("rivet_h1_*.sv")),
                  TESTS / "reference/h1_provenance.json"]
    if check in {"integration", "matched_cpu", "matched_gpu"}:
        paths += [TESTS / "perf.py", TESTS / "performance_workloads.json"]
    if check == "integration":
        paths += [TESTS / "shell_tb.sv", ROOT / "rtl/longspeak_sources.json", ROOT / "rtl/vulcan_role.sdc",
                  *(ROOT / "fpga/longspeak" / p for p in
                    ("SoftShell.sv", "Types/ShellTypes.sv", "longspeak_dma_cdc.sv"))]
    if check in {"matched_cpu", "matched_gpu"}:
        paths.append(TESTS / {"matched_cpu": "matched_cpu.cpp", "matched_gpu": "matched_gpu.cu"}[check])
    return {path.relative_to(ROOT).as_posix(): digest_file(path) for path in paths}


def main(argv=None):
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--check", choices=LIMITS, required=True)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--nvcc")
    args = parser.parse_args(argv)
    if (args.check == "matched_gpu" and args.nvcc != NVCC) or (args.check != "matched_gpu" and args.nvcc is not None):
        parser.error(f"--nvcc {NVCC} is required only for matched_gpu")
    evidence = ROOT / "evidence"
    output = args.output.resolve()
    if not output.is_relative_to(evidence) or output == evidence or output.exists():
        parser.error("--output must be a fresh path under evidence/")
    output.parent.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix=f"{args.check}-", dir=evidence))
    result = {"schema": "rivet-h2-verification/v1", "check": args.check,
              "run_directory": folder.relative_to(ROOT).as_posix(), "physical_execution": False}
    try:
        deadline = Deadline(args.check)
        golden = args.golden.resolve(strict=True)
        inputs = bound_inputs(args.check, golden)
        vectors = read_oracle(golden)
        result.update(input_sha256=inputs, oracle_rows_crosschecked=[v.id for v in vectors])
        if args.check == "behavior":
            details = behavior(vectors, folder, deadline)
        elif args.check == "compatibility":
            details = compatibility(vectors, folder, deadline)
        elif args.check == "integration":
            details = integration(vectors, folder, deadline)
        elif args.check == "board_contract":
            details = board_contract(vectors, golden)
        elif args.check == "defects":
            from defects import exercise
            details = exercise(vectors, folder, deadline)
        else:
            from perf import benchmark
            details = benchmark(args.check, vectors, folder, deadline, nvcc=args.nvcc)
        require(bound_inputs(args.check, golden) == inputs, "A bound source changed during execution")
        result.update(status="passed", passed=True, details=details)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        result.update(status="failed", passed=False, first_failure=str(error))
        print(str(error), file=sys.stderr)
    with output.open("x") as stream:
        json.dump(result, stream, indent=2)
        stream.write("\n")
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    sys.modules.setdefault("verify", sys.modules[__name__])
    raise SystemExit(main())
