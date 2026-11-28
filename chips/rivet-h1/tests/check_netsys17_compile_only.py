'''Read-only verifier for retained NETSYS17 Windows CompileOnly evidence.

Run at the project root. Step 256 establishes historical readiness only;
prior-worker retirement, generic Add-Type, and the offline stress report do
not establish that this invocation ran. This check grants no execution,
physical-evidence, or engineering acceptance.
'''

import hashlib
import json
import os
import re
import stat
import sys
from contextlib import ExitStack
from dataclasses import dataclass
from decimal import Decimal
from pathlib import PurePosixPath
from typing import Callable


RUN = 'run-0002'
CONTRACT = 'a8a0d1c9ef53d7ba8709c2df224e62b44b472d6ba2b71f5fb865d8a2a4856f8b'
MIB = 1024 * 1024
ROWS = 45
WRITES = 81153
NS = 1_000_000_000
RESERVED = {'.vulcan', '.tooling', '.git', 'vulcan'}
VECTORS = (
    ('empty', 0), ('abc', 3), ('fips56', 56), ('binary64', 64),
    ('binary65', 65), ('binary1024', 1024), ('binary1', 1), ('binary55', 55),
    ('binary63', 63), ('binary119', 119), ('binary120', 120), ('binary128', 128),
    ('binary8192', 8192), ('binary32768', 32768), ('binary65536', 65536),
)


class InvalidEvidence(Exception):
    pass


def require(condition, message):
    if not condition:
        raise InvalidEvidence(message)


@dataclass(frozen=True)
class Publication:
    producer: str
    path: str
    sha256: str
    limit: int = MIB

    def reference(self):
        return {'path': self.path, 'sha256': self.sha256}


READINESS = Publication(
    'authenticated Runtime readiness reconciliation',
    'evidence/runtime-reconciliation/netsys17-readiness-cleared-run-0002-step256.json',
    'c78b4dc534fd945d7e8c5f3dc5a371c1b2c6f5cf62a32b7e2eefeb585e55707a',
)
BOARD = Publication('Verifier board contract', 'fpga/board_hil.json',
                    '7bcdaacad239d5d2187ea693f0212b8e6bcc8672bf9fa2307455498e41be76d0')
OFFLINE = Publication(
    'Runtime-retained hil_contract report from tests/verify_hil_stress.py',
    'evidence/rivet_hil_stress_contract/result.json',
    '15e93d6014f4bcab729a94deda6d86385c530499ebec3c50b15feff5a7c7c502',
)
HOST = Publication('NETSYS17 platform host-board reference',
                   'platform-inputs/netsys17/host-board-reference.json',
                   'b75bcce124d1345d4611d2b7e258a1ecb6abc9a1836ff324fb5fd7da04d95333')
CONFIG = Publication('project managed collector configuration', 'tests/platform_config.json',
                     '9655edcab1ace1b2ecb4842d306a4a76e75fb2775fb99d8a1e2af3b8730e6854')
COLLECTOR = Publication('project managed collector entry point', 'tests/collector.py',
                        '3ade62778b9763ec0bf34d46e67107d4906033e9de1e4369bbac802a95784bee')
SCRIPT = Publication('Verifier Windows business script', 'tests/business-test.ps1',
                     '9b26c6f8434a7a50ab4e448d1bbfdcbd540bfbf93bba6862f75fd41c3e058ddf')
COMPANION = Publication('Verifier Windows workload companion', 'tests/Workload.cs',
                        'ef80ff210e23d83f8dec9491a1c0539814446496e08b7b44e7d780f8c2843d5b')
PROJECT = (READINESS, BOARD, OFFLINE, HOST, CONFIG, COLLECTOR, SCRIPT, COMPANION)

# Roles describe evidence, not filenames or a manifest format. A single native
# Runtime original can cover multiple roles. No matching original publication
# paths or byte pins were declared for these roles in the reviewed inputs.
RUNTIME_ROLES = {
    'launch': 'Runtime NETSYS17 Windows CompileOnly dispatch and launcher outcome, including refusal or verified compilation of the bound inputs',
    'capture': 'Runtime process exit and complete stdout/stderr capture with original byte counts, truncation status and return bounds',
    'trace': 'Runtime-retained original CompileOnly trace file',
    'timing': 'Runtime full-volume Windows process and capture/serialization measurements for the same invocation',
    'pcie': 'Runtime complete PCIe-access audit covering the launched scope',
    'job': 'Runtime Windows Job assignment and retirement observations for the launched process',
    'workers': 'Runtime launched-worker inventory and local/remote retirement observations',
}
RUNTIME_PUBLICATIONS: dict[str, Publication] = {}


