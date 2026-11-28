"""Read-only NETSYS17 CompileOnly summary gate for run-0002, review 6d9e19e6.

The reviewed inputs do not declare a consumable Runtime publication for the
live readiness or managed invocation evidence. The CLI fails closed on that
boundary. The private evidence types below describe checks, not a Runtime
wire format or a way to submit unauthenticated evidence.
"""

import hashlib
import json
import math
import re
import sys
from dataclasses import dataclass
from pathlib import Path, PurePosixPath


BOARD = 'fpga/board_hil.json'
REFERENCE = 'platform-inputs/netsys17/host-board-reference.json'
CONFIG = 'tests/platform_config.json'
OFFLINE = 'evidence/rivet_hil_stress_contract/result.json'
HISTORY = 'evidence/runtime-reconciliation/netsys17-readiness-cleared-run-0002-step256.json'
CHECK = 'tests/check_netsys17_compile_only.py'
PINS = {
    BOARD: '7bcdaacad239d5d2187ea693f0212b8e6bcc8672bf9fa2307455498e41be76d0',
    REFERENCE: 'b75bcce124d1345d4611d2b7e258a1ecb6abc9a1836ff324fb5fd7da04d95333',
    CONFIG: '9655edcab1ace1b2ecb4842d306a4a76e75fb2775fb99d8a1e2af3b8730e6854',
    OFFLINE: '15e93d6014f4bcab729a94deda6d86385c530499ebec3c50b15feff5a7c7c502',
    HISTORY: 'c78b4dc534fd945d7e8c5f3dc5a371c1b2c6f5cf62a32b7e2eefeb585e55707a',
    CHECK: '8ee377f494a552ea42c2778a9f27a270a7c18c19267b07e9faacb94b3cbe8bd1',
    'tests/collector.py': '3ade62778b9763ec0bf34d46e67107d4906033e9de1e4369bbac802a95784bee',
}
VECTORS = (
    ('empty', 0), ('abc', 3), ('fips56', 56), ('binary64', 64),
    ('binary65', 65), ('binary1024', 1024), ('binary1', 1), ('binary55', 55),
    ('binary63', 63), ('binary119', 119), ('binary120', 120), ('binary128', 128),
    ('binary8192', 8192), ('binary32768', 32768), ('binary65536', 65536),
)
RUN = 'run-0002'
ROWS, WRITES = 45, 81_153
TRACE_LIMIT, CAPTURE_LIMIT, RETURN_LIMIT = 2 << 20, 4 << 20, 16 << 20
BUSINESS_LIMIT, CAMPAIGN_LIMIT, COLLECTOR_LIMIT = 180, 3000, 4800
STAGING_RESERVE, RECOVERY_RESERVE = 240, 420
MISSING_RUNTIME = (
    'Runtime publications not bound for review 6d9e19e6: current managed-preboard '
    'readiness (step 269; e3615b8b is only a digest prefix, and step 256 is '
    'historical); managed CompileOnly launcher disposition and same-invocation '
    'source bindings, exit status, complete stdout/stderr and return capture; '
    'full-volume model and monotonic timing measurements; zero-PCIe observation; '
    'Windows Job and worker retirement confirmations. No reviewed project-relative '
    'publication paths and bindings for these records were supplied. App2 remains held.'
)


