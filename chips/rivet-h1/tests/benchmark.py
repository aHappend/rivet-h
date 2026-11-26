#!/usr/bin/env python3
"""Matched SHA-256 CPU and CUDA benchmark; never substitutes one for the other."""

import argparse
import hashlib
import math
import os
from pathlib import Path
import platform
import re
import ssl
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from oracle import ROOT, file_binding, json_bytes, matched_batches, require


NVCC = Path("/usr/local/cuda-12.8/bin/nvcc")
WARMUPS, SAMPLES = 2, 7
GPU_UUID = re.compile(r"GPU-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")


def verify_digests(actual, vectors, sample):
    require(len(actual) == 32 * len(vectors), f"Invalid digest output count for {sample}")
    for i, vector in enumerate(vectors):
        require(actual[32*i:32*i+32] == vector.digest, f"Digest mismatch: {sample}/{vector.name}")


def stats(seconds, count, size):
    require(len(seconds) == SAMPLES and all(math.isfinite(x) and x > 0 for x in seconds),
            "Missing or nonpositive timing observations")
    return {"sample_seconds": seconds, "bytes_per_second": [size * count / x for x in seconds],
            "batch_latency_seconds": seconds, "amortized_seconds_per_message": [x / count for x in seconds]}


def cpu(vectors):
    reference = tuple(vector.data for vector in vectors)
    samples, overhead = [], []
    for index in range(WARMUPS + SAMPLES):
        start = time.perf_counter_ns()
        digests = [hashlib.sha256(data).digest() for data in reference]
        elapsed = time.perf_counter_ns() - start
        verify_digests(b"".join(digests), vectors, index)
        if index >= WARMUPS:
            samples.append(elapsed / 1e9)
            start = time.perf_counter_ns()
            iterated = [data for data in reference]
            overhead.append((time.perf_counter_ns() - start) / 1e9)
            require(len(iterated) == len(vectors), "CPU iteration count differs")
    return {"hashlib_wall": stats(samples, len(vectors), len(reference[0])),
            "iteration_only_wall": stats(overhead, len(vectors), len(reference[0]))}


def gpu(binary, scratch, vectors, uuid):
    payload = scratch / "payload.bin"
    output = scratch / "digests.bin"
    payload.write_bytes(b"".join(vector.data for vector in vectors))
    count, size = len(vectors), len(vectors[0].data)
    run = subprocess.run([str(binary), str(payload), str(output), str(count), str(size),
                          str(WARMUPS), str(SAMPLES), uuid], capture_output=True, check=True, timeout=90)
    raw = output.read_bytes()
    segment = 32 * count
    require(len(raw) == 2 * (WARMUPS + SAMPLES) * segment, "Wrong CUDA digest output size")
    for i in range(2 * (WARMUPS + SAMPLES)):
        verify_digests(raw[i*segment:(i+1)*segment], vectors, i)
    lines = run.stdout.decode("utf-8").splitlines()
    require(len(lines) == 1 + SAMPLES, "Incomplete CUDA timing or identity readback")
    identity, *timing = lines
    device = identity.split("\t")
    require(len(device) == 6 and device[0] == uuid, "CUDA runtime identity differs from admission")
    samples = [tuple(map(float, item.split())) for item in timing]
    require(len(samples) == SAMPLES and all(len(item) == 2 for item in samples), "Incomplete CUDA samples")
    output.unlink()
    return {"device": dict(zip(("uuid", "name", "cc", "sm_count", "driver_version", "runtime_version"), device)),
            "kernel_resident_event": stats([x for x, _ in samples], count, size),
            "copy_kernel_copy_wall": stats([y for _, y in samples], count, size)}


def cpu_identity():
    lines = Path("/proc/cpuinfo").read_text().splitlines()
    model = next((line.partition(":")[2].strip() for line in lines if line.startswith("model name")), None)
    require(model, "CPU model identification unavailable")
    require(hashlib.sha256.__module__ == "_hashlib", "Optimized OpenSSL SHA-256 backend unavailable")
    return {"model": model, "affinity": sorted(os.sched_getaffinity(0)), "threads": 1,
            "python": sys.version, "openssl": ssl.OPENSSL_VERSION, "os": platform.platform()}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--backend", choices=("cpu", "gpu"), required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--nvcc", type=Path)
    args = parser.parse_args()
    if (args.backend == "gpu" and args.nvcc != NVCC) or (args.backend == "cpu" and args.nvcc is not None):
        parser.error("CUDA requires --nvcc /usr/local/cuda-12.8/bin/nvcc; CPU does not accept it")
    args.out.mkdir(parents=True, exist_ok=True)
    result = {"schema": "rivet-h1-matched-benchmark/v1", "backend": args.backend,
              "warmups": WARMUPS, "samples": SAMPLES,
              "sources": [file_binding(p) for p in ("tests/oracle.py", "tests/benchmark.py")],
              "batches": []}
    with (args.out / "result.json").open("xb") as receipt:
        try:
            result["host"] = cpu_identity()
            with tempfile.TemporaryDirectory(prefix="rivet-benchmark-") as directory:
                work = Path(directory)
                if args.backend == "gpu":
                    uuid = os.environ.get("CUDA_VISIBLE_DEVICES", "")
                    require(GPU_UUID.fullmatch(uuid), "One Runtime-admitted CUDA UUID is required")
                    source = "tests/sha256_cuda.cu"
                    target = work / "rivet_sha256"
                    result["sources"].append(file_binding(source))
                    argv = [str(NVCC), "-std=c++14", "-O3", "-arch=sm_70", str(ROOT / source), "-o", str(target)]
                    result["tool"] = {
                        "version": subprocess.check_output([str(NVCC), "--version"], text=True, timeout=30),
                        "sha256": hashlib.sha256(NVCC.read_bytes()).hexdigest(), "argv": argv,
                    }
                    subprocess.run(argv, capture_output=True, check=True, timeout=180)
                for label, vectors in matched_batches():
                    size = len(vectors[0].data)
                    require(all(len(v.data) == size for v in vectors), "Batch message sizes differ")
                    payload_sha = hashlib.sha256(b"".join(v.data for v in vectors)).hexdigest()
                    digest_sha = hashlib.sha256(b"".join(v.digest for v in vectors)).hexdigest()
                    measurement = cpu(vectors) if args.backend == "cpu" else gpu(target, work, vectors, uuid)
                    result["batches"].append({"name": label, "count": len(vectors), "bytes_per_message": size,
                                              "ordered_payload_sha256": payload_sha, "digest_stream_sha256": digest_sha,
                                              "verified_samples": WARMUPS + SAMPLES, **measurement})
            result["status"] = "passed"
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            detail = getattr(error, "stderr", None)
            if detail:
                detail = detail.decode(errors="replace")
            result.update(status="failed", detail=f"{error}: {detail}" if detail else str(error))
            print(result["detail"], file=sys.stderr)
        receipt.write(json_bytes(result))
    return int(result["status"] != "passed")


if __name__ == "__main__":
    raise SystemExit(main())
