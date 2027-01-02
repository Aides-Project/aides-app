#!/usr/bin/env python3
"""Paired-host Responses comparison. Default runs use no network and no key.

Pass a disposable --scratch containing aides-app, build and mirror. The caller
must use the workspace lock and an isolated copy of the committed test suite.
Only the parent can contact the fixed Responses endpoint, only in live mode.
"""
import argparse
import concurrent.futures
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
APP = HERE.parent.parent
WORKSPACE = APP.parent
MODEL = 'gpt-6.3-astra'
CASES = ('ordinary', 'values', 'documents', 'reverse')
LIMIT = 2 * 1024 * 1024


def require(ok):
    if not ok:
        raise ValueError("Unexpected comparison boundary")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def isolated_fixture():
    """Share test code, never transform Sources or captured model output.

    Use only named fixture sections. Stop on a missing or ambiguous anchor.
    Provider-specific substitutions apply to diagnostics (use the nonlocal
    grammar), eligibility and the synthetic response receiver.
    """
    template = (HERE / 'AstraComparison.swift').read_text()
    fixture = (HERE / 'MLXContinuity.swift').read_text()

    def part(start, stop):
        require(fixture.count(start) == fixture.count(stop) == 1)
        i = fixture.index(start)
        j = fixture.index(stop)
        require(j > i)
        return fixture[i:j]

    def once(source, old, new):
        require(source.count(old) == 1)
        return source.replace(old, new)

    audit = (part('    enum Trial:', '    struct Options:') +
             part('    private struct Offline:', '    private static func directReply(') +
             part('    private static func reads(', '    private static func compareDecoding(') +
             part('    static func installChangedLists(', '    @Test func run()'))
    audit = once(audit, 'OfflineMLXContinuityProbe.reads', 'AstraComparison.reads')
    audit = once(audit, 'let window: Int\n', 'let window: Int?\n')
    require(audit.count('local: true') == 3)
    audit = audit.replace('local: true', 'local: false')
    # Only the explicitly offered whole-set action crosses providers. Never
    # tell the observer that the local subset or map grammar was authorized.
    audit = once(audit, 'checkEach: eachOffered)', 'checkEach: false, apiCheckEach: eachOffered)')
    audit = once(audit, 'ModelGateway.$observeLocal', 'ModelGateway.$observeAPI')
    audit = once(audit, 'let outputLimit: Int\n', 'let outputLimit: Int?\n')
    audit = once(audit, '_ maxTokens: Int,', '_ maxTokens: Int?,')
    start = audit.index('try await MLXRuntime.$observePrefill')
    end = audit.index('\n                                }', audit.index('try await run()', start))
    audit = audit[:start] + 'try await run()' + audit[end + len('\n                                }'):]
    audit = once(audit, 'let binding = ComponentBinding(', 'var binding = ComponentBinding(')
    audit = once(audit, 'try state.bind(binding)', 'binding.eligible = true\n            try state.bind(binding)')
    audit = once(audit, 'f.install(.tasks), f.install(.notes)',
                 'f.install(.tasks, eligibleForSubscription: true), f.install(.notes, eligibleForSubscription: true)')
    monitor = part('            let audit = Capture()', '            let status = try await MLXCompetitionEvent.')
    verify = part('            for check in captured.validation', '            return Report(trial: trial, peer: options.peer')
    verify = once(verify, ' &&\n                    (entry.networkBytes ?? 0) == 0', '')
    for label, fragment in (('AUDIT', audit), ('MONITOR', monitor), ('VERIFY', verify)):
        template = once(template, '// INCLUDE ' + label, '\n' + fragment)
    return template


