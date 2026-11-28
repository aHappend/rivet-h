#!/usr/bin/env python3
"""Verify the admitted mode-3 campaign without compiling or opening PCIe."""

import argparse
import base64
from copy import deepcopy
from datetime import datetime
import json
from pathlib import Path
import re
import struct
import sys
from time import perf_counter

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from hil_stress_oracle import STRESS_SIZES, digest, stress_payload
from oracle import MAGIC, ROOT, board_cases, case, file_binding, json_bytes, require

BOARD = "fpga/board_hil.json"
REFERENCE = "platform-inputs/netsys17/host-board-reference.json"
SCRIPT = "tests/business-test.ps1"
COMPANION = "tests/Workload.cs"
PROTOCOL = "softreg-readback/v1"
ROLE_IDENTITY = 0x0002000000025248
RUNS = 3
BEATS_PER_RECORD = 1024
PACKED_OPERATION = "ready-write-packed/v1"
TRACE_LIMIT = 2 * 1024**2
CAPTURE_LIMIT = 4 * 1024**2
RETURN_JSON_LIMIT = 16 * 1024**2
MAX_ATTEMPTS = (1 << 31) - 1
RECOVERY_RESERVE_S = 420

# These are observations of the retained six-vector campaign, not new measurements.
RETAINED_TIMING = {
    "attempt": 28,
    "physical_trace_sha256": "6c2fff5ab3746f156c3dcfeeb7e29433db4d88695919fe9d9707805301c7ca0a",
    "cold_1024_byte_row_ns": 17_564_400,
    "cold_1024_byte_row_writes": 256,
    "cold_empty_row_ns": 1_046_400,
    "business_capture_s": 6.323467700043693,
    "total_gate_s": 700.2092834229115,
}

