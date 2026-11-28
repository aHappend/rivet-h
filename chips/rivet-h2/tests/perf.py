"""Shared byte, key, batch and context schedule for RTL and both native baselines."""

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import statistics

from verify import BOARD_IDS, GPU_UUID, NVCC, TESTS, digest_file, require, run, vector


@dataclass(frozen=True)
class Job:
    vector: object
    key_slot: int


@dataclass(frozen=True)
class Chunk:
    job: int
    start: int
    end: int
    first: bool
    last: bool


@dataclass
class Group:
    id: str
    keys: list
    jobs: list
    stages: list

    @property
    def message_bytes(self):
        return sum(len(job.vector.data) for job in self.jobs)

    def encode(self):
        yield f"{self.id} {len(self.jobs)} {len(self.keys)} {len(self.stages)}"
        yield from (key.hex() or "-" for key in self.keys)
        yield from (f"{j.vector.id} {j.key_slot} {j.vector.data.hex() or '-'}" for j in self.jobs)
        for stage in self.stages:
            yield str(len(stage))
            yield from (f"{c.job} {c.start} {c.end - c.start} {int(c.first)} {int(c.last)}"
                        for c in stage)

    @property
    def sha256(self):
        return hashlib.sha256(("\n".join(self.encode()) + "\n").encode("ascii")).hexdigest()


def corpus(oracle):
    profile = json.loads((TESTS / "performance_workloads.json").read_bytes())
    require(profile["schema"] == "rivet-h2-matched-workloads/v1", "Unexpected workload schema")
    seed = bytes.fromhex(profile["seed"])
    by_id = {row.id: row for row in oracle}
    groups = []
    for row in profile["workloads"]:
        name = row["id"]
        keys, jobs, cuts = [], [], []

        def deterministic(label, size):
            return hashlib.shake_256(seed + b":" + f"{name}:{label}".encode("ascii")).digest(size)

        def add(case, reuse):
            if case.key is None:
                slot = -1
            elif reuse and case.key in keys:
                slot = keys.index(case.key)
            else:
                slot = len(keys)
                keys.append(case.key)
            jobs.append(Job(case, slot))

        if "oracle_rows" in row:
            require(tuple(row["oracle_rows"]) == BOARD_IDS, "Board corpus must use all three bound rows")
            for name_id in row["oracle_rows"]:
                add(by_id[name_id], False)
                cuts.append((28,) if name_id == "sha_pad_56" else ())
            lanes = 1
        else:
            lanes = row["lanes"]
            require(lanes in (1, 4) and row["jobs"] >= lanes and row["sizes"], "Invalid batch geometry")
            for i in range(row["jobs"]):
                length = row["sizes"][i % len(row["sizes"])]
                key_size = row["keys"][i % len(row["keys"])] if row["keys"] else -1
                label = f"{i:03d}"
                key_id = f"shared:{key_size}" if row["reuse"] else label
                key = None if key_size < 0 else deterministic(f"key:{key_id}", key_size)
                add(vector(f"{name}_{label}", deterministic(f"message:{label}", length), key), row["reuse"])
                cuts.append((64, 128, 192) if lanes == 4 else ())

        stages = []
        if lanes == 1 and not any(cuts):
            # Independent records form one parallelizable batch; FPGA serializes that same batch.
            stages.append(tuple(Chunk(i, 0, len(j.vector.data), True, True) for i, j in enumerate(jobs)))
        else:
            for offset in range(0, len(jobs), lanes):
                window = []
                for i in range(offset, min(offset + lanes, len(jobs))):
                    lengths = (0, *cuts[i], len(jobs[i].vector.data))
                    require(list(lengths) == sorted(set(lengths)), "Invalid context cut schedule")
                    window.append([Chunk(i, a, b, j == 0, j == len(lengths) - 2)
                                   for j, (a, b) in enumerate(zip(lengths, lengths[1:]))])
                for stage in range(max(map(len, window))):
                    stages.append(tuple(w[stage] for w in window if stage < len(w)))
        groups.append(Group(name, keys, jobs, stages))
    require(len({g.id for g in groups}) == len(groups), "Repeated performance workload")
    return profile, groups


def encode_corpus(path, profile, groups):
    header = f"RVT1 {profile['warmup_batches']} {profile['sample_batches']} {len(groups)}\n"
    path.write_text(header + "".join("\n".join(group.encode()) + "\n" for group in groups), encoding="ascii")


def sample_stats(samples):
    ordered = sorted(samples)
    return {"minimum_ns": ordered[0], "median_ns": statistics.median(ordered),
            "p90_ns": statistics.quantiles(ordered, n=10, method="inclusive")[8] if len(ordered) > 1 else ordered[0],
            "maximum_ns": ordered[-1], "samples_ns": samples}


