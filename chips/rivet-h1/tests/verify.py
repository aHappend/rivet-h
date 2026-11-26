#!/usr/bin/env python3
"""RIVET_H1 native verification entrypoint."""

import argparse
from contextlib import nullcontext
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

# Runtime's safe-path mode does not put the script directory on sys.path.
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from oracle import (MAGIC, PUBLICATION, ROOT, behavior_cases, board_cases, case, file_binding,
                    frozen, json_bytes, payload, require, write_stimulus)


MANIFEST = Path("rtl/longspeak_sources.json")
SHELL = "fpga/longspeak/"
REFERENCE = "platform-inputs/netsys17/host-board-reference.json"
CORE_ROW = re.compile(r"CORE_ROW (\d+) ([0-9a-f]{64}) ([01]) (\d+) (\d+) (\d+)")
SHELL_ROW = re.compile(r"SHELL_ROW (\d+) ([0-3]) ([0-9a-f]{64}) ([01]) (\d+) (\d+) (\d+) (\d+)")
MUTANTS = {
    "encoded_length": ("rivet_h1_top.sv", ".bit_length(byte_count << 3)", ".bit_length(byte_count << 2)"),
    "schedule_rotation": ("rivet_h1_schedule.sv", "{words[1][6:0], words[1][31:7]}",
                          "{words[1][7:0], words[1][31:8]}"),
    "interblock_chaining": ("rivet_h1_top.sv", "chain_state <= compressed_state;",
                            "chain_state <= INITIAL_STATE;"),
}


def rtl_sources(integration):
    manifest = json.loads((ROOT / MANIFEST).read_bytes())
    paths = manifest["sources"]
    require(manifest["schema"] == "vulcan-longspeak-sources/v1"
            and len(paths) == len(set(paths))
            and all(re.fullmatch(r"rtl/(?:rivet_h1_\w+\.sv|vulcan_role\.(?:sv|sdc))", p) for p in paths)
            and set(paths) == {str(p.relative_to(ROOT)) for p in (ROOT / "rtl").glob("rivet_h1_*.sv")}
            | {"rtl/vulcan_role.sv", "rtl/vulcan_role.sdc"},
            "The LongsPeak manifest is not the admitted role/core closure")
    core = [p for p in paths if p.startswith("rtl/rivet_h1_")]
    if not integration:
        return [*core, "tests/tb_rivet_core.sv", str(MANIFEST)]
    return [SHELL + "Types/ShellTypes.sv", *core, "rtl/vulcan_role.sv",
            SHELL + "longspeak_dma_cdc.sv", SHELL + "SoftShell.sv",
            "tests/tb_rivet_shell.sv", str(MANIFEST)]


def simulate(cases, out, *, integration=False, mutant=None, timeout=None, plusargs=()):
    sources = rtl_sources(integration)
    top = "tb_rivet_shell" if integration else "tb_rivet_core"
    out.mkdir(exist_ok=False)
    in_hashes = {p: file_binding(p)["sha256"] for p in sources}
    if integration:
        in_hashes["rtl/vulcan_role.sdc"] = file_binding("rtl/vulcan_role.sdc")["sha256"]
    with tempfile.TemporaryDirectory(prefix="rivet-native-") as directory:
        scratch = Path(directory)
        for name in sources:
            path = scratch / name
            path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, path)
            require(hashlib.sha256(path.read_bytes()).hexdigest() == in_hashes[name],
                    f"Input changed while staging: {name}")
        if mutant:
            fname, old, new = MUTANTS[mutant]
            path = scratch / "rtl" / fname
            original = path.read_text()
            require(original.count(old) == 1, f"Mutation site missing or ambiguous: {mutant}")
            path.write_text(original.replace(old, new))
        write_stimulus(scratch / "vectors.hex", cases)
        argv = [sys.executable, "-m", "vulcan_agent.vulcan_kit.simulation",
                "--project", str(scratch), "--top", top, "--target", "bedrock-longspeak-arria10",
                "--timeout-s", str(timeout or (1500 if integration else 500))]
        for name in [*sources, "vectors.hex"]:
            argv += ["--input", name]
        if integration:
            argv += ["--define", "USE_ECC_DDR", "--vendor-lib", "altera_mf.v"]
        for arg in (*plusargs, *(("+negative",) if mutant else ())):
            argv += ["--plusarg", arg]
        result = subprocess.run(argv, capture_output=True, check=False)
        (out / "runner.stderr").write_bytes(result.stderr)
        (out / "runner.stdout").write_bytes(result.stdout)
        require(result.returncode in (0, 1) and result.stdout,
                f"Simulation runner failed ({result.returncode}): {result.stderr.decode(errors='replace')}")
        receipt = json.loads(result.stdout)
        require(receipt["inputs_current"] is True, "Simulation input drift")
        for name, sha in in_hashes.items():
            if name in sources:
                require(receipt["input_sha256"][name] == hashlib.sha256((scratch / name).read_bytes()).hexdigest(),
                        f"Simulator did not consume {name}")
            require(file_binding(name)["sha256"] == sha, f"Project source changed: {name}")
        stdout, receipt_copy = "", {**receipt, "project_source_sha256": in_hashes, "runner_argv": argv}
        for phase, info in receipt_copy["phases"].items():
            require(info["result"]["process_scope_settled"] is True, f"Unretired {phase} simulation process")
            for stream in ("stdout", "stderr"):
                name = f"{phase}.{stream}.log"
                shutil.copyfile(info[stream], out / name)
                info[stream] = name
                if phase == "run" and stream == "stdout":
                    stdout = (out / name).read_text(errors="replace")
        (out / "receipt.json").write_bytes(json_bytes(receipt_copy))
        require(result.returncode == 0 and receipt["status"] == "passed",
                f"{top} failed ({mutant or 'pristine'}); first witness in {out}")
        return stdout