def is_sha256(value):
    return isinstance(value, str) and re.fullmatch('[0-9a-f]{64}', value) is not None


def read_original(publication):
    name = publication.path
    path = PurePosixPath(name)
    require(path.parts and path.as_posix() == name and not path.is_absolute()
            and chr(92) not in name and ':' not in name
            and all(part != '..' and part.casefold() not in RESERVED for part in path.parts),
            f'{publication.producer}: invalid project-relative publication path')
    require(is_sha256(publication.sha256), f'{name}: invalid reviewed SHA-256 pin')
    try:
        with ExitStack() as stack:
            directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
            parent = os.open('.', directory_flags)
            stack.callback(os.close, parent)
            for component in path.parts[:-1]:
                parent = os.open(component, directory_flags, dir_fd=parent)
                stack.callback(os.close, parent)
            fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            stream = stack.enter_context(os.fdopen(fd, 'rb'))
            require(stat.S_ISREG(os.fstat(fd).st_mode), f'{name}: not a regular file')
            data = stream.read(publication.limit + 1)
    except FileNotFoundError as exc:
        raise InvalidEvidence(f'{publication.producer}: missing publication at {name}') from exc
    except OSError as exc:
        raise InvalidEvidence(f'{publication.producer}: cannot read {name}: {exc.strerror}') from exc
    require(len(data) <= publication.limit, f'{name}: exceeds the evidence read bound')
    require(hashlib.sha256(data).hexdigest() == publication.sha256,
            f'{name}: SHA-256 does not match the reviewed pin')
    return data


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'duplicate JSON member in evidence')
        result[key] = value
    return result


def reject_constant(_):
    raise InvalidEvidence('non-finite JSON number in evidence')


def object_value(value, label):
    require(isinstance(value, dict), f'{label}: expected a JSON object')
    return value


def json_object(raw, label):
    try:
        value = json.loads(raw.decode('utf-8'), object_pairs_hook=unique_object,
                           parse_float=Decimal, parse_constant=reject_constant)
    except (UnicodeDecodeError, ValueError, RecursionError) as exc:
        raise InvalidEvidence(f'{label}: expected one strict UTF-8 JSON object') from exc
    return object_value(value, label)


def integer(value, expected):
    return type(value) is int and value == expected


def positive_integer(value):
    return type(value) is int and value > 0


def positive_seconds(value, label):
    require(type(value) in (int, Decimal) and 0 < value < 4800,
            f'{label}: invalid timing baseline')
    return Decimal(value)