def benchmark(check, oracle, folder, deadline, *, nvcc=None):
    profile, groups = corpus(oracle)
    data = folder / "workloads.txt"
    encode_corpus(data, profile, groups)
    binary = folder / "matched"
    if check == "matched_cpu":
        from platform import processor

        compiler = run(["g++", "--version"], folder, "compiler", deadline).splitlines()[0]
        flags = ["-O3", "-std=c++17", str(TESTS / "matched_cpu.cpp"), "-l:libcrypto.so.3", "-o", str(binary)]
        run(["g++", *flags], folder, "build", deadline)
        models = [line.split(":", 1)[1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                  if line.startswith("model name")]
        affinity = os.sched_getaffinity(0)
        selected = min(affinity)
        device = {"cpu": processor() or next(iter(models), "unknown"), "threads": 1,
                  "runtime_affinity": sorted(affinity), "sampling_cpu": selected}
    else:
        require(nvcc == NVCC, "CUDA compiler is not the admitted version")
        require(os.environ.get("CUDA_VISIBLE_DEVICES") == GPU_UUID, "Runtime-managed GPU UUID lease required")
        require(os.environ.get("VULCAN_EXECUTION_DEADLINE"), "Runtime GPU execution deadline is not bound")
        inventory = run(["nvidia-smi", "--query-gpu=uuid,name,driver_version,compute_cap", "--format=csv,noheader"],
                        folder, "gpu-inventory", deadline)
        matches = [list(map(str.strip, line.split(",", 3))) for line in inventory.splitlines()
                   if line.split(",", 1)[0].strip() == GPU_UUID]
        require(len(matches) == 1 and len(matches[0]) == 4, "Runtime-bound GPU no longer appears in inventory")
        major, minor = matches[0][3].split(".")
        require(major.isdecimal() and minor.isdecimal(), "GPU compute capability is not known")
        arch = f"{int(major)}{int(minor)}"
        compiler = run([nvcc, "--version"], folder, "compiler", deadline).strip()
        flags = ["-O3", "-std=c++17", "-gencode", f"arch=compute_{arch},code=sm_{arch}",
                 str(TESTS / "matched_gpu.cu"), "-o", str(binary)]
        run([nvcc, *flags], folder, "build", deadline)
        device = dict(zip(("gpu_uuid", "name", "driver_version", "compute_capability"), matches[0], strict=True))

    if check == "matched_gpu":
        text = run([binary, data], folder, "samples", deadline)
        require(f"DEVICE {GPU_UUID}\n" in text, "CUDA runtime UUID does not match the admitted lease")
    else:
        os.sched_setaffinity(0, {selected})
        try:
            text = run([binary, data], folder, "samples", deadline)
        finally:
            os.sched_setaffinity(0, affinity)
        identifications = [line[7:] for line in text.splitlines() if line.startswith("DEVICE ")]
        require(len(identifications) == 1 and identifications[0].startswith("OpenSSL "),
                "OpenSSL CPU runner did not report its linked library identity")
        device["openssl_linked"] = identifications[0]
    warmups, samples = profile["warmup_batches"], profile["sample_batches"]
    expected = {(g.id, rep, j.vector.id): j.vector.expected.hex()
                for g in groups for rep in range(-warmups, samples) for j in g.jobs}
    observed = {}
    timings = {}
    for line in text.splitlines():
        if line.startswith("DIGEST "):
            _, name, rep, job, value = line.split()
            key = (name, int(rep), job)
            require(key not in observed and expected.get(key) == value,
                    f"Native full-digest mismatch or duplicate: {name}/{rep}/{job}")
            observed[key] = value
        if line.startswith("TIME "):
            _, name, rep, event_ns, host_ns = line.split()
            key = (name, int(rep))
            require(key not in timings, f"Duplicate native timing: {key}")
            timings[key] = float(event_ns), float(host_ns)
    require(observed == expected, "Native observations omitted one or more full digests")
    require(set(timings) == {(g.id, rep) for g in groups for rep in range(samples)} and
            all(0 < wall < float("inf") and
                (event == 0 if check == "matched_cpu" else 0 < event < float("inf"))
                for event, wall in timings.values()), "Missing or invalid native timer samples")
    results = []
    for g in groups:
        a, b = [list(values) for values in zip(*(timings[g.id, r] for r in range(samples)), strict=True)]
        wall_name = "cpu_wall" if check == "matched_cpu" else "transfer_inclusive_host_wall"
        results.append({"id": g.id, "workload_sha256": g.sha256, "batch_jobs": len(g.jobs),
                        "message_bytes": g.message_bytes, "key_loads": len(g.keys),
                        "context_checkpoints": sum(not c.last for stage in g.stages for c in stage),
                        "compared_digests": len(g.jobs) * (warmups + samples),
                        wall_name: sample_stats(b), "message_bytes_per_second_host_median":
                            g.message_bytes * 1e9 / statistics.median(b),
                        **({"cuda_event": sample_stats(a), "message_bytes_per_second_event_median":
                            g.message_bytes * 1e9 / statistics.median(a)} if check == "matched_gpu" else {})})
    return {"device": device, "compiler": compiler, "compiler_flags": flags,
            **({"compiler_sha256": digest_file(nvcc)} if nvcc else {}),
            "binary_sha256": digest_file(binary), "corpus_sha256": digest_file(data),
            "warmup_batches": warmups, "sample_batches": samples, "workloads": results}
