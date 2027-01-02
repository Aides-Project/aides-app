"""Reconcile the synthetic host and Responses ledgers without retaining content."""
from __future__ import annotations

import hashlib
import json
import re


def directory(instructions):
    """Observe the host's sent index, without retaining prompt text or capability tokens."""
    readable = re.search(r"\bReadable: t1…t([1-9][0-9]*) \(oldest first, eligible exchanges only, gaps possible\)\.", instructions)
    opened = re.search(r"\bOnly t([1-9][0-9]*) is open here\.", instructions)
    result = dict(last=int(readable[1]) if readable else None,
                  isolated=int(opened[1]) if opened else None,
                  switch="Read any listed t ID without editing:" in instructions,
                  resume='"resume":true' in instructions,
                  search="return to the menu and available searches" in instructions)
    prefix = "Document status (UTF-8): "
    rows = [s[len(prefix):] for s in instructions.splitlines() if s.startswith(prefix)]
    if not rows:
        return result
    if len(rows) != 1:
        return dict(result, invalid=True)
    compact = re.fullmatch(r"([0-9]+) summarized, ([0-9]+) opened earlier, ([0-9]+) originals here "
                           r"\(including parts\), ([0-9]+) summaries here, ([0-9]+) not here\. "
                           r"Detail omitted for space\. Each listed ID is readable by offset\.", rows[0])
    if compact:
        return dict(result, counts=[int(n) for n in compact.groups()])
    # Only host-defined positions and UTF-8 byte intervals are admissible.
    span = r"[0-9]+\.\.<[0-9]+"
    entry = rf"t[1-9][0-9]*(?:-t[1-9][0-9]*|\[{span}(?:,{span})*/[0-9]+\])?"
    group = rf"(-|{entry}(?:,{entry})*)"
    labels = ("Summarized", "Opened earlier", "Originals here", "Summaries here", "Not here")
    values = re.fullmatch("; ".join(label + "=" + group for label in labels) + r"\.", rows[0])
    if not values:
        return dict(result, invalid=True)
    return dict(result, ranges=dict(zip(labels, values.groups())))


def updates(instructions, *, planning=False):
    """Record only typed, application-owned completion notices in the sent instructions."""
    prefix = "Document changes this turn: " if planning else "Chat context update confirmed for this request: "
    notice = re.compile(r"t([1-9][0-9]*) (summary saved|original restored)")
    result = []
    for line in instructions.splitlines():
        if not line.startswith(prefix):
            continue
        if not line.endswith("."):
            raise ValueError("notice")
        for entry in line[len(prefix):-1].split(", "):
            match = notice.fullmatch(entry)
            if not match:
                raise ValueError("notice")
            result.append([int(match[1]), "compress" if match[2] == "summary saved" else "restore"])
    return result


def expected_updates(turn, before=None):
    # A submission can contain multiple changes to the same pair. Its last
    # change wins. An older task's still-visible note is not a new change.
    slots = {(p['user'], p['reply']): n for n, p in enumerate(turn['eligiblePairs'], 1)}
    latest = {}
    allowed = []
    if before is not None:
        for frame in turn['frames']:
            if frame['id'] == before:
                break
            allowed.append(frame['id'])
    for event in sorted(turn['changes'], key=lambda row: row['order']):
        if before is not None and event['call'] not in allowed:
            continue
        slot = slots[(event['user'], event['reply'])]
        latest[slot] = event['action']
    return [[n, latest[n]] for n in sorted(latest)]


