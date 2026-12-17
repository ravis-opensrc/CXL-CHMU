#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Offline guest setup, bounded workload supervision and measured verdicts."""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time


BASE = Path('/sys/bus/cxl/devices')
KD = Path('/sys/kernel/mm/damon/admin/kdamonds/0')
PRODUCER = Path('/sys/kernel/mm/damon/admin/reports/producers/0')
SCHEME = KD / 'contexts/0/schemes/0'
POLICY_JSON = Path('/run/chmu-policy.json')
HOT = Path('/sys/kernel/debug/damon_hot_record')
LOG = Path('/run/workload.log')
DAMO = ['/usr/local/bin/python3' if Path('/usr/local/bin/python3').exists()
        else sys.executable, '/chmu/damo/damo']


def read(path):
    return Path(path).read_text().strip()


def write(path, value):
    Path(path).write_text(str(value))


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def scan():
    lines = LOG.read_text(errors='replace').splitlines()
    for line in reversed(lines):
        if line.startswith('SCAN t='):
            fields = dict(re.findall(r'(\w+)=(\d+)', line))
            keys = ('t', 'hot_n0', 'hot_n1', 'cold_n0', 'cold_n1')
            if all(key in fields for key in keys):
                return {key: int(fields[key]) for key in keys}
    return None


def region():
    # This harness uses the pinned single-device, one-way reference topology.
    root, endpoint = BASE / 'decoder0.0', BASE / 'decoder2.0'
    size = int(read(BASE / 'mem0/ram/size'), 0)
    name = read(root / 'create_ram_region')
    require(re.fullmatch(r'region\d+', name), 'invalid_region_name')
    write(root / 'create_ram_region', name)
    path = BASE / name
    write(path / 'interleave_granularity', read(root / 'interleave_granularity'))
    write(path / 'interleave_ways', 1)
    write(path / 'size', size)
    write(endpoint / 'mode', 'ram')
    write(endpoint / 'dpa_size', size)
    write(path / 'target0', 'decoder2.0')
    write(path / 'commit', 1)
    write('/sys/bus/cxl/drivers/cxl_region/bind', name)
    require(read(path / 'commit') == '1', 'region_not_committed')
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        for block in Path('/sys/devices/system/memory').glob('memory[0-9]*'):
            if read(block / 'state') == 'offline':
                write(block / 'state', 'online_movable')
        # Restrict to node 1's populated zone, as in the reference init.
        text = Path('/proc/zoneinfo').read_text()
        for section in re.split(r'(?=^Node \d+, zone)', text, flags=re.M):
            if not section.startswith('Node 1, zone'):
                continue
            span = re.search(r'^\s*spanned\s+(\d+)', section, re.M)
            start = re.search(r'^\s*start_pfn:\s*(\d+)', section, re.M)
            if span and start and int(span[1]):
                first = int(start[1]) * 4096
                end = first + int(span[1]) * 4096
                require(end - first == size, 'node1_range_size_mismatch')
                print(f'E2E region {name} commit=1 node1=[{first:x},{end:x})', flush=True)
                return first, end
        time.sleep(1)
    raise RuntimeError('node1_memory_timeout')


