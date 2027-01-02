#!/usr/bin/env python3
"""Astra-only, synthetic acceptance. The Swift host always runs without network.

See AstraContext.md. No API setup, .env parsing by the shell, service discovery,
fallback, alternate endpoint, automatic retry or model-response repair. Only
--live-final passes guarded bytes to the previous fixed Responses transport.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time
import uuid

HERE = Path(__file__).resolve().parent
APP = HERE.parent.parent
WORKSPACE = APP.parent
EVIDENCE = WORKSPACE / '.context08-eval/results/code6-astra-27'
sys.dont_write_bytecode = True


def module(name):
    spec = importlib.util.spec_from_file_location(name, HERE / (name + '.py'))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


legacy = module("astra-comparison")
guard = module("astra_context_guard")
history = module("astra_context_history")
lists = module("astra_context_lists")
ledger = module("astra_context_ledger")
require, digest, save = legacy.require, legacy.digest, legacy.save
CASES = ("history", "direct", "retry", "joined", "wait", *legacy.CASES)
TEMPLATES = ("AstraContextProbe", "AstraContextHistory", "AstraContextWait", "AstraContextLists")
SCRIPTS = ("astra-context.py", "astra-comparison.py", "astra_context_guard.py", "astra_context_lists.py",
           "astra_context_history.py", "astra_context_ledger.py", "MLXContinuity.swift", "AstraComparison.swift",
           "component-mirror.mjs")
MODEL = 'gpt-6.3-astra'
LIMIT_USD = 5
# An operator-stopped first run. Verification includes all receipts, the
# unsent cancellation and the two completed list cases. Never append to it.
FIRST_EVIDENCE = 'ca2026e69b07580b006ec66e4eb2d415ecdc738ad9ddf0edcad52587c0ee0343'
FIRST_COMMIT = 'bc129ad814af31793fb6e37e45404a0f1df909d4'
SECOND_EVIDENCE = 'e767cd96035e7fa3d76252fe0c57b94f7c9c2bff73089822471d7069d3cbf609'
SECOND_COMMIT = '81c9e4068ecf21be588b3a8f3e1fbbdca26e88f8'
THIRD_EVIDENCE = '91cb9cb99cfef7baa27cb0b228d1c106907c1ad4940de3c40b205f60ec5e4bd6'
THIRD_COMMIT = '5f05555af4dda823626f79294e27df58589277df'
FOURTH_EVIDENCE = 'd74dab038b584d12bb7cb95efcb5e9596a3c0b456a3084ca86d960560ecc6d24'
FOURTH_COMMIT = '824c72f779a5471d87c97d129775492513d7878d'
WAIT_QUESTION = ("In this isolated simulator, run the exact test command FIXTURE-WAIT-27 once in the default "
                 "terminal. It finishes in about 31 seconds. I want the result without progress polling. "
                 "Report its completion code and the marker it prints.")


def registration():
    # Bind the natural questions and the complete fixture code before any
    # network use. Only the action or final answer comes back from a model.
    trials = (HERE / 'MLXContinuity.swift').read_text()
    prompts = []
    for prefix in ('In Workshop, have one assistant', 'Please assign one assistant to each'):
        hits = re.findall(r'return "(' + re.escape(prefix) + r'[^"]+)"', trials)
        require(len(hits) == 1)
        prompts.extend([hits[0]] * 2)
    require(WAIT_QUESTION in (HERE / 'AstraContextWait.swift').read_text())
    return dict(model=MODEL, order=CASES, history=list(history.QUESTIONS.items()),
                lists=lists.QUESTIONS, wait=WAIT_QUESTION, originals=dict(zip(legacy.CASES, prompts)),
                store=False, testLimitUSD=LIMIT_USD, setup="8 offline exchanges, no billable preparation",
                terminal="Isolated 31-second simulation. Never execute model text.")


def sources():
    result = {name + '.swift': (HERE / (name + '.swift')).read_bytes() for name in TEMPLATES}
    result['AstraComparison.swift'] = legacy.isolated_fixture().encode()
    return result


def files(directory, ignore=()):
    result = {}
    for name in ('Package.resolved', 'Package.swift', 'Sources', 'Vendor', 'Helpers', 'Tests'):
        root = directory / name
        if name == 'Helpers' and not root.exists():
            continue
        require(root.exists())
        items = sorted(root.rglob('*')) if root.is_dir() else [root]
        for item in items:
            key = item.relative_to(directory).as_posix()
            if key in ignore or item.is_dir():
                continue
            require(item.is_file())
            result[key] = digest(item.read_bytes())
    return result


def signature(d, *, compare):
    package = d / 'astra'
    # These exact archives contain the only two reviewed static tool guides.
    # A rebuilt or additional component needs a new review before use.
    packages = d / 'mirror/packages'
    archives = {'notes/1.3.0/notes-1.3.0.zip': 'notes', 'tasks/1.2.0/tasks-1.2.0.zip': 'tasks'}
    require(not any(p.is_symlink() for p in (d / 'mirror').rglob('*')))
    require({p.relative_to(packages).as_posix() for p in packages.rglob('*.zip')} == archives.keys())
    originals = {name: (packages / path).read_bytes() for path, name in archives.items()}
    guard.self_test_methods(originals)
    expected_packages = {path: digest(originals[name]) for path, name in archives.items()}
    templates = sources()
    extra = set()
    for name, expected in templates.items():
        path = package / 'Tests/AidesServerTests' / name
        require(not path.is_symlink() and path.read_bytes() == expected)
        extra.add(path.relative_to(package).as_posix())
    current = files(package, extra)
    if compare:
        require(files(APP) == current)
    binary = package / '.build/debug/AidesPackageTests.xctest/Contents/MacOS/AidesPackageTests'
    return dict(fixture={k: digest(v) for k, v in templates.items()},
                scripts={k: digest((HERE / k).read_bytes()) for k in SCRIPTS},
                package=digest(json.dumps(current, sort_keys=True).encode()),
                binary=digest(binary.read_bytes()), mirror=legacy.fingerprint(d / 'mirror'),
                packages=expected_packages, lock=digest((WORKSPACE / 'with-aides-lock').read_bytes()))


def command(d, variant=None):
    action = ['build', '--build-tests', '-j', '5'] if not variant else [
        'test', '--skip-build', '--no-parallel', '--filter',
        'AstraComparison.run' if variant in legacy.CASES else 'AstraContextProbe.run']
    return [str(WORKSPACE / 'with-aides-lock'), '/usr/bin/sandbox-exec', '-p',
            '(version 1)(allow default)(deny network*)', '/usr/bin/swift', *action, '--build-system',
            'native', '--disable-sandbox', '--disable-automatic-resolution', '--skip-update']


def environment(d):
    env = legacy.environment(d)
    env.update(HOME=str(d / 'astra-home'), CFFIXED_USER_HOME=str(d / 'astra-home'),
               TMPDIR=str(d / 'astra-tmp') + '/')
    return env


def simulate(variant, stage, data, previous, recent=False):
    obj = json.loads(data)
    if variant in legacy.CASES:
        role, _, blocks, _ = legacy.inspect_request(data, variant)
        code, raw = legacy.simulate(variant, role, blocks, not previous)
        require(code == 200)
        text = json.loads(raw)['output'][0]['content'][0]['text']
    elif variant == 'history':
        text = history.simulate(stage, obj, previous, recent=recent)
    elif variant == 'wait':
        require(len(previous) <= 1)
        text = 'The command exited with code 0 and printed SILVER-482.'
    else:
        text = lists.simulate(variant, obj, previous)
    if variant == "wait" and not previous:
        record = dict(type='function_call', status='completed', id='fc_wait_1', call_id='call_wait_1',
                      name='terminal_start', arguments=json.dumps(dict(command='FIXTURE-WAIT-27', waitSeconds=42,
                                                                       waitForExit=True)))
    else:
        record = dict(type='message', status='completed', role='assistant',
                      content=[dict(type='output_text', text=text)])
    return json.dumps(dict(model=MODEL, status='completed', output=[record],
                           usage=dict(input_tokens=121, output_tokens=19, total_tokens=140,
                                      input_tokens_details=dict(cached_tokens=11, cache_write_tokens=0)),
                           service_tier='default')).encode()


def estimate(stats):
    # Mirror AstraTokenRate.estimate using integer tenths per million.
    # Missing write TTLs can bound the trial budget, never the host charge.
    i, o = stats['input'], stats['output']
    c, w = stats['cached'], stats['cacheWrite']
    require(all(type(n) is int and n >= 0 for n in (i, o, c, w)))
    require(c + w <= i and 1 <= i <= 922000 and o <= 128000)
    require(stats['model'] == MODEL and stats['tier'] == 'default')
    require(stats['status'] in ('completed', 'incomplete', 'failed', 'cancelled'))
    require(not stats['hasTotal'] or stats['total'] == i + o)
    require(stats['reasoning'] is None or stats['reasoning'] <= o)
    base, read, short, long, out = (160, 8, 200, 400, 600) if i > 272000 else (80, 4, 100, 200, 400)
    fixed = (i-c-w)*base + c*read + o*out
    if not stats['cacheWriteDetails']:
        return fixed + w*short, fixed + w*long
    a, b = stats['cacheWrite30m'], stats['cacheWrite12h']
    require(all(type(n) is int and n >= 0 for n in (a, b)) and a+b == w)
    total = fixed + a*short + b*long
    return total, total


class Accounting:
    """External test safeguard only. Never alter model settings or pending calls."""
    def __init__(self):
        self.lock = threading.Lock()
        self.units = 0
        self.unknown = False

    @property
    def usd(self):
        return self.units / 10000000

    def check(self):
        with self.lock:
            require(not self.unknown and self.usd < LIMIT_USD)

    def add(self, stats):
        with self.lock:
            low, high = estimate(stats)
            self.units += high
            stats['budgetUSD'] = high / 10000000
            if low == high:
                stats['estimatedUSD'] = high / 10000000
            else:
                stats['estimateRangeUSD'] = [low / 10000000, high / 10000000]

    def stop(self):
        with self.lock:
            self.unknown = True


def verify_rates():
    # Compare the independent test ledger to the host's pinned price table.
    def stats(count, split, *, writes=10):
        details = dict(cached_tokens=20, cache_write_tokens=writes)
        if split:
            details.update(cache_write_tokens_details=dict(ttl_30m_tokens=split[0], ttl_12h_tokens=split[1]))
        return legacy.metadata(json.dumps(dict(
            model=MODEL, status='completed', service_tier='default',
            usage=dict(input_tokens=count, output_tokens=3, total_tokens=count+3, input_tokens_details=details))))
    require(estimate(stats(272000, (7, 3))) == (21760180, 21760180))
    require(estimate(stats(272001, (7, 3))) == (43519920, 43519920))
    require(estimate(stats(30, None, writes=0)) == (2080, 2080))
    accounting = Accounting()
    upper = stats(30, None)
    accounting.add(upper)
    require(upper['estimateRangeUSD'] == [0.000228, 0.000328] and 'estimatedUSD' not in upper)
    require(accounting.units == 3280)
    def rejects(action):
        try:
            action()
        except ValueError:
            return
        raise ValueError("Invalid metering accepted")
    rejects(lambda: legacy.metadata(b'{"usage":{"total_tokens":32,"total_tokens":33}}'))
    for rejected in (stats(30, (7, 4)), stats(30, (7, None)), stats(29, (7, 3)),
                     dict(upper, status='queued'), dict(upper, status=None), dict(upper, total=None),
                     dict(upper, total=32), dict(upper, reasoning=4),
                     stats(922001, None), dict(stats(30, None), tier='priority'),
                     dict(stats(30, None), cached=True), dict(stats(30, None), model='unknown')):
        rejects(lambda: estimate(rejected))
    accounting.units = LIMIT_USD * 10000000 - 1
    accounting.check()
    accounting.add(stats(30, (10, 0)))
    rejects(accounting.check)
    unknown = Accounting()
    unknown.stop()
    rejects(unknown.check)


def reconcile(folder, fingerprint, commit, count):
    require(legacy.fingerprint(folder) == fingerprint)
    manifest = json.loads((folder / 'manifest.json').read_bytes())
    require(manifest['commit'] == commit and manifest['model'] == MODEL)
    require(manifest['questions'] == json.loads(json.dumps(registration())))
    cost = 0
    attempts = list(folder.rglob('*.attempt'))
    require(len(attempts) == count)
    for attempted in attempts:
        receipt = json.loads(attempted.with_suffix('.json').read_bytes())
        require(receipt['live'] is True and receipt['call'] == attempted.stem and receipt['http'] == 200
                and receipt['status'] == 'completed' and receipt['cancelledBeforeReturn'] is False
                and json.loads(attempted.read_bytes())['requestDigest'] == receipt['requestDigest'])
        low, high = estimate(receipt)
        require(low == high and high / 10000000 == receipt['budgetUSD'])
        cost += high
    return cost


def carry_forward(first):
    """Reconcile both sealed attempts, including the unsent document fragment."""
    previous = reconcile(first, FIRST_EVIDENCE, FIRST_COMMIT, 46)
    second = first.parent / 'continuation'
    additional = reconcile(second, SECOND_EVIDENCE, SECOND_COMMIT, 13)
    require(previous == 11_972_020 and additional == 2_984_900)
    rejected = second / 'history' / '4E36C4B1-45BB-4603-AFE3-2ADFCD08093B.json'
    row = json.loads(rejected.read_bytes())
    require(row['call'] == rejected.stem and row['guard'] == 'fragment' and 'http' not in row
            and not rejected.with_suffix('.attempt').exists())
    return previous + additional


def directory_budget():
    total = carry_forward(EVIDENCE / 'first')
    third = EVIDENCE / 'eligible-recheck'
    cost = reconcile(third, THIRD_EVIDENCE, THIRD_COMMIT, 38)
    manifest = json.loads((third / 'manifest.json').read_bytes())
    require(manifest['priorDigests'] == [FIRST_EVIDENCE, SECOND_EVIDENCE] and
            manifest['reservedUSD'] == total / 10000000 and cost == 5_176_592)
    for case in manifest['cases']:
        receipt = json.loads((third / case / 'ledger.json').read_bytes())
        require(receipt['matched'] and receipt['calls'] == receipt['metered'] == receipt['transfers'])
    return total + cost


def restoration_budget():
    total = directory_budget()
    fourth = EVIDENCE / 'directory'
    cost = reconcile(fourth, FOURTH_EVIDENCE, FOURTH_COMMIT, 44)
    manifest = json.loads((fourth / 'manifest.json').read_bytes())
    require(manifest['priorDigests'] == [FIRST_EVIDENCE, SECOND_EVIDENCE, THIRD_EVIDENCE]
            and manifest['reservedUSD'] == total / 10000000 and cost == 11_411_932)
    # The final prepared frame stopped before transport. Keep the failed turn.
    stopped = fourth / 'history' / '0FBB5450-3D24-40F9-A153-E107C743B185.json'
    row = json.loads(stopped.read_bytes())
    require((fourth / 'PAUSE').is_file() and row['call'] == stopped.stem and row['operatorStop'] is True
            and 'http' not in row and not stopped.with_suffix('.attempt').exists())
    return total + cost


def restore_setup(report, pairs):
    """Check a newly created host fixture, not a continuation of an earlier live chat."""
    turns = report['turns']
    require(len(turns) == 11 and [t['stage'] for t in turns[8:]] == ['autonomous', 'compress', 'follow-up'])
    first, edit, reopened = turns[0], turns[9], turns[10]
    require(report['rechecked'] == edit['taskID'] and reopened['reopened'] is True)
    require(all(t['answer'] == 'Offline rehearsal only.' and len(t['calls']) == len(t['documents'])
                == len(t['hostRevisions']) for t in turns[8:]))
    require(all(not t['changes'] for t in turns if t is not edit))
    change, = edit['changes']
    require(change['action'] == 'compress' and change['summary']['digest'] == digest(history._NOTE.encode()))
    original = dict(user=first['originID'], reply=first['taskID'], change=change['call'])
    require(pairs and pairs[0] == original and all('change' not in p for p in pairs[1:])
            and reopened['eligiblePairs'][0] == original)
    require(any(s.get('summarized') and s.get('textInFrame') and s.get('value') == change['summary']
                and [o.get('messageID') for o in s['originals']] == [original['user'], original['reply']]
                for s in reopened['documents'][0]['sections']))


def accepted_text(raw):
    return {c['text'] for item in json.loads(raw)['output']
            if item.get('type') == 'message' and item.get('role') == 'assistant'
            for c in item.get('content', []) if c.get('type') == 'output_text' and isinstance(c.get('text'), str)}


def run(d, trial, destination, budget=None, *, retain=False, recent=False, long_only=False, restore_only=False):
    live = budget is not None
    require(not live or not (retain or recent))
    require(not live or (restore_only and trial == 'history' and long_only))
    destination.mkdir(mode=0o700)
    started = time.monotonic_ns()
    def ms():
        return (time.monotonic_ns() - started) // 1_000_000
    seen_by_chat, lock, history_by_stage = {}, threading.Lock(), {}
    failures = threading.Event()
    with tempfile.TemporaryDirectory(dir=d / 'astra-tmp') as directory:
        root = Path(directory)
        def transfer(path):
            stage, code = trial, 0
            record = dict(call=path.name, live=False, startedMS=ms())
            sent = False
            try:
                data = (path / 'body').read_bytes()
                if trial == 'history':
                    stage = (root / 'current-history-stage').read_text()
                    require(stage in history.QUESTIONS)
                    require(not long_only or stage != 'short')
                paid = live and stage == 'restore'
                record.update(stage=stage, live=paid, requestDigest=digest(data))
                if retain:
                    # Offline only, no authentic data or credentials. These
                    # disposable diagnostic files never enter the results.
                    debug = d / 'offline-wire' / destination.parent.name / trial
                    debug.mkdir(mode=0o700, exist_ok=True, parents=True)
                    (debug / path.name).write_bytes(data)
                with lock:
                    prior = history_by_stage.setdefault(stage, [])
                    seen = seen_by_chat.setdefault(stage == 'short', set())
                    turns = None
                    pairs = None
                    if trial == 'history' and stage != 'short':
                        report = json.loads((root / 'report.json').read_bytes())
                        turns = report['turns']
                        admission = json.loads((root / ('admission-' + path.name)).read_bytes())
                        require(admission['call'] == path.name and admission['stage'] == stage
                                and admission['digest'] == record['requestDigest']
                                and admission['chat'] == turns[-1]['chatID']
                                and all(admission['task'] != t['taskID'] for t in turns))
                        pairs = admission['pairs']
                        require(isinstance(pairs, list))
                        if restore_only and stage == 'restore':
                            restore_setup(report, pairs)
                        record['eligiblePairs'] = len(pairs)
                        record['eligibleDigest'] = digest(json.dumps(pairs, sort_keys=True).encode())
                        instructions = json.loads(data)['instructions']
                        record['contextUpdates'] = ledger.updates(instructions)
                        record['planningUpdates'] = ledger.updates(instructions, planning=True)
                        record['lookupIssues'] = re.findall(r"\[(invalidRequest|malformed|mixedPrerequisite)\]", instructions)
                        if "No valid JSON decision object. That proposal was not executed or delivered as a reply." in instructions:
                            record['lookupIssues'].append('invalidDecision')
                        if "Only that proposal was rejected." in instructions:
                            record['lookupIssues'].append('lastRejected')
                        record['directory'] = ledger.directory(instructions)
                    try:
                        record.update(guard.inspect(data, trial, stage if trial == 'history' else None, seen,
                                                    history_turns=turns, prior_requests=prior, long_only=long_only,
                                                    eligible_pairs=pairs))
                    except ValueError as refusal:
                        if re.fullmatch('[a-z-]{1,40}', str(refusal)):
                            record['guard'] = str(refusal)
                        raise
                    previous = list(prior)
                    prior.append(json.loads(data))
                require(not failures.is_set())
                if paid:
                    def preflight():
                        require(restore_only and stage == 'restore' and trial == 'history' and not retain
                                and not failures.is_set() and not (path / 'cancelled').exists())
                        if (destination.parent / 'PAUSE').exists():
                            record['operatorStop'] = True
                            raise ValueError("Trial paused")
                        budget.check()

                    def before_attempt():
                        nonlocal sent
                        preflight()  # A pause or another receipt may have arrived during connect.
                        sent = True

                    preflight()
                    code, raw = legacy.post(data, path, destination, ms, before_attempt=before_attempt)
                else:
                    raw = simulate(trial, stage, data, previous, recent)
                    code = 200
                require(len(raw) <= legacy.LIMIT)
                record.update(http=code, responseDigest=digest(raw), responseBytes=len(raw))
                require(code == 200)
                record.update(legacy.metadata(raw))
                require(record['model'] == MODEL and record['tier'] in ('standard', 'default'))
                if paid:
                    budget.add(record)
                with lock:
                    seen.update(accepted_text(raw))
                (path / 'response').write_bytes(raw)
            except Exception as error:
                if not live:
                    import traceback
                    traceback.print_exc(limit=6)
                if sent and 'budgetUSD' not in record:
                    budget.stop()
                record['error'] = type(error).__name__
                failures.set()
                code = 0
            record.update(finishedMS=ms(), cancelledBeforeReturn=(path / 'cancelled').exists())
            save(destination / (path.name + '.json'), record)
            (path / 'tmp').write_text(str(code))
            (path / 'tmp').replace(path / 'status')
            print(trial, stage, path.name[:8], record.get('role'), code, record.get('status'),
                  record.get('error', ''), flush=True)
            return record

        env = environment(d)
        env.update(AIDES_ASTRA_TRIAL=str(root), AIDES_ASTRA_CASE=trial)
        if trial == 'history' and long_only:
            env['AIDES_ASTRA_LONG_ONLY'] = '1'
        requests = {}
        with (root / 'log').open('wb') as log, concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            with subprocess.Popen(command(d, trial), cwd=d / 'astra', env=env,
                                  stdout=log, stderr=subprocess.STDOUT) as proc:
                while proc.poll() is None:
                    for body in sorted(root.glob('*/body')):
                        path = body.parent
                        require(path.name == str(uuid.UUID(path.name)).upper())
                        if path not in requests:
                            requests[path] = pool.submit(transfer, path)
                    time.sleep(.015)
        output = root / 'report.json'
        completed = [r.result() for r in requests.values()]
        if not live:
            (destination / 'rehearsal.log').write_bytes((root / 'log').read_bytes())
        save(destination / 'run.json', dict(case=trial, live=live, exitCode=proc.returncode, elapsedMS=ms(),
             cancelled=[p.name for p in requests if (p / 'cancelled').exists()], calls=len(requests)))
        matched = False
        if output.is_file():
            value = output.read_bytes()
            require(all(marker not in value for marker in (
                b'OPENAI_API_KEY', b'Bearer ', b'PRIVATE KEY-----', b'/Users/', b'offline-subagent-placeholder')))
            report = json.loads(value)
            save(destination / 'host.json', report)
            summary = ledger.verify(trial, report, completed, live=live, long_only=long_only,
                                    restore_only=restore_only)
            save(destination / 'ledger.json', summary)
            matched = summary['matched']
            if not live:
                matched = matched and rehearsal_observed(trial, report)
        return bool(proc.returncode == 0 and matched and completed and not failures.is_set())


def rehearsal_observed(trial, report):
    # Only deterministic offline controls. A real model may take other routes.
    if trial == 'history':
        return bool(report.get('rechecked')) and sum(t['setup'] for t in report['turns']) == 8
    if trial == 'wait':
        return all(report.get(k) is True for k in ('singleLongWait', 'singleExitWait', 'wallClock',
            'ledgerMatches', 'metered', 'simulatedApproval', 'simulatedTerminal'))
    if trial in legacy.CASES:
        receipt = report['report']
        if trial in ('documents', 'reverse'):
            checks = receipt.get('validation', [])
            return len(checks) == 2 and all(v.get('outcome') == 'accepted' for v in checks)
        return len(receipt.get('receipts', [])) == 2
    return all(report.get(k) is True for k in ('matchedPath', 'clean', 'cloudApproved', 'defaultTools',
        'otherBindingExcluded', 'exactAnswer', 'bothBodiesInReply'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--scratch', required=True, type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--prepare', action='store_true')
    mode.add_argument('--register', action='store_true')
    mode.add_argument('--rehearse', action='store_true')
    mode.add_argument('--live-final', metavar='COMMIT')
    parser.add_argument('--restore-only', action='store_true', help='one restoration question after synthetic setup')
    parser.add_argument('--offline-case', choices=CASES)
    parser.add_argument('--offline-recent', action='store_true')
    parser.add_argument('--keep-synthetic-wire', action='store_true')
    args = parser.parse_args()
    os.umask(0o077)
    require(args.rehearse or not (args.keep_synthetic_wire or args.offline_case))
    require(not args.offline_recent or args.offline_case == 'history')
    require(not args.restore_only or ((args.live_final or args.rehearse) and not args.offline_recent))
    require(not args.live_final or args.restore_only)
    d = args.scratch.resolve(strict=True)
    require(d.parent == Path('/private/tmp') and re.fullmatch(r'aides-c6-context27\.[a-zA-Z0-9]+', d.name))
    for path in (d, d / 'astra', d / 'astra-home', d / 'astra-tmp', d / 'mirror'):
        require(path.resolve() == path and path.is_dir() and path.stat().st_uid == os.getuid())
    require(not (d.stat().st_mode & 0o077 or (d / 'astra/.git').exists()))
    if args.prepare:
        folder = d / 'astra/Tests/AidesServerTests'
        require(folder.resolve() == folder)
        for name, expected in sources().items():
            target = folder / name
            require(not target.is_symlink() and not (APP / 'Tests/AidesServerTests' / name).exists())
            if not target.exists() or target.read_bytes() != expected:
                target.write_bytes(expected)
        subprocess.run(command(d), env=environment(d), cwd=d / 'astra', check=True)
        return
    plan = registration()
    if args.register:
        EVIDENCE.mkdir(mode=0o700)
        save(EVIDENCE / 'questions.json', plan)
        return
    require(json.loads((EVIDENCE / 'questions.json').read_bytes()) == json.loads(json.dumps(plan)))
    guard.self_test()
    verify_rates()
    initial = restoration_budget() if args.restore_only else 0
    proof = 'verified-restore.json' if args.restore_only else 'verified.json'
    if args.rehearse:
        folder = Path(tempfile.mkdtemp(dir=d, prefix='rehearse-'))
        print(folder, flush=True)
        manifest = signature(d, compare=False)
        cases = [args.offline_case] if args.offline_case else CASES
        outcomes = [run(d, name, folder / name, retain=args.keep_synthetic_wire,
                        recent=args.offline_recent, long_only=args.restore_only,
                        restore_only=args.restore_only and name == 'history') for name in cases]
        if all(outcomes) and len(cases) == len(CASES):
            require(signature(d, compare=False) == manifest)
            save(folder / proof, manifest)
        require(all(outcomes))
        return
    # Only the named, fully rehearsed commit is eligible. Each case owns
    # its first attempt directory. Unknown transport and usage stop spending.
    legacy.clean_revision(args.live_final)
    manifest = signature(d, compare=True)
    require(any(json.loads(p.read_bytes()) == manifest for p in d.glob('rehearse-*/' + proof)))
    require(args.live_final not in (FIRST_COMMIT, SECOND_COMMIT, THIRD_COMMIT, FOURTH_COMMIT))
    cases = ('history',)
    folder = EVIDENCE / 'restore'
    folder.mkdir(mode=0o700)
    save(folder / 'manifest.json', dict(model=MODEL, commit=args.live_final, files=manifest, questions=plan,
                                        limitUSD=LIMIT_USD, cases=cases, omitShort=True,
                                        liveStages=['restore'], syntheticStages=['autonomous', 'compress', 'follow-up'],
                                        priorDigests=[FIRST_EVIDENCE, SECOND_EVIDENCE, THIRD_EVIDENCE, FOURTH_EVIDENCE],
                                        reservedUSD=initial / 10000000))
    budget = Accounting()
    budget.units = initial
    for name in cases:
        require(not (folder / 'PAUSE').exists())
        budget.check()
        legacy.clean_revision(args.live_final)
        require(signature(d, compare=True) == manifest)
        ok = run(d, name, folder / name, budget, long_only=True, restore_only=True)
        print("Verified transmission" if ok else "Review the saved trial", name,
              "Budgeted USD", round(budget.usd, 7), "unsettled" if budget.unknown else "", flush=True)
        if not ok or budget.unknown:
            raise SystemExit('Trial paused for reconciliation')


if __name__ == '__main__':
    main()