# Payload SHA-256 identities from the hash-verified seed's board DMA descriptors
# (truncated to register 4 length) and planned FPGA cells/jobs, deduplicated.
# Embedded to keep the admitted check independent of the external seed mount.
SEED_BINDINGS = {
    "input_binding": "2b98a5c822a3b8217470e5c17e117966b9e3abe4d6f6c0074f12415ecbc1aab9",
    "fpga/board_hil.json": "4da601dccf4819ce36119d1d1350d65263ee13becc9961bf5c32cc0c8e0d7370",
    "tests/experiment-plan.json": "77634df7d9fe946a29d2e5c4c7214d7c96ba3ad6b11453ec74c1bfc4d0685477",
}
SEED_PAYLOADS = frozenset("""
011ceeee668681e01f5a39e1bc00a11f68aad45109d5fbee8d28867768fbd85a
07da4ba2bbfb7a634912f8bc549dc2f656bbbc323f90204984c466cd741f63f7
0bca3b5b2577c1341e7c61a10d9b664333ab04ed8976c8b594a75353dc2fb0ef
0fcff907a90f51bac471605824b45352258f70e4d9f9c77e6cc06bd08b79ad4c
11805bb7ca0124d466666836c67f5eb1f5c77007d35ec282e954381632b6e2d4
13c5adabaa5f3e7fc8726f7bcd7a397a9addf8dbee484e893d62f542a109033e
17a5c2f819c7de8fe0e54d4d1f94ee5bd0b5428b633a22d3f4ac1d81f93bead1
18e6650b58b492401eb65df977b3e9d4b83470be859fb8ebdcf2c331b027f32e
1bcbd97961ff28af98be3aee1ed50118e9c3b2fd0c5c0013f0f1ee63f29d7c72
1c4c6ce707233284c7b12bddc5e05a6fd6d70e1f3fe532f7aa6d1f8ad72061e2
22ead3044e6a9e75086cba01e0627cc399dce2de153807ce8bf23fa98caeaae4
30726c77ff641e29a2633c4689164298376cf322d8da842d5e2fab43bee5aeae
329dd185ebcea0bdeb78bb1ef4f281a83eebfdecc3e4e1af3f22d32fcd2d7e11
337215a73b24ce8aac6704e4ee835cc87ae011f21df67d419c398fd8700e06bf
376bd2c91619d644ba845e7692c62e1d1e3efe1929c6be01b66415ce4ecefb59
42994e88060eb79f3d7a692658e644b2f3839f6851c935882729c9353464c2c2
4bf5122f344554c53bde2ebb8cd2b7e3d1600ad631c385a5d7cce23c7785459a
538518792345508ab20cd0c50202e8c5f340feb02c6b154657e1ddd099e47ce1
5f60b4b23917f249cda10e1d2423751fb08c70471ab3716c76a91827a365a579
62c6b208ee99e1bac3c59104d128b9a53ca41898a3aa4956713721946181c97d
630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd
656154b164585d05e31725a8336a028ee5bd90562b31842e75bc2ab635c292ad
6bb65a5477d2820fde6494ead5588a476a5937771f06b0900547dfeed8c894bd
70b862086c569ac729cc8bd142b89a72c8ea65c2dde6a2c89cad2cbeb218bcb4
73c4851ccd25d4307967d39eb237611e543a82381e3a8ac7866979a47c1f53b5
785b0751fc2c53dc14a4ce3d800e69ef9ce1009eb327ccf458afe09c242c26c9
8062f69a3e19edf21d52e8ea2feced09ca582f5c3cdaa6b60c21813be22bb182
8c2574892063f995fdf756bce07f46c1a5193e54cd52837ed91e32008ccf41ac
9bcd4cd4556da2ff9a2033f032eab390681cca44824bbe9c1e75810017a78e02
9bd160ca912a76627b34b5d0c6d39cd73d85f04f1e1389649c07423b2c87da75
9fb31d1c882655fc9e2a2c363de74698776a04bd7f080342d6fe6817b484c27a
a36e2d5c1204e3f06cc0213079e46406af10cb2553f2c9fab868d70e3d6fdf0a
b78a46d9d39d9837c2b55a91f7c4e4e0a7aac0e795d33420894eb1ff0647e5c4
b7e4312e538c323b01b563f74805d5f70b68e1f983c90af957b7483e27a3d545
ba3bb62c4369fe74e7b94392d0f04ed284a7b5d7295bfa48fabdb25c01d85ab7
ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
be12dd5302c3e596863048688e13135c82401291695fa988d8f25abb224ffc73
c6f33ca74e673ca7ba7c56b0d488f8c1fc30b5383e2518881299d60abf1dfb05
cb436a382775bcc4b5921dddb0111e65e63ef60d2571362f8580b224fa8aa936
cb6862268ca7c02e7b6af558f0e3d236ce9ec7ff41cc746b2848c04c582da94e
cbc08fc607586d4370b5d78dbd32d65fd8f0027ea394ad1427a45e99463aac11
cc803ea5a1a13252e9976fc6877744b30dc5c423cc2f7256763d05a8eb1511cc
ce1d05b91e286183b34aaad1872e28ad96dd0a03584f3282f798449f11ee3762
ce7f7259ebc2f1fd6e49f3279f5a423983151c5e4f6904be5301862a38314561
ce949af2a5f5f12917c7545c0fcfe9a500c1844fedc3219d76b3f4d21986d2ce
d09a7c2ebf79d6d0c5dc9d8bf8df9131103175ffefb912292ecd35d603b3488c
d921e1c8033a32a28a566734d0dd3e585159db1284a8a347a3f0109b03ca2f18
d968c6684cf6748e40bc7de8e2b2797db81ef4d2340bbe1cb89a9e2db804c0dc
d98f6fb342714a8b9be6adb6721dc30c825fd7afc4b95ffb1fa1bebbdf1dc7fb
e051d1007607de494c073da3c29903d6c0abfee7a4c0609f560a340a1947b470
e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
e64e7f6c5e97c23ad5cf9d441f17bc3a491659763ea01debbed482a953c24282
e92545caf5d55eb53050158297fc76fca766f00ef0616d08753f749a3f010e7f
f2cc5f4124eb85a75907ca258ddccfa85e8edcbc73b8b0f8d5fd5cad4280db63
f92d275e44271de466b6080d35b89cff9d4ff510c26f1858edda6e40229059dd
f965b526538d757ca2d6114af6517c57cbcb3650b71d8cfb92046a04ef2f566b
fc01a54a24b79447cc4e46897e4496bf7bb4619bc12975daf1ff7f6f36bca778
fdeab9acf3710362bd2658cdc9a29e8f9c757fcf9811603a8c447cd1d9151108
ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb
""".split())


def load_json(path):
    return json.loads((ROOT / path).read_bytes())