def damo_args(policy, first, end, wmin):
    event = policy['event']
    config = ((event['access_type'] << 2) | (event['epoch_scale'] << 10) |
              (event['epoch_multiplier'] << 14) | (event['downsampling'] << 27) |
              (event['hot_record'] << 35))
    config1 = event['threshold'] | (event['unit_shift'] << 32)
    require((end - first) % (1 << 28) == 0, 'unaligned_chmu_range')
    # CHMU range_base is a device DPA, not the host physical address.
    config2 = ((end - first) >> 28) << 32
    pmu_type = int(read('/sys/bus/event_source/devices/cxl_hmu_mem0.0.0/type'))
    damo_src = '/chmu/damo/src'
    if damo_src not in sys.path:
        sys.path.insert(0, damo_src)
    import _damon
    import _damon_report

    producer = _damon_report.Producer(
        state=_damon_report.producer_state_on,
        report_type=_damon_report.report_type_hw_sample,
        perf_event=_damon_report.DamonPerfEventAttr(
            type=pmu_type,
            config=config,
            config1=config1,
            config2=config2,
            sample_period=0,
            sample_phys_addr=1,
            single_instance=1,
        ),
    )
    kdamond = _damon.Kdamond(
        state='off',
        pid=None,
        contexts=[_damon.DamonCtx(
            ops='paddr',
            targets=[_damon.DamonTarget(
                pid=None,
                regions=[_damon.DamonRegion(first, end)],
            )],
            intervals=_damon.DamonIntervals(
                sample=policy['sample'],
                aggr=policy['aggr'],
                ops_update=policy['updr'],
            ),
            nr_regions=_damon.DamonNrRegionsRange(
                *policy['monitoring_nr_regions_range']
            ),
            probes=[_damon.DamonProbe(
                preps=[],
                filters=[_damon.DamonFilter(
                    filter_type='report_made',
                    matching=True,
                    allow=True,
                    filter_report_type='hw_sample',
                    filter_producer_id=0,
                )],
                weight=policy['probe_weight'],
            )],
            schemes=[_damon.Damos(
                action=policy['damos_action'],
                target_nid=policy['destination_node'],
                access_pattern=_damon.DamosAccessPattern(
                    sz_bytes=['min', 'max'],
                    nr_accesses=policy['damos_access_rate'],
                    nr_accesses_unit=_damon.unit_percent,
                    age=policy['damos_age'],
                    age_unit=_damon.unit_aggr_intervals,
                ),
                quotas=_damon.DamosQuotas(
                    sz_bytes=policy['damos_quota_space'],
                    reset_interval_ms=policy['damos_quota_interval'],
                ),
                filters=[_damon.DamosFilter(
                    filter_type='probe_hits_wsum',
                    matching=True,
                    allow=True,
                    probe_hits_wsum_range=[str(wmin), 'max'],
                )],
            )],
        )],
    )
    spec = {
        'kdamonds': [kdamond.to_kvpairs()],
        'report_producers': [producer.to_kvpairs()],
    }
    POLICY_JSON.write_text(json.dumps(spec, indent=2) + '\n')
    return DAMO + ['start', str(POLICY_JSON)]


def stop_workload(proc):
    # Wrappers exec their entry point; also terminate descendants in its session.
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=10)
    # A wrapper can exit before its children. Finish the process group
    # even when waiting for the direct child returned immediately.
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    return proc.returncode


def stop_damon():
    # damo stop ultimately writes "off" to the state file. This guest
    # owns just kdamond 0 and can avoid loading the CLI a second time.
    state = KD / 'state'
    if state.exists() and read(state) == 'on':
        subprocess.run(['/bin/sh', '-c', 'printf off >"$1"', 'stop-damon', str(state)],
                       check=True, timeout=300)
    if state.exists():
        require(read(state) == 'off', 'damon_stop_failed')
    pstate = PRODUCER / 'producer_state'
    if pstate.exists() and read(pstate) == 'on':
        subprocess.run(['/bin/sh', '-c', 'printf off >"$1"', 'stop-producer', str(pstate)],
                       check=True, timeout=60)
    if pstate.exists():
        require(read(pstate) == 'off', 'producer_stop_failed')


