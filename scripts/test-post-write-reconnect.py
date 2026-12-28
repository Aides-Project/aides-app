#!/usr/bin/env python3
"""Exercise approval ACK loss after an independently observed write, and delayed paired snapshots."""
import argparse
from contextlib import contextmanager
import http.client
import json
import os
from pathlib import Path
import runpy
import tempfile
import time

preflight = runpy.run_path(str(Path(__file__).with_name('test-long-task.py')))
uid, find, wait, require, identity, binary_sha = (
    preflight[k] for k in ('uid', 'find', 'wait', 'require', 'identity', 'binary_sha'))
records = preflight['suite']['base']['task_records']


@contextmanager
def pending(client, route, data=None):
    """Keep the transport alive, but do not consume the body until the test chooses to."""
    conn = http.client.HTTPConnection('127.0.0.1', client.port, timeout=12)
    try:
        body = json.dumps(data).encode() if data is not None else None
        conn.request('POST' if data is not None else 'GET', '/api/v1'+route, body,
                     {'Authorization': 'Bearer '+client.token, 'Content-Type': 'application/json'})
        yield conn
    finally:
        conn.close()


def exercise(host, root, log):
    # The public CPU fixture uses a real isolated project and paired clients.
    # Do not enable the separate test-only post-create process crash hook.
    a, b, _, project, binding, model, folder = preflight['setup'](host, root, staged=None, expire=True)

    def review(key):
        return a.request('GET', f'/tasks/{key}/operations?review=1')['entries']

    def request(name):
        chat = uid()
        a.post('/chats', dict(id=chat, projectID=project, role='task', title='Reconciliation'))
        request = dict(modelID=model, text='Run check.sh and create '+name,
                       operation=dict(binding=binding, runCheck=True, report=name))
        key = a.post(f'/chats/{chat}/messages', request)['tasks'][-1]['id']
        decisions = f'/tasks/{key}/operations/decision'
        for action in ['validate', 'createReport']:
            wait(b, key, 'waiting')
            page = b.request('GET', f'/tasks/{key}/operations?review=1')
            entry = page['entries'][-1]
            require(entry['action'] == action and entry['status'] == 'pending', 'Wrong step')
            payload = dict(id=entry['id'], fingerprint=entry['fingerprint'], sequence=page['sequence'], approve=True)
            if action == 'validate':
                require(entry['scriptDigest'] == binary_sha(folder/'check.sh'), 'Validation changed')
                b.post(decisions, payload)
        require(not (folder/name).exists() and 'Exit status 0' in entry['changes'], 'Invalid write proposal')
        log('pending', task=key, file=name, decision=payload)
        return key, decisions, payload, folder/name, entry['changes']

    key, route, payload, path, proposed = request('accepted.md')
    with pending(a, '/state') as monitor:
        older = monitor.getresponse()
        require(older.status == 200, 'Missing snapshot')
        with pending(b, route, payload):
            # Do not read the successful approval response. A different, newly
            # opened connection must first see the file and all four receipts.
            wait(a, key, 'completed')
            entries = review(key)
            require([r['action'] for r in entries] == preflight['actions']
                    and all(r['status'] == 'verified' for r in entries)
                    and entries[2]['id'] == payload['id'] and path.read_text() == proposed, 'Not verified')
            written = identity(path)
            calls = records(host, key)[0]
            require(len(calls) == 1 and all(c.get('networkBytes') == 0 for c in calls.values()), 'Extra calls')
            log('verifiedBeforeDrop', task=key, file=written, steps=[r['id'] for r in entries],
                replies=len(calls))
        log('discardedUnreadResponse', task=key)
        current = a.state()
        late = json.loads(older.read())
        require(late['revision'] < current['revision'] and find(late['tasks'], id=key)['status'] == 'waiting'
                and find(current['tasks'], id=key)['status'] == 'completed', 'Expected a real out-of-order snapshot')
        log('lateSnapshot', task=key, lateRevision=late['revision'], revision=current['revision'],
            delayedTaskStatus='waiting', currentTaskStatus='completed')

    def retry(phase):
        b.post(route, payload, 409)
        a.post(route, payload, 409)
        after = b.state()
        require(after['revision'] >= current['revision'] and find(after['tasks'], id=key)['status'] == 'completed',
                'Stale decision overwrote the later outcome')
        require(review(key) == entries and identity(path) == written and records(host, key)[0] == calls,
                'Replaying the same request changed a receipt, file or reply')
        log('rejected', phase=phase, task=key, sameClient=409, peer=409, revision=after['revision'],
            unchanged=identity(path))

    retry('reconnected')
    host.stop()
    host.start()
    retry('restarted')

    # A late positive vote on an unrelated pending operation cannot undo the
    # newer peer decision, nor can a revoked scope be used to get the payload.
    for reject in ('denied', 'revoked'):
        run, decision, old, target, _ = request(reject+'.md')
        with pending(b, f'/tasks/{run}/operations?review=1') as monitor:
            delayed = monitor.getresponse()
            require(delayed.status == 200, 'No earlier decision page')
            if reject == 'denied':
                a.post(decision, dict(old, approve=False))
                wait(a, run, 'cancelled')
            else:
                a.post(f'/projects/{project}/check-folder', dict(remove=binding))
                b.request('GET', f'/tasks/{run}/operations?review=1', status=403)
            stale = json.loads(delayed.read())['entries'][-1]
            require(stale['status'] == 'pending' and stale['id'] == old['id']
                    and stale['fingerprint'] == old['fingerprint'], 'Delayed proposal mismatch')
        b.post(decision, old, 409)
        if reject == 'denied':
            require(review(run)[-1]['status'] == 'denied', 'Newer decision was lost')
        else:
            a.post(f'/tasks/{run}/cancel', {})
        wait(a, run, 'cancelled')
        require(not target.exists() and identity(path) == written and not records(host, run)[0], 'Unexpected effect')
        log('rejected', phase=reject, task=run, staleApproval=409, targetAbsent=True, earlierWriteUnchanged=True)
    require(find(a.state()['tasks'], id=key)['status'] == 'completed' and records(host, key)[0] == calls,
            'Completed reply changed after a later denial or revocation')
    log('complete', task=key, output=identity(path), status='completed', observedBy='paired HTTP clients')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--out', required=True, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    binary = args.binary.resolve(strict=True)
    start = time.monotonic()
    with args.out.open('x', buffering=1) as journal:
        def log(event, **kw):
            journal.write(json.dumps(dict(event=event, elapsed=round(time.monotonic()-start, 3),
                                         utc=time.strftime('%FT%TZ', time.gmtime()), **kw))+'\n')
            print(event, flush=True)
        log('start', binarySHA256=binary_sha(binary), driverSHA256=binary_sha(Path(__file__)), model='mock')
        with tempfile.TemporaryDirectory(prefix='aides-long-', dir='/private/tmp') as temporary:
            root = Path(temporary)
            host = preflight['TestHost'](binary, root, None, log)
            try:
                exercise(host, root, log)
            finally:
                host.release()


if __name__ == '__main__':
    main()