def campaign_inputs():
    contract = load_json(BOARD)
    reference = load_json(REFERENCE)
    config = load_json("tests/platform_config.json")
    require(set(contract) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"},
            "Unexpected HIL fields or host-registry overrides")
    require(contract["expected_magic_hex"] == MAGIC and contract["runs"] == RUNS,
            "Wrong HIL identity or repeat count")
    require(config == reference["platform_config_template"], "Platform template differs from NETSYS17 reference")
    native_ref = reference["board_hil_json_contract"]["required_top_level_fields"]["native_collector"]
    require(contract["native_collector"] == {
        **native_ref,
        "configuration": file_binding("tests/platform_config.json"),
        "api_sources": [file_binding(REFERENCE)],
        "workload_sources": {"business_script": file_binding(SCRIPT), "companion": file_binding(COMPANION)},
    }, "NETSYS17 managed collector bindings differ")
    collector = reference["collector_entrypoint"]
    require((ROOT / collector["path"]).read_text() == collector["exact_python_source"],
            "NETSYS17 collector entrypoint differs")
    priors = {key: file_binding(config[key]) for key in ("prior_campaign", "prior_campaign_result", "prior_image")}
    require(priors["prior_campaign"]["sha256"] == config["prior_campaign_sha256"] and
            priors["prior_campaign_result"]["sha256"] == config["prior_campaign_result_sha256"] and
            priors["prior_image"]["sha256"] == reference["prior_image_sha256"], "Prior qualification binding differs")
    plan = contract["experiment_plan"]
    require(set(plan) == {"protocol", "workload_protocol", "vectors"} and
            plan["protocol"] == "reviewed-native-v1" and plan["workload_protocol"] == PROTOCOL,
            "Incorrect HIL workload protocol")
    legacy = board_cases()
    cases = legacy + [case(f"binary{n}", stress_payload(f"binary{n}", n)) for n in STRESS_SIZES]
    vectors = plan["vectors"]
    require([v["id"] for v in vectors] == [v.name for v in cases], "HIL vector set/order differs")
    wire = []
    for i, (binding, vector) in enumerate(zip(vectors, cases)):
        stem = f"tests/{'hil' if i < len(legacy) else 'hil-stress'}/{vector.name}"
        oracle = "tests/oracle.py" if i < len(legacy) else "tests/hil_stress_oracle.py"
        require(binding == {"id": vector.name, "input": file_binding(stem + ".json"),
                            "expected": file_binding(stem + ".bin"), "oracle_source": file_binding(oracle),
                            "comparison": {"format": "bytes"}}, f"HIL vector binding differs: {vector.name}")
        source = load_json(stem + ".json")
        require(source == {"inputs": {"payload_hex": vector.data.hex()}},
                f"Independent payload or decoded length differs: {vector.name}")
        raw_expected = (ROOT / (stem + ".bin")).read_bytes()
        require(len(raw_expected) == 32 and raw_expected == vector.digest == digest(vector.data),
                f"Independent full digest differs: {vector.name}")
        wire.append({"id": vector.name, "inputs": source["inputs"]})

    script = (ROOT / SCRIPT).read_text()
    cli, _ = script.split("\n)", 1)
    require(cli.startswith("param(\n") and [s.strip().rstrip(",") for s in cli.splitlines()[1:]]
            == reference["windows_workload_contract"]["cli_parameters"], "PowerShell CLI differs")
    schedule = script.split("$campaign = [ordered]@{\n", 1)[1].split("\n}", 1)[0]
    require(re.findall(r"^\s+([a-z0-9]+) = (\d+)$", schedule, re.M) ==
            [(v.name, str(len(v.data))) for v in cases], "PowerShell campaign order or lengths differ")
    return cases, vectors, wire, priors, config


def campaign_coverage(cases):
    identities = {v.name: v.digest.hex() for v in cases}
    require(len(identities) == len(set(identities.values())) == 15, "Duplicate board ID or raw payload")
    require(len(SEED_PAYLOADS) == 59 and all(re.fullmatch(r"[a-f0-9]{64}", s) for s in SEED_PAYLOADS),
            "Invalid bound seed payload identities")
    retained = set(identities.values()) - {v.digest.hex() for v in cases[-len(STRESS_SIZES):]}
    novel = [name for name, sha in identities.items() if sha not in retained | SEED_PAYLOADS]
    ancestor_overlaps = [name for name, sha in identities.items() if sha in SEED_PAYLOADS]
    stress = {v.name: len(v.data) for v in cases if len(v.data) >= 1024}
    require(len(novel) == 9 and 2 * len(novel) >= len(cases) and len(stress) == 4,
            "Novelty or raw multi-KB scale coverage insufficient")
    return {"basis": "Raw payload SHA-256 vs retained six and comparable unaccepted v2 bound hardware inputs",
            "accepted_parent": None, "platform_qualification_image": "Unrelated multiplier; not a Rivet corpus",
            "seed_sources": SEED_BINDINGS, "seed_unique_payloads": len(SEED_PAYLOADS),
            "seed_overlaps": ancestor_overlaps, "generation_novel_ids": novel,
            "generation_novel_fraction": len(novel) / len(cases), "stress_input_bytes": stress,
            "payload_sha256": identities}