def main():
    args = dict(item.split('=', 1) for item in read('/proc/cmdline').split() if '=' in item)
    duration = int(args.get('e2e_dur', '60'))
    wmin = int(args.get('e2e_wmin', '3'))
    name = args.get('chmu_workload', 'hotmem')
    require(1 <= duration <= 86400 and 0 <= wmin <= 4294967295, 'invalid_runtime_parameters')
    require(name in ('hotmem', 'mlc', 'multiload', 'custom'), 'unknown_workload')
    policy = json.loads(read('/chmu/damo.json'))
    first, end = region()
    env = dict(os.environ, CHMU_NODE='1', CHMU_CXL_NODE='1', CHMU_DRAM_NODE='0',
               CHMU_DAX='', CHMU_REGION_START=str(first),
               CHMU_REGION_END=str(end), CHMU_DURATION=str(duration),
               CHMU_READY_FILE='/run/chmu-workload.ready')
    ready = Path(env['CHMU_READY_FILE'])
    ready.unlink(missing_ok=True)
    proc = None
    damo_attempted = False
    try:
        with LOG.open('w') as output:
            proc = subprocess.Popen(['/bin/sh', '/chmu/workload/run.sh'], env=env,
                                    stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
            deadline = time.monotonic() + 300
            initial = None
            while time.monotonic() < deadline:
                initial = scan() if name == 'hotmem' else None
                if initial is not None or (name != 'hotmem' and ready.is_file()):
                    break
                require(proc.poll() is None, f'workload_exited_before_readiness_rc_{proc.returncode}')
                time.sleep(1)
            else:
                raise RuntimeError('workload_readiness_timeout')
            if name == 'hotmem':
                require(initial['hot_n0'] == 0 and initial['hot_n1'] == 512,
                        'hotmem_initial_placement_mismatch')
                print('E2E baseline ' + ' '.join(f'{k}={v}' for k, v in initial.items()), flush=True)
            command = damo_args(policy, first, end, wmin)
            print('E2E damo_policy=' + json.dumps(policy, sort_keys=True), flush=True)
            print('E2E damo_command=' + json.dumps(command), flush=True)
            damo_attempted = True
            subprocess.run(command, check=True, timeout=300)
            require(read(KD / 'state') == 'on', 'damon_not_running')
            print('E2E state=on workload=' + name, flush=True)
            start = time.monotonic()
            while time.monotonic() - start < duration:
                rc = proc.poll()
                require(rc is None or (name != 'hotmem' and rc == 0), f'workload_failed_rc_{rc}')
                time.sleep(min(10, max(0, duration - (time.monotonic() - start))))
                write(KD / 'state', 'update_schemes_stats')
                print(f'E2E t={int(time.monotonic() - start)} applied={read(SCHEME / "stats/nr_applied")} '
                      f'sz_applied={read(SCHEME / "stats/sz_applied")} parsed={read(HOT / "parsed")} '
                      f'untranslated={read(HOT / "untranslated")}', flush=True)
            result = dict(parsed=int(read(HOT / 'parsed')), untranslated=int(read(HOT / 'untranslated')),
                          applied=int(read(SCHEME / 'stats/nr_applied')),
                          sz_applied=int(read(SCHEME / 'stats/sz_applied')))
            mode, status = 'custom', 'observe'
            if name == 'hotmem':
                final = scan()
                require(final is not None and final['t'] > initial['t'], 'hotmem_no_fresh_scan')
                result.update({key: value for key, value in final.items() if key != 't'})
                if wmin == 3:
                    mode, status = 'positive', 'pass'
                    require(result['parsed'] > 0 and result['sz_applied'] > 0 and
                            result['hot_n0'] == 512 and result['hot_n1'] == 0,
                            'hotmem_promotion_check_failed')
                elif wmin == 1000:
                    mode, status = 'negative', 'pass'
                    require(result['parsed'] > 0 and result['sz_applied'] == 0 and result['applied'] == 0 and
                            result['hot_n0'] == 0 and result['hot_n1'] == 512,
                            'hotmem_negative_control_failed')
            # Stop monitoring before freeing workload memory or reporting success.
            stop_damon()
            damo_attempted = False
            rc = proc.poll()
            require(rc is None or (name != 'hotmem' and rc == 0), f'workload_failed_rc_{rc}')
            result['workload_exit'] = stop_workload(proc)
            proc = None
    finally:
        if damo_attempted:
            try:
                stop_damon()
            except Exception as error:
                print('CHMU_FAILURE cleanup_damo=' + repr(error), flush=True)
        if proc is not None:
            stop_workload(proc)
        if LOG.exists():
            print('E2E WORKLOAD LOG BEGIN', flush=True)
            print(LOG.read_text(errors='replace'), flush=True)
            print('E2E WORKLOAD LOG END', flush=True)
    print('CHMU_RESULT ' + f'status={status} workload={name} mode={mode} ' +
          ' '.join(f'{key}={value}' for key, value in result.items()), flush=True)
    print('E2E-GUEST-DONE', flush=True)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print('CHMU_FAILURE reason=' + repr(error), flush=True)
        sys.exit(1)