def verify(trial: str, report: dict, transfers: list[dict], *, live: bool, long_only: bool = False,
           restore_only: bool = False) -> dict:
    """Compare by call UUID, never by completion order or by provider text."""
    model = 'gpt-6.3-astra'
    errors, gaps, failures = [], [], []
    counts = dict(calls=0, frames=0, transfers=len(transfers), setupTurns=0,
                  setupCalls=0, metered=0, digests=0, cacheChecks=0)

    def check(ok, field, issues=errors):
        if not ok:
            issues.append(field)
        return ok

    def index(rows, key, label):
        result = {}
        for n, row in enumerate(rows):
            uid = row.get(key) if isinstance(row, dict) else None
            if check(isinstance(uid, str) and re.fullmatch(
                    r'[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}', uid),
                    f'{label}[{n}].id') and check(uid not in result, f'{label}[{n}].duplicate'):
                result[uid] = row
        return result

    def count(value):
        return type(value) is int and value >= 0

    pending = index(transfers, 'call', 'transfer')
    seen = set()
    summary = report.get('report', report)
    check(summary.get('variant') == trial, 'variant')
    if 'boundary' in report:
        check(report['boundary'].get('provider') == model, 'boundary.provider')
    turns = report.get('turns', []) if trial == 'history' else [summary]
    if trial == 'history':
        stages = ['short', *(f'entry-{i}' for i in range(1, 9)), 'autonomous',
                  'compress', 'follow-up', 'restore']
        if long_only:
            stages = stages[1:]
        check([t.get('stage') for t in turns] == stages, 'history.stages', gaps)

    for n, turn in enumerate(turns):
        tag = f'turn[{n}]'
        stage = turn.get('stage', trial)
        check(turn.get('model') == model, tag + '.model')
        check(turn.get('status') == 'completed', tag + '.status', failures)
        rows = turn.get('calls', [])
        if trial == 'history':
            setup = turn.get('setup')
            check(setup is (n < 8 if long_only else 1 <= n <= 8), tag + '.setup')
            if setup is True:
                counts['setupTurns'] += 1
                counts['setupCalls'] += len(rows)
                continue
        # The original four cases have parsed audit records, not wire digests.
        audit = trial in ('ordinary', 'values', 'documents', 'reverse')
        records = turn.get('audit' if audit else 'frames', [])
        counts['calls'] += len(rows)
        counts['frames'] += len(records)
        calls = index(rows, 'id', tag + '.calls')
        frames = index(records, 'id', tag + '.frames')
        check(calls, tag + '.calls', gaps)
        check(frames.keys() <= calls.keys(), tag + '.extraFrame')
        for i, (uid, call) in enumerate(calls.items()):
            ref = f'{tag}.calls[{i}].'
            check(uid not in seen, ref + 'duplicate')
            seen.add(uid)
            check(call.get('received', call.get('receivedAt') is not None) is True,
                  ref + 'received', failures)
            frame, wire = frames.get(uid), pending.pop(uid, None)
            check(frame is not None, ref + 'frame', gaps)
            if not check(wire is not None, ref + 'transfer', gaps):
                continue
            check(wire.get('stage') == stage, ref + 'stage')
            if trial == 'history' and stage != 'short':
                pairs = turn.get('eligiblePairs', [])
                digest = hashlib.sha256(json.dumps(pairs, sort_keys=True).encode()).hexdigest()
                check(wire.get('eligiblePairs') == len(pairs) and wire.get('eligibleDigest') == digest,
                      ref + 'documentIndex')
                expected = expected_updates(turn) if call['purpose'] == 'reply' else []
                check(wire.get('contextUpdates') == expected, ref + 'contextUpdates')
                if restore_only:
                    progress = expected_updates(turn, before=uid) if call['purpose'] == 'lookup' else []
                    if call.get('isolated'):
                        selected = wire.get('directory', {}).get('isolated')
                        progress = [item for item in progress if item[0] == selected]
                    check(wire.get('planningUpdates') == progress, ref + 'planningUpdates')
            physical = live and (not restore_only or stage == 'restore')
            check(wire.get('live') is physical, ref + 'live')
            if restore_only:
                check(trial == 'history' and long_only, ref + 'scope')
                check(('budgetUSD' in wire) == physical, ref + 'fee')
            check(wire.get('model') == model, ref + 'model')
            check(wire.get('http') == 200 and wire.get('status') == 'completed'
                  and wire.get('cancelledBeforeReturn') is False and 'error' not in wire,
                  ref + 'response', failures)
            meter = wire.get('meter')
            if check(isinstance(meter, list) and len(meter) == 1 and isinstance(meter[0], str)
                     and meter[0].strip(), ref + 'meter', gaps):
                counts['metered'] += 1
            a, b = wire.get('bytes'), wire.get('responseBytes')
            check(count(a) and count(b) and a and b and call.get('networkBytes') == a + b,
                  ref + 'networkBytes')
            for key in ('input', 'output'):
                check(count(wire.get(key)) and count(call.get(key)) and wire[key] == call[key], ref + key)
            if 'usage' in call:
                usage = call['usage']
                if check(isinstance(usage, dict), ref + 'usage', gaps):
                    for key, other in (('cacheRead', 'cached'), ('cacheWrite', 'cacheWrite')):
                        if check(count(usage.get(key)) and count(wire.get(other))
                                 and usage[key] == wire[other], ref + key):
                            counts['cacheChecks'] += 1
            if frame is None:
                continue
            if audit:
                check(frame.get('stop') == 'returned', ref + 'stop', failures)
            if not audit or 'bodyDigest' in frame:
                digest = wire.get('requestDigest')
                if check(isinstance(digest, str) and re.fullmatch('[0-9a-f]{64}', digest)
                         and frame.get('bodyDigest') == digest, ref + 'bodyDigest'):
                    counts['digests'] += 1
            if not audit or 'meter' in frame:
                check(frame.get('meter') == meter, ref + 'frameMeter')
            for field, value in (('requestBytes', a), ('bodyBytes', a), ('responseBytes', b)):
                if field in frame:
                    check(frame[field] == value, ref + field)
    check(not pending, 'extraTransfer')
    check(counts['calls'] > 0, 'calls', gaps)
    return dict(matched=not (errors or gaps or failures), errors=errors, gaps=gaps,
                failures=failures, **counts)