def validate_envelope(envelope, wire):
    require(set(envelope) == {"schema", "workload_protocol", "runs"} and type(envelope["schema"]) is int
            and envelope["schema"] == 1 and envelope["workload_protocol"] == PROTOCOL,
            "Staged schema/protocol differs")
    require(isinstance(envelope["runs"], list) and len(envelope["runs"]) == RUNS, "Staged run count differs")
    for i, run in enumerate(envelope["runs"]):
        require(run == {"vectors": wire}, f"Staged input rows or payload bytes differ in run {i}")


def encode_json(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=True).encode("utf-8")


def transfer(operation, word, value, attempts=1):
    return {"Utc": "2026-11-25T17:00:00.0000000Z", "Operation": operation, "Word": word,
            "ValueHex": f"0x{value:016x}", "PollAttempts": attempts}


def control_sequence(vector, cycles, initial_status):
    return [
        ("read", 2, initial_status), ("write", 3, 4), ("read", 2, 0), ("write", 4, len(vector.data)),
        ("write", 8, 3), ("write", 3, 1),
        ("read", 2, 2), ("read", 0xA, cycles), ("read", 9, len(vector.data)),
        *(("read", addr, 0) for addr in range(0xB, 0xF)),
        *(("read", 0x10 + i, value) for i, (value,) in enumerate(struct.iter_unpack(">Q", vector.digest))),
    ]


def pack_probe(vector):
    padded = vector.data + bytes((-len(vector.data)) % 4)
    frames = list(struct.iter_unpack(">I", padded))
    packed = []
    for start in range(0, len(frames), BEATS_PER_RECORD):
        chunk = frames[start:start + BEATS_PER_RECORD]
        data = b"".join(struct.pack(">II", word, MAX_ATTEMPTS if i % 2 else 1)
                        for i, (word,) in enumerate(chunk, start))
        packed.append({"Operation": PACKED_OPERATION, "Word": 0x14, "FirstBeat": start,
                       "BeatCount": len(chunk), "DataBase64": base64.b64encode(data).decode("ascii")})
    cycles = (1 << 64) - 1
    log = [transfer(op, word, value, MAX_ATTEMPTS if op == "read" else 0)
           for op, word, value in control_sequence(vector, cycles, 2)]
    return {"id": vector.name, "cycles": cycles, "mmio_wall_ns": (1 << 63) - 1,
            "transactions": log[:6] + packed + log[6:], "output_hex": vector.digest.hex()}


def validate_transfer(record, operation, word, value, context):
    attempts = record.get("PollAttempts")
    require(set(record) == {"Operation", "Word", "ValueHex", "PollAttempts", "Utc"} and
            record["Operation"] == operation and record["Word"] == word and
            record["ValueHex"] == f"0x{value:016x}" and
            type(attempts) is int and (attempts == 0 if operation == "write" else 0 < attempts <= MAX_ATTEMPTS),
            f"{context}: control/telemetry transfer differs at word {word}")
    require(datetime.fromisoformat(record["Utc"]).utcoffset() is not None, f"{context}: no transfer time zone")


def decode_stream(records, payload, context):
    count = (len(payload) + 3) // 4
    padded = bytearray()
    polls = []
    for record in records:
        remaining = count - len(polls)
        beats = record["BeatCount"]
        require(set(record) == {"Operation", "Word", "FirstBeat", "BeatCount", "DataBase64"}
                and record["Operation"] == PACKED_OPERATION and record["Word"] == 0x14
                and record["FirstBeat"] == len(polls) and 0 < beats == min(remaining, BEATS_PER_RECORD),
                f"{context}: packed record order/count differs")
        data = base64.b64decode(record["DataBase64"], validate=True)
        require(len(data) == 8 * beats, f"{context}: packed record byte count differs")
        for word, tries in struct.iter_unpack(">II", data):
            require(0 < tries <= MAX_ATTEMPTS, f"{context}: invalid ready poll count")
            padded.extend(word.to_bytes(4, "big"))
            polls.append(tries)
    require(len(polls) == count and padded[:len(payload)] == payload and not any(padded[len(payload):]),
            f"{context}: MMIO words, final lanes or input write count differ")
    return polls