def inspect_request(body, case):
    obj = json.loads(body)
    require(set(obj) - {'max_output_tokens'} == {'model', 'store', 'input', 'instructions'})
    require(obj['model'] == MODEL and obj['store'] is False and len(obj['input']) == 1)
    if 'max_output_tokens' in obj:
        require(type(obj['max_output_tokens']) is int and 16 <= obj['max_output_tokens'] <= 131072)
    message, rules = obj['input'][0], obj['instructions']
    require(set(message) == {'role', 'content'} and message['role'] == 'user')
    content = message['content']
    if isinstance(content, str):
        texts = [content]
    else:
        require(all(set(p) == {'type', 'text'} and p['type'] == 'input_text' for p in content))
        texts = [p['text'] for p in content]
    text = '\n'.join(texts)
    require(not any(t in text + rules for t in ('Oak77', '/Users/', 'offline-subagent-placeholder',
                                                 'OPENAI_API_KEY', 'Bearer ', '-----BEGIN PRIVATE KEY')))
    team = case in ('documents', 'reverse')
    prefix = 'Please assign one assistant to each' if team else 'In Workshop, have one assistant'
    role = ('worker' if 'Read-only subagent' in rules else
            'coordinator' if 'Subagent coordinator' in rules else
            'lookup' if '{"action":"answer"}' in rules or '"spawn"' in rules else 'reply')
    require(role in ('lookup', 'reply') or team)
    require(prefix in text or prefix in rules or (team and role in ('coordinator', 'worker')))
    header = 'Context data (use only for its stated purpose):\n'
    blocks = [json.loads(t[len(header):]) for t in texts if t.startswith(header)]
    originals = [n for n, marker in enumerate(('Birch31', 'Juniper59'), 1) if marker in text]
    if role == 'worker':
        require(len(originals) == 1)
    return role, obj.get('max_output_tokens'), blocks, originals


def simulate(case, role, blocks, first, control=None):
    """Offline wiring control. This branch is unreachable on a live run."""
    if role == 'worker':
        quote, = [b['text'] for b in blocks if b['kind'] == 'reference']
        answer = {'report': quote, 'quotes': [quote]}
    elif role == 'coordinator':
        answer = {'action': 'wait'}
    elif role == 'lookup' and first and case in ('documents', 'reverse'):
        if control is None:
            answer = {'action': 'check_each_document'}
        else:
            # Exercise the legacy custom array independently on this build.
            # A goal copying a sibling's code must still fail before dispatch.
            require(control in ('custom', 'withheld') and case == 'documents')
            jobs = [{'source': key, 'goal': 'Check the original and cite the relevant facts'}
                    for key in ('D1', 'D2')]
            if control == 'withheld':
                jobs[0]['goal'] = 'Check against Juniper59'
            answer = {'spawn': jobs}
    elif role == 'lookup' and first:
        offers = [o for block in blocks for o in block.get('offers', []) if o['op'] == 'read_operation']
        requests = []
        for label, title, column in (('Tasks', 'Cedar', 'status'), ('Notes', 'Lake', 'body')):
            handle, = [o['handle'] for o in offers if label in o['name']]
            requests.append({'op': 'read_operation', 'handle': handle,
                             'input': {'filter': {'title': title}, 'limit': 1}, 'column': column})
        answer = {'requests': requests}
    elif role == 'lookup':
        answer = {'action': 'answer'}
    else:
        answer = None
    text = json.dumps(answer) if answer else 'Offline wiring test.'
    return 200, json.dumps({'status': 'completed', 'output': [
        {'type': 'message', 'role': 'assistant', 'content': [{'type': 'output_text', 'text': text}]}
    ]}).encode()