def check_project(local):
    readiness = json_object(local[READINESS.path], READINESS.path)
    require(readiness.get('schema') == 'vulcan-netsys17-readiness-reconciliation/v1'
            and readiness.get('evaluated_by') == 'authenticated_runtime_host_daemon'
            and readiness.get('active_run') == RUN and integer(readiness.get('step'), 256)
            and readiness.get('quarantine_file_present') is False
            and readiness.get('execution_authority') is False
            and readiness.get('engineering_acceptance') is False,
            'step-256 readiness reconciliation does not match the assignment')
    board = json_object(local[BOARD.path], BOARD.path)
    report = json_object(local[OFFLINE.path], OFFLINE.path)
    native = object_value(board.get('native_collector'), 'native collector')
    plan = object_value(board.get('experiment_plan'), 'experiment plan')
    require(native.get('configuration') == CONFIG.reference()
            and native.get('api_sources') == [HOST.reference()]
            and native.get('workload_sources') == {
                'business_script': SCRIPT.reference(), 'companion': COMPANION.reference()}
            and native.get('argv') == ['python3', COLLECTOR.path, '--config', CONFIG.path]
            and native.get('managed_board_owner') is True
            and integer(native.get('timeout_s'), 4800), 'managed collector bindings differ')
    vectors = plan.get('vectors')
    require(plan.get('protocol') == 'reviewed-native-v1'
            and plan.get('workload_protocol') == 'softreg-readback/v1'
            and integer(board.get('runs'), 3) and isinstance(vectors, list)
            and len(vectors) == len(VECTORS), 'board protocol or vector count differs')
    require(report.get('contract') == BOARD.reference() and report.get('vectors') == vectors
            and integer(report.get('runs'), 3) and report.get('suite') == 'hil_contract'
            and report.get('status') == 'passed' and report.get('physical_execution') is False,
            'offline report is not the bound offline qualification model')
    model = object_value(report.get('qualification_model'), 'offline timing model')
    for key, expected in (
        ('comparisons', ROWS), ('input_writes', WRITES), ('beats_per_record', 1024),
        ('trace_limit_bytes', 2 * MIB), ('combined_capture_limit_bytes', 4 * MIB),
        ('return_json_limit_bytes', 16 * MIB), ('staging_reserve_s', 240),
        ('recovery_reserve_s', 420),
    ):
        require(integer(model.get(key), expected), f'offline timing model: {key} differs')
    trace_upper = model.get('trace_upper_bytes')
    require(positive_integer(trace_upper) and trace_upper <= 2 * MIB
            and is_sha256(model.get('staged_sha256'))
            and model.get('trace_encoding') == 'ready-write-packed/v1'
            and model.get('no_progress_s') == 3
            and model.get('requires_managed_windows_compile_only_qualification') is True,
            'offline trace, staging, or deadline model differs')
    coverage = object_value(report.get('coverage'), 'offline coverage')
    payload_pins = object_value(coverage.get('payload_sha256'), 'offline payload hashes')
    fixtures = []
    for index, ((vector_id, size), raw_vector) in enumerate(zip(VECTORS, vectors)):
        vector = object_value(raw_vector, vector_id)
        require(vector.get('id') == vector_id and vector.get('comparison') == {'format': 'bytes'},
                f'{vector_id}: unexpected vector order or comparison')
        stem = f'tests/{"hil" if index < 6 else "hil-stress"}/{vector_id}'
        paths = {
            'input': stem + '.json', 'expected': stem + '.bin',
            'oracle_source': 'tests/oracle.py' if index < 6 else 'tests/hil_stress_oracle.py',
        }
        bound = {}
        for kind, path in paths.items():
            ref = object_value(vector.get(kind), f'{vector_id} {kind}')
            require(ref.get('path') == path and is_sha256(ref.get('sha256')),
                    f'{vector_id}: invalid {kind} binding')
            bound[kind] = Publication(f'board_hil.json {vector_id} {kind}', path, ref['sha256'])
        input_doc = json_object(read_original(bound['input']), paths['input'])
        payload_hex = object_value(input_doc.get('inputs'), paths['input']).get('payload_hex')
        require(isinstance(payload_hex, str) and len(payload_hex) == 2 * size
                and re.fullmatch('[0-9A-Fa-f]*', payload_hex) is not None,
                f'{vector_id}: invalid payload bytes or length')
        payload = bytes.fromhex(payload_hex)
        digest = read_original(bound['expected'])
        require(len(digest) == 32 and hashlib.sha256(payload).digest() == digest
                and digest.hex() == payload_pins.get(vector_id), f'{vector_id}: full digest differs')
        read_original(bound['oracle_source'])
        fixtures.append((vector_id, payload, digest))
    return model, tuple(fixtures)


# These types are in-memory observations, not a Runtime publication schema.
# A reviewed decoder must read the actual pinned originals and preserve native
# process/worker identities, byte streams and counters. It must not infer facts
# from the fixture plan, the readiness receipt, or generic compilation logs.
@dataclass(frozen=True)
class Launch:
    invocation: str
    process: str
    run: str
    host: str
    os_name: str
    contract_sha256: str
    loaded_sha256: dict[str, str]
    staged_sha256: str
    argv: tuple[str, ...]
    template_argv: tuple[str, ...]
    registry_override: bool
    outcome: str
    refusal: str | None
    bound_compilation_completed: bool


@dataclass(frozen=True)
class Capture:
    invocation: str
    process: str
    exit_code: int
    deadline_expired: bool
    complete: bool
    truncated: bool
    stdout: bytes
    stderr: bytes
    stdout_produced_bytes: int
    stderr_produced_bytes: int
    trace_file: bytes
    combined_limit_bytes: int
    return_limit_bytes: int
    return_bytes: int


@dataclass(frozen=True)
class Timing:
    invocation: str
    process_ns: int
    full_volume_capture_serialization_ns: int


@dataclass(frozen=True)
class AccessAudit:
    invocation: str
    complete_through_retirement: bool
    device_open_attempts: int
    ioctl_attempts: int
    mmio_reads: int
    mmio_writes: int


@dataclass(frozen=True)
class Retirement:
    job_invocation: str
    worker_invocation: str
    assigned_process: str
    assigned_job: str
    retired_job: str
    job_retirement_confirmed: bool
    active_job_processes: int
    worker_inventory_complete: bool
    launched_workers: frozenset[str]
    confirmed_retired_workers: frozenset[str]