def validate_probe(trace, cases, staged_hash):
    require(trace["workload_protocol"] == PROTOCOL and trace["expected_magic"] == trace["observed_magic"] == MAGIC
            and trace["input_sha256"] == staged_hash and trace["hardware_access"] is False
            and trace["run_identity"] and trace["device_path"] and trace["passed"] is False
            and trace["comparisons"] == RUNS * len(cases) and trace["mismatches"] == 0,
            "Offline trace identity or comparison count differs")
    observations = trace["observations"]
    require(len(observations) == 4, "Missing before/after hardware identity record shape")
    for i, record in enumerate(observations):
        word = i % 2
        validate_transfer(record, "read", word, ROLE_IDENTITY if word else int(MAGIC, 16), "identity")
    require(len(trace["runs"]) == RUNS, "Trace run count differs")
    writes = 0
    for run_index, run in enumerate(trace["runs"]):
        rows = run["vectors"]
        require([row["id"] for row in rows] == [v.name for v in cases], f"Trace row order/count differs in run {run_index}")
        for vector, row in zip(cases, rows):
            context = f"run {run_index}, {vector.name}"
            require(row["output_hex"] == vector.digest.hex(), f"{context}: full trace digest differs")
            require(type(row["cycles"]) is int and 0 < row["cycles"] < 2**64 and
                    type(row["mmio_wall_ns"]) is int and 0 < row["mmio_wall_ns"] < 2**63,
                    f"{context}: missing FPGA cycles or host timing")
            tx = row["transactions"]
            require(len(tx) >= 17, f"{context}: incomplete control/telemetry records")
            for record, (op, word, value) in zip(tx[:6] + tx[-11:], control_sequence(vector, row["cycles"], 2)):
                validate_transfer(record, op, word, value, context)
            polls = decode_stream(tx[6:-11], vector.data, context)
            require(all(tries == (MAX_ATTEMPTS if i % 2 else 1) for i, tries in enumerate(polls)),
                    f"{context}: packed poll counts did not round-trip")
            writes += len(polls)
    require(writes == 81_153, "Total trace input write count differs")
    return writes


def rejected(callback, witness):
    try:
        callback()
    except ValueError as exc:
        require(witness in str(exc), f"Wrong rejection witness: {exc}")
        return str(exc)
    raise ValueError(f"Negative control escaped: {witness}")