def metadata(raw):
    def unique(pairs):
        fields = dict(pairs)
        require(len(fields) == len(pairs))
        return fields
    value = json.loads(raw, object_pairs_hook=unique)
    usage = value.get('usage') or {}
    model = value.get('model')
    reason = (value.get('incomplete_details') or {}).get('reason')
    status = value.get('status')
    tier = value.get('service_tier')
    def number(data, name):
        n = data.get(name) if isinstance(data, dict) else None
        return n if type(n) is int and n >= 0 else None
    details = usage.get('input_tokens_details')
    writes = details.get('cache_write_tokens_details') if isinstance(details, dict) else None
    return dict(model=model if isinstance(model, str) and re.fullmatch(r'gpt-[a-zA-Z0-9._-]{1,80}', model) else None,
                status=status if status in ('completed', 'incomplete', 'failed', 'cancelled', 'queued', 'in_progress') else None,
                tier=tier if tier in ('auto', 'default', 'standard', 'flex', 'priority', 'fast') else None,
                incomplete=reason if reason in ('max_output_tokens', 'content_filter') else None,
                input=number(usage, 'input_tokens'), output=number(usage, 'output_tokens'),
                cached=number(details, 'cached_tokens'),
                cacheWrite=number(details, 'cache_write_tokens'),
                cacheWriteDetails=isinstance(details, dict) and 'cache_write_tokens_details' in details,
                cacheWrite30m=number(writes, 'ttl_30m_tokens'),
                cacheWrite12h=number(writes, 'ttl_12h_tokens'),
                reasoning=number(usage.get('output_tokens_details'), 'reasoning_tokens'),
                hasTotal='total_tokens' in usage, total=number(usage, 'total_tokens'))


def save(path, value):
    with path.open('x') as out:
        json.dump(value, out, ensure_ascii=False, sort_keys=True)
        out.write('\n')


def environment(scratch):
    return dict(HOME=str(scratch / 'home'), CFFIXED_USER_HOME=str(scratch / 'home'),
                TMPDIR=str(scratch / 'tmp') + '/', PATH='/usr/bin:/bin:/usr/sbin:/sbin',
                LANG='en_US.UTF-8', GIT_ALLOW_PROTOCOL='file', GIT_CONFIG_NOSYSTEM='1',
                AIDES_REAL_COMPONENTS=str(scratch / 'mirror'), AIDES_ENABLE_MLX='0', AIDES_ENABLE_SPARKLE='0')


def command(scratch, build=False):
    action = ['build', '--build-tests', '-j', '4'] if build else [
        'test', '--skip-build', '--no-parallel', '--filter', 'AstraComparison.run']
    return [str(WORKSPACE / 'with-aides-lock'), '/usr/bin/sandbox-exec', '-p',
            '(version 1)(allow default)(deny network*)', 'swift', *action,
            '--build-system', 'native', '--disable-sandbox', '--scratch-path', str(scratch / 'build'),
            '--disable-automatic-resolution', '--skip-update']


def transfer(path, destination, case, live, first, clock, control):
    record = dict(call=path.name, startedMS=clock(), live=live)
    code = 0
    try:
        data = (path / 'body').read_bytes()
        role, limit, blocks, sources = inspect_request(data, case)
        record.update(requestDigest=digest(data), bytes=len(data), role=role, outputLimit=limit, documents=sources)
        if role == 'lookup':
            rules = json.loads(data)['instructions'].splitlines()
            record['eachOffered'] = ('{"action":"check_each_document"}' in rules and
                [s for s in rules if s.startswith('Document sources: ')] ==
                ['Document sources: D1, D2 in selected document order.'])
        if live:
            require(control is None)
            code, raw = post(data, path, destination, clock)
        else:
            code, raw = simulate(case, role, blocks, first, control)
        require(len(raw) <= LIMIT)
        record.update(http=code, responseDigest=digest(raw), responseBytes=len(raw))
        if code == 200:
            record.update(metadata(raw))
        (path / 'response').write_bytes(raw)
    except Exception as failure:
        code = 0
        record['error'] = type(failure).__name__
    record['finishedMS'] = clock()
    record['cancelledBeforeReturn'] = (path / 'cancelled').exists()
    save(destination / (path.name + '.json'), record)
    (path / 'tmp').write_text(str(code))
    (path / 'tmp').replace(path / 'status')
    print(case, path.name[:8], record.get('role'), code, record.get('status'), record.get('error'), flush=True)
    return code, record