@dataclass(frozen=True)
class RuntimeFacts:
    launch: Launch
    capture: Capture
    timing: Timing
    pcie: AccessAudit
    retirement: Retirement


@dataclass(frozen=True)
class PackedRecord:
    words_msb_first: bytes
    ready_polls: tuple[int, ...]


@dataclass(frozen=True)
class TraceRow:
    run: int
    vector_id: str
    digest: bytes
    other_transactions: int
    records: tuple[PackedRecord, ...]


@dataclass(frozen=True)
class TraceFacts:
    encoding: str
    reference_identity_matches: bool
    rows: tuple[TraceRow, ...]


# Bind these only when the actual producer paths, hashes and native formats
# have been published and reviewed. No paths or evidence are accepted via CLI.
DECODE_RUNTIME: Callable[[dict[str, bytes], dict[str, bytes]], RuntimeFacts] | None = None
DECODE_TRACE: Callable[[dict, bytes], TraceFacts] | None = None


def check_capture(capture, model):
    require(integer(capture.exit_code, 0) and capture.deadline_expired is False,
            'Windows CompileOnly did not exit zero without a deadline')
    require(capture.complete is True and capture.truncated is False,
            'Runtime did not prove complete, untruncated capture and return')
    require(integer(capture.stdout_produced_bytes, len(capture.stdout))
            and integer(capture.stderr_produced_bytes, len(capture.stderr)),
            'captured byte counts do not match the original process streams')
    require(capture.trace_file == capture.stdout and 0 < len(capture.trace_file) <= 2 * MIB,
            'trace and stdout must be byte-identical and no larger than 2 MiB')
    require(integer(capture.combined_limit_bytes, 4 * MIB)
            and max(len(capture.stdout), model['trace_upper_bytes']) + len(capture.stderr) < 4 * MIB,
            'trace and stderr do not leave headroom under the 4 MiB process-output cap')
    require(integer(capture.return_limit_bytes, 16 * MIB)
            and positive_integer(capture.return_bytes) and capture.return_bytes < 16 * MIB,
            'Runtime return did not fit the active return bound')
    return json_object(capture.stdout, 'retained Windows stdout/trace')


def check_trace(trace, fixtures):
    require(trace.encoding == 'ready-write-packed/v1' and trace.reference_identity_matches is True,
            'trace encoding or bound reference identity differs')
    require(len(trace.rows) == ROWS, 'trace does not have all 45 rows')
    writes = 0
    for number, row in enumerate(trace.rows):
        run, index = divmod(number, len(fixtures))
        vector_id, payload, digest = fixtures[index]
        label = f'run {run + 1}, {vector_id}'
        require(integer(row.run, run + 1) and row.vector_id == vector_id,
                f'{label}: row is missing, duplicated or out of order')
        require(row.digest == digest and positive_integer(row.other_transactions),
                f'{label}: full digest differs or non-stream transactions are absent')
        observed = bytearray()
        for record in row.records:
            count = len(record.ready_polls)
            require(0 < count <= 1024 and len(record.words_msb_first) == 4 * count
                    and all(positive_integer(n) and n <= 0xffffffff for n in record.ready_polls),
                    f'{label}: invalid packed word or ready-poll record')
            observed.extend(record.words_msb_first)
            writes += count
        require(observed == payload + bytes((-len(payload)) % 4),
                f'{label}: observed writes, input bytes or final lanes differ')
    require(writes == WRITES, 'trace does not prove exactly 81,153 offline input writes')


