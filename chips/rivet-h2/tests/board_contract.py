#!/usr/bin/env python3
"""Verify the admitted NETSYS17 workload and independent byte oracle offline."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import model
from verify import (BOARD_IDS, MAGIC, PLATFORM, ROOT, TESTS, board_projection,
                    digest_file, file_binding, read_oracle, reference, require)


BOARD = ROOT / "fpga/board_hil.json"
VECTORS = TESTS / "board_vectors"
ORACLE = TESTS / "board_hil_oracle.json"
GOLDEN = TESTS / "run-0002/rivet_h2_golden.bin"
GOLDEN_SHA256 = "b8348ad6d626a284dc03cff9d051ab0cebda3a91d9befc755fea4a1c3786375f"
ORIGINAL_INPUT_SHA256 = (
    "4ecd397d4fa9ea0e790938e49e3c5e9ab0ba9b293e59a3189860a20d5214e402",
    "c890433fc249e575135eaf75a3c6424ab99fe43cfb4fb8d3f940bb8fd6216ff9",
    "68d50c008cefac3107dcb401b23dfa254f36563750a468d97db0d28dfffe5ed6",
)
HIL_PROTOCOL = "softreg-readback/v1"
RUNS = 3
DOMAIN = "RIVET_H2/NETSYS17/HIL/v2"
RFC_CASES = (
    (b"\x0b" * 20, b"Hi There",
     "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"),
    (b"Jefe", b"what do ya want for nothing?",
     "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"),
    (b"\xaa" * 20, b"\xdd" * 50,
     "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"),
    (bytes(range(1, 26)), b"\xcd" * 50,
     "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b"),
    (b"\x0c" * 20, b"Test With Truncation",
     "a3b6167473100ee06e0c796c2955552b"),
    (b"\xaa" * 131, b"Test Using Larger Than Block-Size Key - Hash Key First",
     "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"),
    (b"\xaa" * 131, b"This is a test using a larger than block-size key and a larger than "
     b"block-size data. The key needs to be hashed before being used by the HMAC algorithm.",
     "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"),
)


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)


def decode_json(raw):
    def unique_object(pairs):
        result = dict(pairs)
        require(len(pairs) == len(result), "Duplicate JSON object key")
        return result

    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)


def read_json(path):
    return decode_json(path.read_bytes())


def pin(path, data):
    return {"path": path.relative_to(ROOT).as_posix(), "sha256": hashlib.sha256(data).hexdigest()}


def job(message, key, first=0, second=0):
    result = {"message_hex": message.hex(), "key_hex": None if key is None else key.hex(),
              "save_prefix_bytes": first}
    if second:
        result["second_save_prefix_bytes"] = second
    return result


def jobs(inputs):
    return inputs["jobs"] if "jobs" in inputs else [inputs]


def generated_fixture(name, steps):
    fields = {}
    rows = []
    for label, message_size, key_size, first, second in steps:
        def field(suffix, size):
            field_name = f"{label}_{suffix}" if label != "digest" else suffix
            fields[field_name] = size
            seed = f"{DOMAIN}/{name}/{field_name}".encode("ascii")
            return hashlib.shake_256(seed).digest(size)

        message = field("message_hex", message_size)
        key = None if key_size is None else field("key_hex", key_size) if key_size else b""
        rows.append(job(message, key, first, second))
    inputs = rows[0] if len(rows) == 1 else {"jobs": rows}
    return inputs, [step[0] for step in steps], {"generator": "SHAKE256", "field_lengths_bytes": fields}


def independent_sha(message):
    chain, tail = model.absorb(model.IV, message)
    return model.finish(chain, tail, len(message))


def independent_digest(message, key):
    if key is None:
        return independent_sha(message)
    block = (independent_sha(key) if len(key) > 64 else key).ljust(64, b"\0")
    inner = independent_sha(bytes(b ^ 0x36 for b in block) + message)
    return independent_sha(bytes(b ^ 0x5C for b in block) + inner)


def new_oracle_cases():
    cases = {
        f"rfc4231_{i}": (job(message, key), ["digest"],
                         {"rfc4231_case": i, "published_hex": published})
        for i, (key, message, published) in enumerate(RFC_CASES, 1)
    }
    cases.update({
        "dual_key_interleaved": generated_fixture("dual_key_interleaved", (
            ("a", 257, 20, 68, 148), ("b", 301, 131, 76, 152))),
        "sha_hmac_mode_switch": generated_fixture("sha_hmac_mode_switch", (
            ("sha_55", 55, None, 0, 0), ("hmac_empty_key_56", 56, 0, 0, 0),
            ("sha_64", 64, None, 0, 0))),
        "hmac_stress_16k": generated_fixture("hmac_stress_16k", (("digest", 16384, 64, 0, 0),)),
        "hmac_stress_64k": generated_fixture("hmac_stress_64k", (("digest", 65536, 131, 32772, 0),)),
    })
    for name, (inputs, order, provenance) in cases.items():
        digests = []
        for step in jobs(inputs):
            message = bytes.fromhex(step["message_hex"])
            key = None if step["key_hex"] is None else bytes.fromhex(step["key_hex"])
            digest = independent_digest(message, key)
            require(digest == reference(message, key), f"{name}: compression model differs from hashlib/hmac")
            digests.append(digest)
        if "published_hex" in provenance:
            published = bytes.fromhex(provenance["published_hex"])
            observed = digests[0][:16] if provenance["rfc4231_case"] == 5 else digests[0]
            require(observed == published, f"{name}: differs from RFC 4231")
        yield name, inputs, b"".join(digests), order, provenance


def oracle_record(name, input_raw, answer, order, provenance):
    input_path = VECTORS / f"{name}.json"
    return {
        "input": pin(input_path, input_raw),
        "expected": pin(input_path.with_suffix(".bin"), answer),
        "output_hex": answer.hex(),
        "completion_order": order,
        "provenance": provenance,
    }


def oracle_manifest(records):
    return {
        "schema": "vulcan-black-box-vectors/v1",
        "provenance": {
            "reference": "tests/model.py FIPS 180-4 compression and padding; RFC 2104 HMAC construction",
            "crosscheck": "Python hashlib SHA-256 and hmac; RFC 4231 section 4 (full digest except case 5 prefix)",
            "shake256_seed_template": f"{DOMAIN}/<vector-id>/<field-name>",
            "model_source": file_binding(TESTS / "model.py"),
        },
        "cases": records,
    }


def validate_order(rows, expected_ids):
    require(isinstance(rows, list) and all(isinstance(row, dict) for row in rows) and
            [row.get("id") for row in rows] == list(expected_ids), "Wrong or repeated board vector sequence")


def validate_vector(name, row, input_raw, output_raw, inputs, answer, oracle):
    path = VECTORS / f"{name}.json"
    require(row == {"id": name, "input": pin(path, input_raw),
                    "expected": pin(path.with_suffix(".bin"), output_raw),
                    "oracle_source": oracle, "comparison": {"format": "bytes"}},
            f"{name}: invalid path or SHA-256 binding")
    require(compact(decode_json(input_raw)) == compact({"inputs": inputs}),
            f"{name}: wrong input bytes, shape or checkpoint schedule")
    require(output_raw == answer, f"{name}: wrong full digest bytes or completion order")


def rejection_checks(rows, cases, oracle, inputs_raw):
    def reject(expected, call, *args):
        try:
            call(*args)
        except ValueError as error:
            require(expected in str(error), f"Wrong rejection witness: {error}")
        else:
            raise ValueError(f"Negative control was not rejected: {expected}")

    name = "hmac_stress_64k"
    row = next(item for item in rows if item["id"] == name)
    inputs, answer = cases[name]
    reject("SHA-256 binding", validate_vector, name, row, inputs_raw[name] + b" ", answer,
           inputs, answer, oracle)
    short = compact({"inputs": inputs | {"message_hex": inputs["message_hex"][:-8]}}).encode()
    reject("wrong input bytes", validate_vector, name,
           row | {"input": pin(VECTORS / f"{name}.json", short)}, short, answer, inputs, answer, oracle)
    short = answer[:-1]
    reject("wrong full digest", validate_vector, name,
           row | {"expected": pin(VECTORS / f"{name}.bin", short)}, inputs_raw[name], short,
           inputs, answer, oracle)
    reject("vector sequence", validate_order, rows[:-1], cases)
    name = "dual_key_interleaved"
    row = next(item for item in rows if item["id"] == name)
    inputs, answer = cases[name]
    reversed_digests = answer[32:] + answer[:32]
    reject("completion order", validate_vector, name,
           row | {"expected": pin(VECTORS / f"{name}.bin", reversed_digests)}, inputs_raw[name],
           reversed_digests, inputs, answer, oracle)
    return ["altered_hash", "short_message", "short_digest", "omitted_vector", "reordered_digests"]


def validate_workload_sources(windows, cases, envelope):
    script = (TESTS / "business-test.ps1").read_text(encoding="utf-8")
    companion = (TESTS / "Workload.cs").read_text(encoding="utf-8")
    params = re.search(r"\Aparam\(\n(.*?)\n\)", script, re.S)
    require(params and [line.strip().rstrip(",") for line in params[1].splitlines()] ==
            windows["cli_parameters"], "Windows workload CLI differs from reference")
    layouts = re.search(r"(?ms)^\$layouts = \[ordered\]@\{\n(.*?)^\}", script)
    require(layouts is not None, "Missing Windows vector layout")
    actual = {}
    for line in layouts[1].splitlines():
        row = re.fullmatch(r"    (\w+) = @\((.*)\)", line)
        require(row and row[1] not in actual, "Malformed or duplicate Windows vector layout")
        actual[row[1]] = re.findall(r"'(-?\d+,-?\d+,\d+,\d+)'", row[2])

    def const(name):
        match = re.search(rf"\bconst int {name} = (\d+)(?: \* (\d+))?;", companion)
        require(match is not None, f"Missing bounded workload constant: {name}")
        return int(match[1]) * int(match[2] or 1)

    require(list(actual) == list(cases), "Windows vector order differs")
    sample_limit = const("SampleFirst") + const("SampleThrough") // const("SampleStride")
    trace_rows = 0
    for name, (inputs, _) in cases.items():
        layout = []
        checkpoints = 0
        by_job = jobs(inputs)
        for step in by_job:
            key = step["key_hex"]
            first = step["save_prefix_bytes"]
            second = step.get("second_save_prefix_bytes", 0)
            layout.append(f"{len(step['message_hex']) // 2},{-1 if key is None else len(key) // 2},{first},{second}")
            checkpoints += bool(first) + bool(second)
        require(actual[name] == layout, f"{name}: Windows job sizes or splits differ")
        # Two sampled registers, at most two final beats per job, and full control/context readback.
        accesses = 2 * sample_limit + 2 + 12 * len(by_job) + 52 * checkpoints
        require(accesses <= const("MaxVectorTransactions"), f"{name}: vector trace bound too small")
        trace_rows += accesses
    trace_block = re.search(r"(?ms)^    \$trace = \[ordered\]@\{\n(.*?)^    \}", script)
    require(trace_block and set(windows["physical_trace_and_stdout_contract"]["required_fields"])
            <= set(re.findall(r"(?m)^\s+(\w+) =", trace_block[1])),
            "Physical trace is missing reference fields")
    require(all(token in script for token in ("[IO.FileMode]::CreateNew", "[Console]::Write($json)",
                "$utf8.GetBytes($json)", "::MaxTraceBytes", "::MaxStagedInputBytes",
                "output_hex = $observed.OutputHex", "digest_counter_scopes = $scopes",
                "status_reads = $observed.StatusReads", "ingress_writes = $observed.IngressWrites",
                "wall_time_ms = $observed.WallTimeMilliseconds")),
            "Trace must retain device readbacks, counts, timing and matching bounded file/stdout")
    trace_bound = 16384 + RUNS * (128 * trace_rows + 2048 * len(cases))
    payload_bytes = len(compact(envelope).encode("utf-8"))
    require(payload_bytes <= const("MaxStagedInputBytes") and
            trace_bound <= const("MaxTraceBytes") < 1024**2, "Managed capture budget exceeded")
    return {"staged_input_bytes": payload_bytes, "trace_upper_bound_bytes": trace_bound}


def check(golden):
    require(golden.resolve() == GOLDEN and digest_file(golden) == GOLDEN_SHA256,
            "Missing or changed admitted frozen oracle")
    frozen = read_oracle(golden)
    by_id = {v.id: v for v in frozen}
    ref = PLATFORM / "host-board-reference.json"
    spec = read_json(ref)
    config = TESTS / "platform_config.json"
    profile = read_json(config)
    require(profile == spec["platform_config_template"], "Platform config differs from the reference template")
    require((TESTS / "collector.py").read_text() == spec["collector_entrypoint"]["exact_python_source"],
            "Collector is not the bound managed Runtime shim")
    for key in ("prior_campaign", "prior_campaign_result", "prior_image"):
        expected = profile.get(f"{key}_sha256", spec["prior_image_sha256"])
        require(digest_file(ROOT / profile[key]) == expected, f"NETSYS17 input identity mismatch: {key}")
    native = spec["board_hil_json_contract"]["required_top_level_fields"]["native_collector"] | {
        "configuration": file_binding(config), "api_sources": [file_binding(ref)],
        "workload_sources": {"business_script": file_binding(TESTS / "business-test.ps1"),
                             "companion": file_binding(TESTS / "Workload.cs")},
    }
    board = read_json(BOARD)
    require(set(board) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"} and
            board["expected_magic_hex"] == MAGIC and type(board["runs"]) is int and board["runs"] == RUNS
            and board["native_collector"] == native, "Managed descriptor identity or collector binding differs")
    plan = board["experiment_plan"]
    require(set(plan) == {"protocol", "workload_protocol", "vectors"} and
            (plan["protocol"], plan["workload_protocol"]) == ("reviewed-native-v1", HIL_PROTOCOL),
            "Wrong board workload protocol")
    additions = list(new_oracle_cases())
    cases = {name: (board_projection(by_id[name])["inputs"], by_id[name].expected) for name in BOARD_IDS}
    cases.update({name: (inputs, answer) for name, inputs, answer, _, _ in additions})
    rows = plan["vectors"]
    validate_order(rows, cases)
    inputs_raw = {name: (VECTORS / f"{name}.json").read_bytes() for name in cases}
    for name, expected in zip(BOARD_IDS, ORIGINAL_INPUT_SHA256, strict=True):
        require(hashlib.sha256(inputs_raw[name]).hexdigest() == expected, f"{name}: frozen projection changed")
    records = {name: oracle_record(name, inputs_raw[name], answer, order, provenance)
               for name, _, answer, order, provenance in additions}
    require(read_json(ORACLE) == oracle_manifest(records), "Board oracle manifest differs from independent answers")
    original_pin, new_pin = file_binding(golden), file_binding(ORACLE)
    for row in rows:
        name = row["id"]
        inputs, answer = cases[name]
        validate_vector(name, row, inputs_raw[name], (VECTORS / f"{name}.bin").read_bytes(), inputs, answer,
                        original_pin if name in BOARD_IDS else new_pin)
    envelope = {"schema": 1, "workload_protocol": HIL_PROTOCOL,
                "runs": [{"vectors": [{"id": name, "inputs": inputs}
                                      for name, (inputs, _) in cases.items()]} for _ in range(RUNS)]}
    capture = validate_workload_sources(spec["windows_workload_contract"], cases, envelope)
    return {
        "physical_execution": False, "managed_board_owner": True, "expected_magic": MAGIC,
        "runs": RUNS, "vectors": rows, "oracle_rows_crosschecked": [v.id for v in frozen],
        "required_vector_readbacks": RUNS * len(cases),
        "required_full_digest_readbacks": RUNS * sum(len(answer) // 32 for _, answer in cases.values()),
        "rejection_checks": rejection_checks(rows, cases, new_pin, inputs_raw),
        **capture,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args(argv)
    result = {"schema": "rivet-h2-verification/v1", "check": "board_contract", "physical_execution": False}
    try:
        result.update(status="passed", passed=True, details=check(args.golden.resolve()))
    except (ValueError, KeyError, TypeError, OSError) as error:
        result.update(status="failed", passed=False, first_failure=str(error))
        print(f"board_contract: {error}", file=sys.stderr)
    try:
        # Runtime may redirect its replay output outside the project. Never overwrite a receipt.
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with args.output.open("x", encoding="utf-8") as stream:
            json.dump(result, stream, indent=2)
            stream.write("\n")
    except OSError as error:
        print(f"board_contract: cannot write fresh result: {error}", file=sys.stderr)
        return 1
    if result["passed"]:
        print(compact({"status": "passed", "physical_execution": False,
                       "vectors": len(result["details"]["vectors"])}))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
