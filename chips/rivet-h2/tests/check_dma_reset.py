#!/usr/bin/env python3
"""Qualify an independently admitted Verilator with a DUT-free FIFO reset test.

Run from the project root. Supply the platform-maintained native compiler via
--verilator and a fresh attempt-specific JSON path via --output. The probe,
binary, and logs are generated under <output>.work, not supplied as inputs.
This qualifier does not admit the candidate or replace either SoftShell
integration configuration or any existing check or native gate.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys


SOURCE = 'tests/check_dma_reset.py'
MODEL = 'vendor/altera_mf.v'
MODEL_SHA256 = 'a78fb7bd9bb91cbe716cb4e2f318183a0fbbd4848cf38fdc363c53f309c37f61'
RESERVED = {'.vulcan', '.tooling', '.git', 'VULCAN'}

PROBE = r"""`timescale 1ns/1ps
module fifo_probe;
  logic wrclk = 0, rdclk = 0, aclr = 0, wrreq = 0;
  wire rdempty, wrempty, wrfull;
  string scenario;

  always #5 wrclk = ~wrclk;
  always #38 rdclk = ~rdclk;

  dcfifo #(
    .intended_device_family("Arria 10"),
    .lpm_width(8), .lpm_numwords(16), .lpm_widthu(4),
    .lpm_showahead("ON"),
    .overflow_checking("ON"), .underflow_checking("ON"),
    .rdsync_delaypipe(4), .wrsync_delaypipe(4),
    .read_aclr_synch("ON"), .write_aclr_synch("ON")
  ) fifo (
    .data(8'ha7), .wrclk(wrclk), .wrreq(wrreq), .wrfull(wrfull),
    .wrempty(wrempty), .rdclk(rdclk), .rdreq(1'b0), .rdempty(rdempty),
    .aclr(aclr)
  );

  task automatic expect_empty(input string phase);
    if (rdempty !== 1'b1)
      $fatal(1, "DMA_RESET_ASSERT case=%s phase=%s rdempty=%b expected=1",
             scenario, phase, rdempty);
  endtask

  initial begin : exercise
    bit settled;
    settled = $test$plusargs("settled");
    scenario = "early";
    if (settled) scenario = "settled";

    #1 aclr = 1;
    repeat (8) @(negedge rdclk);
    #2 aclr = 0;
    repeat (8) @(negedge rdclk);
    expect_empty("initial");

    // This write and the write-side observation fit before the next rdclk rise.
    wrreq = 1;
    @(posedge wrclk);
    if (wrfull !== 1'b0)
      $fatal(1, "DMA_RESET_ASSERT case=%s write not accepted", scenario);
    @(negedge wrclk);
    wrreq = 0;
    repeat (2) @(negedge wrclk);
    #1;
    if (wrempty !== 1'b0)
      $fatal(1, "DMA_RESET_ASSERT case=%s missing write-side entry", scenario);

    if (settled) begin
      for (int i = 0; i < 16 && (rdempty !== 1'b0); i++) begin
        @(negedge rdclk);
        #2;
      end
      if (rdempty !== 1'b0)
        $fatal(1, "DMA_RESET_ASSERT case=%s entry did not reach read side", scenario);
    end else begin
      expect_empty("before_visibility");
    end
    $display("DMA_RESET_BEFORE case=%s wrempty=%b rdempty=%b",
             scenario, wrempty, rdempty);

    aclr = 1;
    repeat (20) @(posedge wrclk);
    repeat (8) begin
      @(negedge rdclk);
      #2;
      expect_empty("held");
    end
    $display("DMA_RESET_EMPTY case=%s phase=held rdempty=1", scenario);

    aclr = 0;
    repeat (8) begin
      @(posedge rdclk);
      expect_empty("released_at_read_edge");
      #2;
      expect_empty("released_after_read_edge");
    end
    $display("DMA_RESET_EMPTY case=%s phase=released rdempty=1", scenario);
    $finish;
  end

  initial begin
    #10000;
    $fatal(1, "DMA_RESET_ASSERT case=%s probe watchdog expired", scenario);
  end
endmodule
"""


def project_path(name):
    path = Path(name)
    if (not path.parts or path.is_absolute() or path.as_posix() != name
            or any(part == '..' or part in RESERVED for part in path.parts)):
        raise ValueError(f'not a canonical, non-reserved project path: {name!r}')
    resolved = path.resolve().relative_to(Path.cwd())
    if any(part in RESERVED for part in resolved.parts):
        raise ValueError(f'path resolves into a reserved directory: {name!r}')
    return path


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def file_record(path, producer):
    return {'path': path.as_posix(), 'producer': producer, 'sha256': sha256(path)}


def command(report, argv, log, timeout, env):
    entry = {'argv': argv, 'cwd': '.', 'log': log.as_posix(), 'timeout_s': timeout}
    report['commands'].append(entry)
    with log.open('x', encoding='utf-8') as stream:
        try:
            proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=stream,
                                    stderr=subprocess.STDOUT, env=env,
                                    start_new_session=True)
        except OSError as exc:
            entry['launch_error'] = str(exc)
            stream.write(f'{exc}\n')
            return entry
        with proc:
            try:
                proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                entry['timed_out'] = True
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.wait()
        entry['exit_code'] = proc.returncode
    return entry


def succeeded(entry):
    return entry.get('exit_code') == 0 and not entry.get('timed_out')


def qualify(args, work, report):
    inputs = report['inputs']
    problems = report['problems']
    model = simulator = support = None

    try:
        model = project_path(MODEL)
        if not model.is_file():
            raise ValueError(f'missing platform vendor publication: Quartus 17.1 {MODEL}')
        inputs['quartus_model'] = file_record(model, 'Intel Quartus 17.1 platform vendor library')
        if inputs['quartus_model']['sha256'] != MODEL_SHA256:
            raise ValueError(f'{MODEL} SHA-256 mismatch; expected {MODEL_SHA256}')
    except (OSError, ValueError) as exc:
        problems.append(str(exc))

    try:
        if not args.verilator:
            raise ValueError('missing platform maintenance publication: project-scoped native '
                             'Verilator compiler; no declared path was bound via --verilator')
        simulator = project_path(args.verilator)
        if not simulator.is_file() or not os.access(simulator, os.X_OK):
            raise ValueError(f'missing or non-executable platform Verilator: {simulator}')
        with simulator.open('rb') as stream:
            if stream.read(4) != b'\x7fELF':
                raise ValueError(f'{simulator}: bind the native Verilator executable, not a launcher')
        inputs['simulator'] = file_record(simulator, 'platform maintenance')
    except (OSError, ValueError) as exc:
        problems.append(str(exc))

    if args.verilator_root:
        try:
            support = project_path(args.verilator_root)
            if not support.is_dir():
                raise ValueError(f'missing platform Verilator support publication: {support}')
            inputs['verilator_root'] = {'path': support.as_posix(), 'producer': 'platform maintenance'}
        except (OSError, ValueError) as exc:
            problems.append(str(exc))

    if problems:
        return

    report['status'] = 'failed'
    work.mkdir(parents=True)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    env = os.environ.copy()
    for key in ('VERILATOR_ROOT', 'VERILATOR_BIN', 'VERILATOR_TEST_FLAGS'):
        env.pop(key, None)
    env['LC_ALL'] = 'C'
    if support is not None:
        env['VERILATOR_ROOT'] = str(support.resolve())

    compiler = './' + simulator.as_posix()
    version_log = work / 'version.log'
    version_cmd = command(report, [compiler, '--version'], version_log, 10, env)
    version = next((line for line in version_log.read_text(encoding='utf-8', errors='replace').splitlines()
                    if line.startswith('Verilator ')), None)
    if not succeeded(version_cmd) or version is None:
        problems.append(f'could not identify the bound Verilator; see {version_log}')
        return
    inputs['simulator']['version'] = version

    probe = work / 'fifo_probe.sv'
    with probe.open('x', encoding='utf-8', newline='\n') as stream:
        stream.write(PROBE)
    report['probe'] = file_record(probe, SOURCE)
    obj = work / 'obj'
    build_log = work / 'compile.log'
    build = command(report, [compiler, '--binary', '--timing', '--assert', '-Wno-fatal',
                             '-j', '1', '--Mdir', obj.as_posix(), '-o', 'sim',
                             '--top-module', 'fifo_probe', probe.as_posix(), '-v', MODEL],
                    build_log, 120, env)
    binary = obj / 'sim'
    if not succeeded(build) or not binary.is_file() or not os.access(binary, os.X_OK):
        problems.append(f'FIFO probe compile did not produce an executable; see {build_log}')
        return
    report['probe_binary'] = file_record(binary, 'FIFO probe compile')

    for scenario, extra, before in (('early', [], 1), ('settled', ['+settled'], 0)):
        log = work / (scenario + '.log')
        run = command(report, ['./' + binary.as_posix(), *extra], log, 30, env)
        expected = [f'DMA_RESET_BEFORE case={scenario} wrempty=0 rdempty={before}',
                    f'DMA_RESET_EMPTY case={scenario} phase=held rdempty=1',
                    f'DMA_RESET_EMPTY case={scenario} phase=released rdempty=1']
        observed = []
        assertion = None
        with log.open(encoding='utf-8', errors='replace') as stream:
            for raw in stream:
                line = raw.rstrip('\r\n')
                if line.startswith(('DMA_RESET_BEFORE ', 'DMA_RESET_EMPTY ')):
                    observed.append(line)
                if assertion is None and 'DMA_RESET_ASSERT ' in line:
                    assertion = line
        passed = succeeded(run) and observed == expected and assertion is None
        report['cases'][scenario] = {'passed': passed, 'observations': observed,
                                     'first_divergent_assertion': assertion, 'log': log.as_posix()}
        if not passed:
            problems.append(assertion or f'{scenario}: simulator failed or reset witnesses incomplete; see {log}')

    for name in ('simulator', 'quartus_model'):
        bound = inputs[name]
        if sha256(project_path(bound['path'])) != bound['sha256']:
            problems.append(f'{name} changed during qualification: {bound["path"]}')
    if not problems:
        report['status'] = 'passed'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verilator', help='admitted project-relative native Verilator executable')
    parser.add_argument('--verilator-root', help='admitted project-relative support root, if needed')
    parser.add_argument('--output', required=True, help='fresh project-relative attempt receipt')
    args = parser.parse_args()

    try:
        source = project_path(SOURCE)
        if source.resolve() != Path(__file__).resolve():
            raise ValueError(f'run {SOURCE} from the project root')
        output = project_path(args.output)
        if output.resolve() != Path.cwd() / output or output.exists():
            raise ValueError(f'output must be a fresh path without symlink redirection: {output}')
        work = output.with_name(output.name + '.work')
        report = {
            'schema': 'rivet-h2-dma-reset-qualification/v1',
            'status': 'blocked',
            'scope': 'DUT-free FIFO reset only',
            'integration': 'Unchanged 512- and 576-bit SoftShell checks require independent admission.',
            'inputs': {'collector': file_record(source, 'Verifier')},
            'commands': [], 'cases': {}, 'problems': [],
        }
        try:
            qualify(args, work, report)
        except (OSError, ValueError) as exc:
            report['problems'].append(str(exc))
        output.parent.mkdir(parents=True, exist_ok=True)
        with output.open('x', encoding='utf-8') as stream:
            json.dump(report, stream, indent=2)
            stream.write('\n')
    except (OSError, ValueError) as exc:
        print(f'dma-reset: {exc}', file=sys.stderr)
        return 1
    for problem in report['problems']:
        print(f'dma-reset: {problem}', file=sys.stderr)
    return 0 if report['status'] == 'passed' else 1


if __name__ == '__main__':
    sys.exit(main())