def run(scratch, case, destination, live=False, control=None):
    require(control is None or not live)
    destination.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(dir=scratch / 'tmp') as directory:
        root = Path(directory)
        started = time.monotonic_ns()
        def clock():
            return (time.monotonic_ns() - started) // 1_000_000
        env = environment(scratch)
        env.update(AIDES_ASTRA_TRIAL=str(root), AIDES_ASTRA_CASE=case)
        requests = {}
        with (root / 'log').open('wb') as log, concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            with subprocess.Popen(command(scratch), cwd=scratch / 'aides-app', env=env,
                                  stdout=log, stderr=subprocess.STDOUT) as proc:
                while proc.poll() is None:
                    for body in sorted(root.glob('*/body')):
                        path = body.parent
                        require(path.name == str(uuid.UUID(path.name)).upper())
                        if path not in requests:
                            requests[path] = pool.submit(transfer, path, destination, case, live, not requests, clock, control)
                    time.sleep(0.01)
        completed = [job.result() for job in requests.values()]
        outcome = root / 'report.json'
        if not live:
            (destination / 'rehearsal.log').write_bytes((root / 'log').read_bytes())
        save(destination / 'run.json', dict(case=case, live=live, exitCode=proc.returncode, elapsedMS=clock(),
             cancelled=[p.name for p in requests if (p / 'cancelled').exists()], calls=len(requests)))
        if outcome.is_file():
            save(destination / 'host.json', json.loads(outcome.read_bytes()))
        require(proc.returncode == 0 and outcome.is_file() and completed)
        require(all(code == 200 for code, _ in completed))


def configured_key():
    # Only use the existing workspace setting; never source this file as shell code.
    location = WORKSPACE / '.env.local'
    require(location.is_file() and not location.is_symlink())
    with location.open() as source:
        for line in source:
            match = re.fullmatch(r'(?:export\s+)?OPENAI_API_KEY\s*=\s*([\'"]?)([a-zA-Z0-9_-]{20,})\1(?:\s+#.*)?',
                                 line.strip())
            if match:
                return match[2]
    raise ValueError('Missing configured key')


def post(body, path, destination, clock, *, before_attempt=None):
    # No proxy, redirection, model selection, credential inheritance or retry.
    client = http.client.HTTPSConnection('api.openai.com', timeout=120)
    try:
        client.connect()
        require(not (path / 'cancelled').exists())
        if before_attempt is not None:
            before_attempt()
        key = configured_key()
        save(destination / (path.name + '.attempt'), dict(startMS=clock(), requestDigest=digest(body)))
        client.request('POST', '/v1/responses', body,
                       {'Authorization': 'Bearer ' + key, 'Content-Type': 'application/json'})
        response = client.getresponse()
        return response.status, response.read(LIMIT + 1)
    finally:
        client.close()


def fingerprint(directory, exclude=None):
    paths = sorted(f for f in directory.rglob('*') if f.is_file() and f != exclude)
    result = hashlib.sha256()
    for item in paths:
        result.update(item.relative_to(directory).as_posix().encode() + b'\0')
        result.update(hashlib.sha256(item.read_bytes()).digest())
    return result.hexdigest()


def signature(scratch):
    package = scratch / 'aides-app'
    generated = package / 'Tests/AidesServerTests/AstraComparison.swift'
    require(generated.read_text() == isolated_fixture())
    manifest = {'fixture': digest(generated.read_bytes()), 'driver': digest(Path(__file__).read_bytes())}
    for directory in ('Sources', 'Tests', 'Vendor', 'Helpers'):
        local = fingerprint(package / directory, generated)
        require(local == fingerprint(APP / directory))
        manifest[directory] = local
    for name in ('Package.swift', 'Package.resolved'):
        local = digest((package / name).read_bytes())
        require(local == digest((APP / name).read_bytes()))
        manifest[name] = local
    manifest['mirror'] = fingerprint(scratch / 'mirror')
    binary = scratch / 'build/debug/AidesPackageTests.xctest/Contents/MacOS/AidesPackageTests'
    manifest['binary'] = digest(binary.read_bytes())
    return manifest


