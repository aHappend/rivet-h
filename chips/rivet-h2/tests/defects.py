"""Disposable compiling negative controls for the admitted fault classes."""

from pathlib import Path

from model import context
from verify import CORE, ROOT, CorePlan, build_sim, cpu_slots, digest_file, parallel, require, run, vector


MUTATIONS = (
    ("arithmetic_schedule", "rivet_h2_compress.sv", "32'h9bdc06a7", "32'h9bdc06a6"),
    ("ipad_opad", "rivet_h2_hmac.sv", "{64{8'h36}}", "{64{8'h5c}}"),
    ("long_key", "rivet_h2_hmac.sv", "{hash_digest, 256'd0}", "short_block"),
    ("partial_restore", "rivet_h2_top.sv", ".load_buffer(cmd_context[1399:888])", ".load_buffer(512'd0)"),
    ("padding_length", "rivet_h2_top.sv", ")) << 3;", ")) << 2;"),
    ("restored_outer_seed", "rivet_h2_hmac.sv", "outer_seed <= restore_outer;", "outer_seed <= outer_seed;"),
)


def witnesses(rows):
    p = {}
    for (name, *_), case in zip(MUTATIONS[:5], (rows[1], rows[5], rows[7], rows[3], rows[2]), strict=True):
        test = p[name] = CorePlan()
        test.label(name)
        test.init(case.key)
        if name == "partial_restore":
            # Nonzero bytes in the restored, not-yet-compressed block.
            msg = b"restore!tail"
            test.stream(msg[:8], final=False)
            test.save(0, context(msg[:8]))
            test.op("C", 5)
            test.restore(0)
            test.stream(msg[8:])
            test.answer(vector(name, msg).expected)
        else:
            test.stream(case.data)
            test.answer(case.expected)
    test = p["restored_outer_seed"] = CorePlan()
    test.label("restored_outer_seed")
    key = b"original key"
    test.init(key)
    test.stream(b"abcd", final=False)
    test.save(1, context(b"abcd", key))
    test.init(b"intervening key")
    test.restore(1)
    test.stream(b"efg")
    test.answer(vector("restored_outer_seed", b"abcdefg", key).expected)
    return p


def exercise(rows, folder, deadline):
    tests = witnesses(rows)
    combined = folder / "unmodified.txt"
    combined.write_text("\n".join(line for test in tests.values() for line in test.ops) + "\n")
    receipt = build_sim(folder, "core_tb", [*CORE, "tests/core_tb.sv"], combined, deadline,
                        jobs=min(12, cpu_slots()), tasks_left=4)
    text = Path(receipt["phases"]["run"]["stdout"]).read_text()
    baseline = CorePlan()
    for test in tests.values():
        baseline.results.update(test.results)
        baseline.saves += test.saves
        baseline.restores += test.restores
    baseline_report = baseline.report(text)

    workers = min(3, cpu_slots())

    def mutant(item):
        name, file, old, new = item
        work = folder / name
        work.mkdir()
        source = ROOT / "rtl" / file
        text = source.read_text()
        require(text.count(old) == 1, f"Mutation site must occur exactly once for {name}")
        replacement = work / file
        replacement.write_text(text.replace(old, new))
        sources = [replacement.relative_to(ROOT).as_posix() if Path(path).name == file else path
                   for path in CORE]
        # A harmless protocol witness proves compilation and simulator execution before the negative run.
        probe = work / "elaboration.txt"
        probe.write_text("L elaboration_only\nC 6\nF\n")
        mutation = build_sim(work, "core_tb", [*sources, "tests/core_tb.sv"], probe, deadline,
                             jobs=min(8, max(1, cpu_slots() // workers)),
                             tasks_left=(len(MUTATIONS) + workers - 1) // workers)
        binary = Path(mutation["workspace"]) / "obj/sim"
        witness = tests[name].write(work / "witness.txt")
        output = run([binary, f"+script={witness}"], work, "negative", deadline,
                     cwd=work, failure="DIGEST_MATCH")
        require(f"ASSERT DIGEST_MATCH case={name} " in output, f"{name}: wrong failure witness")
        return {"id": name, "source": file, "original_sha256": digest_file(source),
                "mutant_sha256": digest_file(replacement),
                "compiled_receipt": mutation["receipt"], "witness_sha256": digest_file(witness),
                "assertion": "DIGEST_MATCH", "first_failure": next(line for line in output.splitlines()
                                                                   if "ASSERT DIGEST_MATCH " in line)}

    return {"unmodified": baseline_report, "unmodified_receipt": receipt["receipt"],
            "mutations": parallel(mutant, MUTATIONS, workers=workers)}