def compare_core(stdout, cases, negative=False):
    matches = CORE_ROW.findall(stdout)
    require(len(matches) == len(cases), "Incomplete core observations")
    rows = []
    for i, (vector, (idx, observed, error, latency, cycles, stalls)) in enumerate(zip(cases, matches)):
        require(int(idx) == i and int(error) == vector.error, f"Core ID/error at row {i}")
        rows.append({"id": i, "case": vector.name, "bytes": len(vector.data), "digest": observed,
                     "expected": vector.digest.hex(), "error": int(error), "final_valid_cycles": int(latency),
                     "first_accept_to_valid_cycles": int(cycles), "input_stall_cycles": int(stalls)})
    mismatches = [row for row in rows if row["digest"] != row["expected"]]
    require(f"CORE_DONE {len(rows)} {len(mismatches)}\n" in stdout, "Missing core completion or count disagreement")
    if not negative:
        require(not mismatches and "CORE_PROTOCOL masks=27 overflow=1 reset_phases=3" in stdout,
                "Pristine core failed digest or protocol coverage")
    return rows, mismatches


def compare_shell(stdout, cases):
    result = []
    expected_order = [(i, mode) for i in range(len(cases)) for mode in ((3,) if i < 7 else range(4))]
    observations = SHELL_ROW.findall(stdout)
    require(len(observations) == len(expected_order), "Incomplete SoftShell observations")
    for (row, mode), observation in zip(expected_order, observations):
        i, m, digest, error, cycles, ddr_read, ddr_write, beats = observation
        vector = cases[row]
        words = (len(vector.data) + 63) // 64
        chunks = (len(vector.data) + 31) // 32
        counts = (words if mode in (1, 2) else 0, words if mode == 1 else 0,
                  2 * (1 + (chunks if mode in (0, 1) else 0)) if mode < 3 else 0)
        require((int(i), int(m)) == (row, mode) and int(error) == vector.error
                and digest == vector.digest.hex() and int(cycles) > 0
                and tuple(map(int, (ddr_read, ddr_write, beats))) == counts,
                f"SoftShell mismatch row {row} ({vector.name}) mode {mode}: {observation}")
        result.append({"id": row, "case": vector.name, "mode": mode, "bytes": len(vector.data),
                       "digest": digest, "error": int(error), "elapsed_cycles": int(cycles),
                       "ddr_reads": counts[0], "ddr_writes": counts[1], "pcie_beats": counts[2]})
    require(f"SHELL_DONE {len(result)}\n" in stdout and "SHELL_PROTOCOL PASS\n" in stdout,
            "Missing Shell protocol coverage or completion")
    return result


def checked_json(path):
    return json.loads((ROOT / path).read_bytes())


def validate_hil():
    path = "fpga/board_hil.json"
    contract = checked_json(path)
    reference = checked_json(REFERENCE)
    require(contract["expected_magic_hex"] == MAGIC and contract["runs"] == 3, "Wrong HIL identity or repeat count")
    native = contract["native_collector"]
    config = checked_json("tests/platform_config.json")
    require(config == reference["platform_config_template"], "Platform template differs from NETSYS17 reference")
    require(native == {
        "argv": ["python3", "tests/collector.py", "--config", "tests/platform_config.json"],
        "managed_board_owner": True, "timeout_s": 4800,
        "configuration": file_binding("tests/platform_config.json"),
        "dma_ownership": reference["board_hil_json_contract"]["required_top_level_fields"]
        ["native_collector"]["dma_ownership"],
        "api_sources": [file_binding(REFERENCE)],
        "workload_sources": {"business_script": file_binding("tests/business-test.ps1"),
                             "companion": file_binding("tests/Workload.cs")},
    }, "NETSYS17 managed collector bindings differ")
    require(set(contract) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"},
            "Unexpected HIL fields or host-registry overrides")
    collector = reference["collector_entrypoint"]
    require((ROOT / collector["path"]).read_text() == collector["exact_python_source"],
            "NETSYS17 collector entrypoint differs")
    priors = {key: file_binding(config[key]) for key in ("prior_campaign", "prior_campaign_result", "prior_image")}
    require(priors["prior_campaign"]["sha256"] == config["prior_campaign_sha256"] and
            priors["prior_campaign_result"]["sha256"] == config["prior_campaign_result_sha256"] and
            priors["prior_image"]["sha256"] == reference["prior_image_sha256"], "Prior qualification binding differs")
    plan = contract["experiment_plan"]
    require(plan["protocol"] == "reviewed-native-v1" and plan["workload_protocol"] == "softreg-readback/v1",
            "Incorrect HIL workload protocol")
    vectors = plan["vectors"]
    expected = board_cases()
    require([v["id"] for v in vectors] == [v.name for v in expected], "HIL vector set/order differs")
    for binding, vector in zip(vectors, expected):
        stem = f"tests/hil/{vector.name}"
        require(binding == {"id": vector.name, "input": file_binding(stem + ".json"),
                            "expected": file_binding(stem + ".bin"), "oracle_source": file_binding("tests/oracle.py"),
                            "comparison": {"format": "bytes"}}, f"HIL vector binding differs: {vector.name}")
        require(checked_json(stem + ".json") == {"inputs": {"payload_hex": vector.data.hex()}}
                and (ROOT / (stem + ".bin")).read_bytes() == vector.digest,
                f"Independent HIL vector differs: {vector.name}")
    return {"scope": "Offline contract and independent vectors only; no native compilation or PCIe access",
            "contract": file_binding(path), "priors": priors, "vectors": vectors, "runs": 3,
            "physical_execution": False}