class Rejected(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise Rejected(message)


def same_int(value, expected):
    return type(value) is int and value == expected


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def bound_bytes(name, digest, *, retain=True):
    relative = PurePosixPath(name)
    require(not relative.is_absolute() and relative.as_posix() == name
            and all(part not in {'.', '..', '.vulcan', '.tooling', '.git', 'VULCAN'}
                    for part in relative.parts), f'{name}: invalid check input path')
    path = Path(name)
    try:
        resolved = path.resolve(strict=True)
    except FileNotFoundError as exc:
        raise Rejected(f'{name}: declared publication is missing') from exc
    require(resolved == Path.cwd() / path and resolved.is_file(),
            f'{name}: expected a regular project file, not a symlink')
    hasher = hashlib.sha256()
    data = bytearray()
    with resolved.open('rb') as stream:
        for block in iter(lambda: stream.read(64 * 1024), b''):
            hasher.update(block)
            if retain:
                require(len(data) + len(block) <= 1 << 20, f'{name}: input exceeds read bound')
                data.extend(block)
    require(hasher.hexdigest() == digest, f'{name}: SHA-256 differs from reviewed binding')
    return bytes(data)


def json_object(raw, label):
    def pairs(items):
        result = {}
        for key, value in items:
            require(key not in result, f'{label}: duplicate JSON key {key!r}')
            result[key] = value
        return result

    def reject_constant(value):
        raise Rejected(f'{label}: invalid JSON constant {value}')

    try:
        value = json.loads(raw.decode('utf-8'), object_pairs_hook=pairs, parse_constant=reject_constant)
    except (UnicodeError, json.JSONDecodeError) as exc:
        raise Rejected(f'{label}: expected exactly one UTF-8 JSON summary object: {exc}') from exc
    require(type(value) is dict, f'{label}: expected a JSON object')
    return value


def read_reviewed_inputs():
    board, reference, config, offline, history = (
        json_object(bound_bytes(path, PINS[path]), path)
        for path in (BOARD, REFERENCE, CONFIG, OFFLINE, HISTORY)
    )
    require(history['active_run'] == RUN and history['step'] == 256
            and history['evaluated_by'] == 'authenticated_runtime_host_daemon'
            and history['execution_authority'] is False
            and history['engineering_acceptance'] is False,
            f'{HISTORY}: expected historical reconciliation only')
    require(config == reference['platform_config_template'], f'{CONFIG}: platform template differs')
    require((config['business_timeout_seconds'], config['campaign_timeout_seconds'],
             config['collector_timeout_seconds'], config['staging_reserve_seconds'])
            == (BUSINESS_LIMIT, CAMPAIGN_LIMIT, COLLECTOR_LIMIT, STAGING_RESERVE),
            f'{CONFIG}: managed deadlines or staging reserve differ')
    native = board['native_collector']
    expected_native = reference['board_hil_json_contract']['required_top_level_fields']['native_collector']
    require(native['argv'] == expected_native['argv'] and native['managed_board_owner'] is True
            and same_int(native['timeout_s'], COLLECTOR_LIMIT)
            and native['dma_ownership'] == expected_native['dma_ownership']
            and native['configuration'] == {'path': CONFIG, 'sha256': PINS[CONFIG]}
            and native['api_sources'] == [{'path': REFERENCE, 'sha256': PINS[REFERENCE]}],
            f'{BOARD}: managed collector bindings differ')
    entrypoint = reference['collector_entrypoint']
    require(entrypoint['path'] == 'tests/collector.py'
            and bound_bytes(entrypoint['path'], PINS[entrypoint['path']])
            == entrypoint['exact_python_source'].encode('utf-8'),
            'tests/collector.py: platform collector shim differs')
    bound_bytes(CHECK, PINS[CHECK])
    sources = {path: PINS[path] for path in (BOARD, CONFIG, REFERENCE, CHECK)}
    for role in ('business_script', 'companion'):
        binding = native['workload_sources'][role]
        require(binding['path'] == config[role], f'{BOARD}: {role} path differs')
        bound_bytes(binding['path'], binding['sha256'])
        sources[binding['path']] = binding['sha256']

    platform_errors = []
    for role in ('prior_campaign', 'prior_campaign_result', 'prior_image'):
        path = config[role]
        digest = reference['prior_image_sha256'] if role == 'prior_image' else config[role + '_sha256']
        require(offline['priors'][role] == {'path': path, 'sha256': digest},
                f'{OFFLINE}: platform binding differs for {path}')
        try:
            bound_bytes(path, digest, retain=False)
        except (OSError, Rejected) as exc:
            platform_errors.append(str(exc))
    require(not platform_errors, '; '.join(platform_errors))

    plan = board['experiment_plan']
    vectors = plan['vectors']
    require(plan['protocol'] == 'reviewed-native-v1'
            and plan['workload_protocol'] == 'softreg-readback/v1'
            and board['expected_magic_hex'] == '0x52495645545f4831'
            and same_int(board['runs'], 3)
            and [vector['id'] for vector in vectors] == [name for name, _ in VECTORS],
            f'{BOARD}: modeled campaign identity, runs or vector order differs')
    require(offline['suite'] == 'hil_contract' and offline['status'] == 'passed'
            and offline['physical_execution'] is False and same_int(offline['runs'], 3)
            and offline['contract'] == {'path': BOARD, 'sha256': PINS[BOARD]}
            and offline['vectors'] == vectors, f'{OFFLINE}: offline evidence does not bind this campaign')
    writes = 0
    oracles = set()
    for vector, (name, size) in zip(vectors, VECTORS):
        for role in ('input', 'expected', 'oracle_source'):
            binding = vector[role]
            key = binding['path'], binding['sha256']
            if role == 'oracle_source':
                if key not in oracles:
                    bound_bytes(*key)
                    oracles.add(key)
            elif role == 'input':
                payload_hex = json_object(bound_bytes(*key), key[0])['inputs']['payload_hex']
                require(len(payload_hex) == 2 * size and re.fullmatch('[0-9a-fA-F]*', payload_hex),
                        f'{name}: payload encoding or length differs')
                payload = bytes.fromhex(payload_hex)
            else:
                expected = bound_bytes(*key)
                require(len(expected) == 32 and hashlib.sha256(payload).digest() == expected,
                        f'{name}: bound digest differs from SHA-256 over the raw payload')
        writes += (size + 3) // 4
    model = offline['qualification_model']
    require(len(vectors) * board['runs'] == ROWS and writes * board['runs'] == WRITES
            and same_int(model['comparisons'], ROWS) and same_int(model['input_writes'], WRITES),
            f'{OFFLINE}: modeled rows or input writes differ')
    require((model['trace_limit_bytes'], model['combined_capture_limit_bytes'],
             model['return_json_limit_bytes'], model['staging_reserve_s'], model['recovery_reserve_s'])
            == (TRACE_LIMIT, CAPTURE_LIMIT, RETURN_LIMIT, STAGING_RESERVE, RECOVERY_RESERVE)
            and 0 < model['synthetic_trace_bytes'] <= model['trace_upper_bytes'] <= TRACE_LIMIT
            and model['trace_upper_bytes'] + TRACE_LIMIT <= CAPTURE_LIMIT
            and model['no_progress_s'] == 3 and model['maximum_vector_deadline_s'] > 3
            and model['requires_managed_windows_compile_only_qualification'] is True,
            f'{OFFLINE}: trace, capture or deadline model differs')
    return model, sources


@dataclass(frozen=True)
class _Capture:
    data: bytes
    size: int
    digest: str
    eof: bool
    truncated: bool


@dataclass(frozen=True)
class _Observation:
    # A reviewed adapter would obtain these facts from authenticated Runtime evidence.
    run: str
    invocation: str
    invocation_bindings: dict
    sources: dict
    live_readiness_bound: bool
    launch_accepted: bool
    process_started: bool
    exit_code: int
    timed_out: bool
    return_truncated: bool
    stdout: _Capture
    stderr: _Capture
    modeled_rows: int
    modeled_writes: int
    trace_upper_bytes: int
    return_upper_bytes: int
    monotonic_business_capture_s: float
    full_volume_capture_serialization_s: float
    pcie_observation_complete: bool
    pcie_open_attempts: int
    pcie_operations: int
    job_retirement_confirmed: bool
    job_active_processes: int
    worker_retirement_confirmed: bool


def _qualify(model, sources, observation):
    require(observation is not None, MISSING_RUNTIME)
    e = observation
    require(e.run == RUN and e.live_readiness_bound is True and e.invocation
            and set(e.invocation_bindings) == {'launch', 'sources', 'capture', 'model', 'pcie', 'job', 'worker'}
            and all(value == e.invocation for value in e.invocation_bindings.values()),
            'Runtime: readiness, capture, measurements and retirement must bind the same invocation')
    require(e.launch_accepted is True and e.process_started is True,
            'Runtime: managed CompileOnly launcher refused or start is unconfirmed')
    require(all(e.sources.get(path) == digest for path, digest in sources.items()),
            'Runtime: invocation source bindings differ')
    require(same_int(e.exit_code, 0) and e.timed_out is False and e.return_truncated is False,
            'Runtime: native process exit zero and complete return not confirmed')
    for name, stream in (('stdout', e.stdout), ('stderr', e.stderr)):
        require(stream.eof is True and stream.truncated is False
                and same_int(stream.size, len(stream.data)) and stream.digest == sha256(stream.data),
                f'Runtime: {name} capture incomplete or does not match the invocation receipt')
    require(e.stdout.size + e.stderr.size < CAPTURE_LIMIT, 'Runtime: combined capture has no headroom')
    json_object(e.stdout.data, 'CompileOnly stdout')
    require(same_int(e.modeled_rows, ROWS) and same_int(e.modeled_writes, WRITES),
            'Runtime: expected 45 modeled rows and 81,153 input writes')
    require(type(e.trace_upper_bytes) is int and 0 < e.trace_upper_bytes <= TRACE_LIMIT,
            'Runtime: worst-case trace exceeds the 2 MiB bound or is unmeasured')
    trace_upper = max(e.trace_upper_bytes, model['trace_upper_bytes'])
    require(trace_upper + TRACE_LIMIT <= CAPTURE_LIMIT
            and type(e.return_upper_bytes) is int and trace_upper <= e.return_upper_bytes <= RETURN_LIMIT,
            'Runtime: modeled trace lacks capture or return headroom')
    require(e.pcie_observation_complete is True and same_int(e.pcie_open_attempts, 0)
            and same_int(e.pcie_operations, 0), 'Runtime: zero PCIe access is not confirmed')
    require(e.job_retirement_confirmed is True and same_int(e.job_active_processes, 0)
            and e.worker_retirement_confirmed is True, 'Runtime: Windows Job or worker retirement is unconfirmed')

    for name, value in (('business capture', e.monotonic_business_capture_s),
                        ('full-volume capture and serialization', e.full_volume_capture_serialization_s)):
        require(type(value) in (float, int) and math.isfinite(value) and value > 0,
                f'Runtime: positive monotonic {name} measurement required')
    retained = model['retained_timing']
    mmio_s = (ROWS * retained['cold_empty_row_ns'] + WRITES * retained['cold_1024_byte_row_ns']
              / retained['cold_1024_byte_row_writes']) / 1e9
    business_s = 2 * (mmio_s + max(retained['business_capture_s'], e.monotonic_business_capture_s)
                      + max(model['offline_python_capture_serialization_s'],
                            e.full_volume_capture_serialization_s))
    campaign_s = retained['total_gate_s'] + business_s + RECOVERY_RESERVE
    collector_s = campaign_s + STAGING_RESERVE
    require(business_s <= BUSINESS_LIMIT and campaign_s <= CAMPAIGN_LIMIT and collector_s <= COLLECTOR_LIMIT,
            f'Runtime: measured estimate requires {business_s:.3f}/{campaign_s:.3f}/{collector_s:.3f} s '
            f'for business/campaign/collector with 2x business headroom and 240/420 s reserves')
    return {
        'run': RUN, 'invocation': e.invocation, 'scope': 'managed CompileOnly model qualification',
        'physical_evidence': False, 'app2_execution_authorized': False,
        'modeled_rows': ROWS, 'modeled_input_writes': WRITES, 'trace_upper_bytes': trace_upper,
        'stdout_sha256': e.stdout.digest, 'business_s_with_2x_headroom': business_s,
        'campaign_s_with_recovery': campaign_s, 'collector_s_with_staging': collector_s,
    }


def main():
    try:
        model, sources = read_reviewed_inputs()
    except (OSError, ValueError, KeyError, TypeError) as exc:
        print(f'NETSYS17 CompileOnly blocked: {exc}', file=sys.stderr)
        print(MISSING_RUNTIME, file=sys.stderr)
        return 1
    try:
        # No reviewed Runtime path or format is available to construct an observation.
        summary = _qualify(model, sources, None)
    except Rejected as exc:
        print(f'NETSYS17 CompileOnly blocked: {exc}', file=sys.stderr)
        return 1
    print(json.dumps(summary, allow_nan=False, sort_keys=True))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