def clean_revision(expected):
    def git(*args):
        return subprocess.check_output(['git', '--no-optional-locks', *args], cwd=APP).decode().strip()
    require(re.fullmatch('[0-9a-f]{40}', expected) and git('rev-parse', 'HEAD') == expected)
    require(not git('status', '--porcelain'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--scratch', required=True, type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--prepare', action='store_true', help='build test-only fixture in isolated source copy')
    mode.add_argument('--rehearse', action='store_true', help='exercise all four cases against offline controls')
    mode.add_argument('--live-final', metavar='COMMIT', help='billable: fixed A and B, four cases each, once')
    args = parser.parse_args()
    os.umask(0o077)
    scratch = args.scratch.resolve(strict=True)
    require(scratch.parent == Path('/private/tmp') and re.fullmatch(r'aides-astra(?:21|22)\.[a-zA-Z0-9]+', scratch.name))
    require(scratch.stat().st_uid == os.getuid() and scratch.stat().st_mode & 0o077 == 0)
    package = scratch / 'aides-app'
    for path in (package, scratch / 'build', scratch / 'mirror', scratch / 'home',
                 scratch / 'tmp', package / 'Tests/AidesServerTests'):
        require(path.is_dir() and path.resolve() == path)
    if args.prepare:
        path = package / 'Tests/AidesServerTests/AstraComparison.swift'
        require(not path.is_symlink() and not (package / '.git').exists())
        path.write_text(isolated_fixture())
        subprocess.run(command(scratch, True), env=environment(scratch), cwd=package, check=True)
        return
    if args.rehearse:
        folder = Path(tempfile.mkdtemp(dir=scratch, prefix='offline-'))
        print(folder, flush=True)
        for label in (*CASES, 'custom', 'withheld'):
            control = None if label in CASES else label
            case = 'documents' if control else label
            run(scratch, case, folder / label, control=control)
            host = json.loads((folder / label / 'host.json').read_bytes())['report']
            require(host['status'] == 'completed' and host['answer'] == 'Offline wiring test.')
            plan = host['audit'][0]['proposal']
            if case in ('ordinary', 'values'):
                require(not plan['eachOffered'] and not host['workers'])
                require(len(host['receipts']) == 2 and all(r['expectedCell'] and r['trace'] and r['replyCalls']
                                                           for r in host['receipts']))
            else:
                require(plan['eachOffered'] and not plan['mapOffered'] and not plan['checkOffered'])
                require(plan['spawnCheck'] == 'validSyntax' and
                        plan['spawnFormat'] == ('array' if control else 'check_each_document'))
                accepted = {f['id'] for f in host['audit'] if f.get('hostCheck') == 'accepted'}
                received = {cid for f in host['audit'] if f['role'] == 'reply'
                            for b in f['blocks'] for cid in b.get('verifiedCalls', [])}
                require(set(host['workerCallIDs']) == received == accepted)
                denied = [v['ordinal'] for v in host['validation'] if v['outcome'] == 'goalDenied']
                require(denied == ([1] if control == 'withheld' else []))
                require(len(accepted) == (1 if denied else 2))
        save(folder / 'verified.json', signature(scratch))
        return
    clean_revision(args.live_final)
    manifest = signature(scratch)
    require(any(json.loads(p.read_bytes()) == manifest for p in scratch.glob('offline-*/verified.json')))
    require(configured_key())
    results = WORKSPACE / '.context08-eval/results/code5-astra-verification-22'
    results.mkdir(mode=0o700)
    order = {'A': CASES, 'B': CASES[::-1]}
    save(results / 'manifest.json', dict(model=MODEL, commit=args.live_final, files=manifest,
                                         order=order, store=False))
    for group, cases in order.items():
        for case in cases:
            clean_revision(args.live_final)
            run(scratch, case, results / (group + '-' + case), True)


if __name__ == '__main__':
    main()