def run_suite(args, out, log):
    if args.suite == "hil-contract":
        return validate_hil()
    cases = frozen(args.golden, args.workload)
    out = Path(tempfile.mkdtemp(prefix="run-", dir=out))
    log.write(f"Simulation artifacts: {out}\n")
    if args.suite == "behavior":
        cases.extend(behavior_cases())
        text = simulate(cases, out / "pristine", timeout=1050)
        log.write(text)
        rows, _ = compare_core(text, cases)
        return {"rows": rows, "frozen_publication": PUBLICATION}
    if args.suite == "integration":
        cases.extend(board_cases())
        cases += [case(f"shell_{n}", payload(f"shell/{n}", n)) for n in (31, 32, 33, 65536)]
        text = simulate(cases, out / "pristine", integration=True)
        log.write(text)
        return {"rows": compare_shell(text, cases), "frozen_publication": PUBLICATION}

    prerequisite_path = "evidence/rivet_behavior/result.json"
    behavior = checked_json(prerequisite_path)
    require(behavior["status"] == "passed" and behavior["suite"] == "behavior"
            and behavior["frozen_publication"] == PUBLICATION, "Missing current pristine behavior witness")
    cases += [v for v in board_cases() if v.name in ("fips56", "binary65")]
    previous = behavior["rows"]
    extra = {row["case"]: row for row in previous[7:]}
    require(len(previous) >= len(cases), "Incomplete pristine behavior witness")
    for i, vector in enumerate(cases):
        baseline = previous[i] if i < 7 else extra[vector.name]
        require(baseline["case"] == vector.name and baseline["bytes"] == len(vector.data)
                and baseline["digest"] == vector.digest.hex() and baseline["error"] == vector.error,
                f"No pristine comparator for {vector.name}")
    witnesses = {}
    for name in MUTANTS:
        text = simulate(cases, out / name, mutant=name)
        log.write(f"\n--- {name} ---\n{text}")
        rows, mismatches = compare_core(text, cases, negative=True)
        require(mismatches, f"No witnessed mismatch for executing mutant {name}")
        if name == "interblock_chaining":
            require(any(row["bytes"] >= 64 for row in mismatches), "Chaining mutant escaped on multi-block vectors")
        witnesses[name] = {"first_mismatch": mismatches[0], "observed_rows": rows}
    return {"mutants": witnesses, "pristine": file_binding(prerequisite_path), "frozen_publication": PUBLICATION}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--suite", choices=("behavior", "integration", "sensitivity", "hil-contract"), required=True)
    parser.add_argument("--golden", type=Path)
    parser.add_argument("--workload", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    sim = args.suite != "hil-contract"
    if (sim and (args.golden is None or args.workload is None)) or (
        not sim and (args.golden is not None or args.workload is not None)
    ):
        parser.error("--golden and --workload must both be provided for simulation and neither for hil-contract")
    args.out.mkdir(parents=True, exist_ok=True)
    result_path = args.out / "result.json"
    result = {"schema": "rivet-h1-verification/v1", "suite": args.suite}
    with result_path.open("xb") as output, (
        (args.out / "native.log").open("x") if sim else nullcontext()
    ) as log:
        try:
            result.update(run_suite(args, args.out, log), status="passed")
        except (OSError, ValueError, KeyError) as error:
            print(str(error), file=sys.stderr)
            if log is not None:
                log.write(f"\nFAIL: {error}\n")
            result.update(status="failed", detail=str(error))
        output.write(json_bytes(result))
    return int(result["status"] != "passed")


if __name__ == "__main__":
    raise SystemExit(main())