def check_headroom(model, timing):
    retained = object_value(model.get('retained_timing'), 'retained MMIO timing')
    empty_ns = retained.get('cold_empty_row_ns')
    row_ns = retained.get('cold_1024_byte_row_ns')
    row_writes = retained.get('cold_1024_byte_row_writes')
    require(integer(retained.get('attempt'), 28) and positive_integer(empty_ns)
            and positive_integer(row_ns) and integer(row_writes, 256)
            and is_sha256(retained.get('physical_trace_sha256')),
            'attempt-28 retained MMIO timing is missing or malformed')
    require(positive_integer(timing.process_ns)
            and positive_integer(timing.full_volume_capture_serialization_ns),
            'measured Windows process or full-volume capture timing is missing')
    mmio = (Decimal(ROWS * empty_ns) + Decimal(WRITES * row_ns) / row_writes) / NS
    serialization = max(positive_seconds(model.get('offline_python_capture_serialization_s'),
                                         'offline serialization'),
                        Decimal(timing.full_volume_capture_serialization_ns) / NS)
    business = max(Decimal(timing.process_ns) / NS, mmio + serialization + positive_seconds(
        retained.get('business_capture_s'), 'retained business capture'))
    # The retained gate baseline is charged in full; neither reserve can buy
    # business headroom. Restoration is in the campaign, staging in the collector.
    campaign_work = positive_seconds(retained.get('total_gate_s'), 'retained gate') + business
    campaign_budget = 2 * campaign_work + model['recovery_reserve_s']
    collector_budget = campaign_budget + model['staging_reserve_s']
    require(2 * business < 180, '2x business estimate does not fit below 180 s')
    require(campaign_budget < 3000, '2x campaign estimate does not fit with 420 s restoration reserve')
    require(collector_budget < 4800, '2x collector estimate does not fit with both reserves intact')


def check_runtime(facts, model, fixtures, decode_trace, host_reference):
    launch, capture = facts.launch, facts.capture
    timing, audit, retirement = facts.timing, facts.pcie, facts.retirement
    require(launch.outcome == 'completed' and launch.refusal is None,
            'Runtime launcher refused the invocation or did not prove completion')
    require(bool(launch.invocation) and bool(launch.process)
            and (launch.run, launch.host, launch.os_name) == (RUN, 'NETSYS17', 'Windows')
            and launch.contract_sha256 == CONTRACT and launch.staged_sha256 == model['staged_sha256']
            and launch.argv == launch.template_argv and '-CompileOnly' in launch.argv
            and launch.registry_override is False and launch.bound_compilation_completed is True,
            'launch does not prove the exact reviewed Windows CompileOnly invocation')
    for binding in (BOARD, HOST, CONFIG, SCRIPT, COMPANION):
        require(launch.loaded_sha256.get(binding.path) == binding.sha256,
                f'Runtime did not prove the bound input for {binding.path}')
    require(all(token == launch.invocation for token in (
        capture.invocation, timing.invocation, audit.invocation,
        retirement.job_invocation, retirement.worker_invocation,
    )) and capture.process == launch.process,
            'Runtime originals do not identify the same invocation and process')
    trace_doc = check_capture(capture, model)
    check_trace(decode_trace(trace_doc, host_reference), fixtures)
    check_headroom(model, timing)
    require(audit.complete_through_retirement is True and all(integer(n, 0) for n in (
        audit.device_open_attempts, audit.ioctl_attempts, audit.mmio_reads, audit.mmio_writes,
    )), 'Runtime did not prove zero PCIe access over the full launched scope')
    require(retirement.assigned_process == launch.process and bool(retirement.assigned_job)
            and retirement.retired_job == retirement.assigned_job
            and retirement.job_retirement_confirmed is True
            and integer(retirement.active_job_processes, 0),
            'Runtime did not prove retirement of the Windows Job assigned to this process')
    require(retirement.worker_inventory_complete is True and bool(retirement.launched_workers)
            and all(retirement.launched_workers)
            and retirement.launched_workers == retirement.confirmed_retired_workers,
            'Runtime did not prove retirement of every local and remote worker for this invocation')


def main():
    errors = []
    local = {}
    for publication in PROJECT:
        try:
            local[publication.path] = read_original(publication)
        except InvalidEvidence as exc:
            errors.append(str(exc))
    context = None
    if len(local) == len(PROJECT):
        try:
            context = check_project(local)
        except InvalidEvidence as exc:
            errors.append(str(exc))
    originals = {}
    for role, producer in RUNTIME_ROLES.items():
        publication = RUNTIME_PUBLICATIONS.get(role)
        if publication is None:
            errors.append(f'{producer}: no reviewed project-relative original published for {RUN}')
            continue
        try:
            originals[role] = read_original(publication)
        except InvalidEvidence as exc:
            errors.append(str(exc))
    if len(originals) == len(RUNTIME_ROLES):
        if DECODE_RUNTIME is None or DECODE_TRACE is None:
            errors.append('NETSYS17 platform publication lacks reviewed native evidence decoding')
        elif context is not None:
            try:
                model, fixtures = context
                check_runtime(DECODE_RUNTIME(originals, local), model, fixtures,
                              DECODE_TRACE, local[HOST.path])
            except InvalidEvidence as exc:
                errors.append(str(exc))
    for error in errors:
        print(f'NETSYS17 CompileOnly: {error}', file=sys.stderr)
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