def exercise_campaign(cases, wire, config):
    envelope = {"schema": 1, "workload_protocol": PROTOCOL, "runs": [{"vectors": wire}] * RUNS}
    staged = (json.dumps(envelope, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    staged_hash = digest(staged).hex()
    validate_envelope(json.loads(staged), wire)
    wrong_stage = json.loads(staged)
    wrong_stage["runs"][2]["vectors"][-1]["inputs"]["payload_hex"] = "ee" * 65536
    controls = {"staged_payload": rejected(lambda: validate_envelope(wrong_stage, wire), "run 2")}

    start = perf_counter()
    trace = {
        "workload_protocol": PROTOCOL, "input_sha256": staged_hash, "expected_magic": MAGIC,
        "observed_magic": MAGIC, "run_identity": "offline-probe", "device_path": "offline-probe",
        "passed": False, "hardware_access": False, "mismatches": 0, "comparisons": RUNS * len(cases),
        "observations": [transfer("read", word, value, MAX_ATTEMPTS)
                         for word, value in ((0, int(MAGIC, 16)), (1, ROLE_IDENTITY))] * 2,
        "runs": [{"vectors": [pack_probe(vector) for vector in cases]} for _ in range(RUNS)],
    }
    trace_bytes = encode_json(trace)
    offline_elapsed = perf_counter() - start
    writes = validate_probe(json.loads(trace_bytes), cases, staged_hash)
    # Maximum signed-decimal widths for ordinary transactions, plus possible Windows
    # command-line JSON escaping. Packed records have a fixed byte count per beat.
    byte_bound = len(trace_bytes) + 6 * 32767 + 4096
    require(byte_bound <= TRACE_LIMIT and 2 * byte_bound < CAPTURE_LIMIT and byte_bound <= RETURN_JSON_LIMIT,
            "Worst-case trace exceeds capture or return bounds")

    wrong_trace = deepcopy(trace)
    last_rows = wrong_trace["runs"][-1]["vectors"]
    last_row = last_rows.pop()
    controls["missing_row"] = rejected(lambda: validate_probe(wrong_trace, cases, staged_hash), "row order/count")
    last_rows.insert(-1, last_row)
    controls["reordered_rows"] = rejected(lambda: validate_probe(wrong_trace, cases, staged_hash), "row order/count")
    last_rows.append(last_rows.pop(-2))
    expected_hex = last_row["output_hex"]
    last_row["output_hex"] = "00" * 32
    controls["digest_mismatch"] = rejected(lambda: validate_probe(wrong_trace, cases, staged_hash), "full trace digest")
    last_row["output_hex"] = expected_hex
    packed = last_row["transactions"][6]
    original = base64.b64decode(packed["DataBase64"], validate=True)
    packed["DataBase64"] = base64.b64encode(original[:-8]).decode("ascii")
    controls["truncated_pack"] = rejected(lambda: validate_probe(wrong_trace, cases, staged_hash), "record byte count")
    packed["DataBase64"] = base64.b64encode(original[:4] + bytes(4) + original[8:]).decode("ascii")
    controls["zero_ready_count"] = rejected(lambda: validate_probe(wrong_trace, cases, staged_hash), "ready poll count")
    packed["DataBase64"] = base64.b64encode(bytes([original[0] ^ 1]) + original[1:]).decode("ascii")
    controls["changed_input_write"] = rejected(lambda: validate_probe(wrong_trace, cases, staged_hash), "MMIO words")

    retained = RETAINED_TIMING
    ns_per_beat = retained["cold_1024_byte_row_ns"] / retained["cold_1024_byte_row_writes"]
    companion = (ROOT / COMPANION).read_text()
    idle_ms = int(re.search(r"NoProgressMilliseconds = (\d+);", companion)[1])
    ms_per_word = float(re.search(r"AbsoluteMillisecondsPerWord = ([0-9.]+);", companion)[1])
    max_words = (len(cases[-1].data) + 3) // 4
    require(idle_ms == 3000 and 1.5 * ns_per_beat <= ms_per_word * 1e6 <= 2.5 * ns_per_beat,
            "Workload deadline lacks the admitted no-progress guard or measured per-beat headroom")
    business_s = 2 * (retained["business_capture_s"] + offline_elapsed +
                      (writes * ns_per_beat + trace["comparisons"] * retained["cold_empty_row_ns"]) / 1e9)
    campaign_s = retained["total_gate_s"] + business_s + RECOVERY_RESERVE_S
    collector_s = campaign_s + config["staging_reserve_seconds"]
    require(business_s < config["business_timeout_seconds"] and campaign_s < config["campaign_timeout_seconds"]
            and collector_s < config["collector_timeout_seconds"], "Measured projection exceeds reserved time limits")
    return {"staged_bytes": len(staged), "staged_sha256": staged_hash,
            "comparisons": trace["comparisons"], "input_writes": writes,
            "maximum_vector_words": max_words, "no_progress_s": idle_ms / 1000,
            "maximum_vector_deadline_s": (idle_ms + ms_per_word * max_words) / 1000,
            "trace_encoding": PACKED_OPERATION, "beats_per_record": BEATS_PER_RECORD,
            "synthetic_trace_bytes": len(trace_bytes), "trace_upper_bytes": byte_bound,
            "trace_limit_bytes": TRACE_LIMIT, "combined_capture_limit_bytes": CAPTURE_LIMIT,
            "return_json_limit_bytes": RETURN_JSON_LIMIT,
            "offline_python_capture_serialization_s": offline_elapsed, "retained_timing": retained,
            "projected_business_s_with_2x_headroom": business_s, "projected_campaign_s": campaign_s,
            "projected_collector_s": collector_s, "recovery_reserve_s": RECOVERY_RESERVE_S,
            "staging_reserve_s": config["staging_reserve_seconds"], "negative_controls": controls,
            "requires_managed_windows_compile_only_qualification": True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--report", required=True, type=Path)
    args = parser.parse_args()
    cases, vectors, wire, priors, config = campaign_inputs()
    report = {"suite": "hil_contract", "status": "passed", "physical_execution": False,
              "scope": "Offline fixture and protocol validation only; no native compilation or PCIe access",
              "contract": file_binding(BOARD), "priors": priors, "vectors": vectors, "runs": RUNS,
              "coverage": campaign_coverage(cases), "qualification_model": exercise_campaign(cases, wire, config)}
    args.report.parent.mkdir(parents=True, exist_ok=True)
    with args.report.open("xb") as output:
        output.write(json_bytes(report))
    print(f"Offline HIL contract: {len(vectors)} vectors x {RUNS} runs; no physical execution")


if __name__ == "__main__":
    main()
