"""Optional read of a local ontology service: the one list of people, organizations and projects
kept by another app on this Mac.

MEMORY_ENGINE_URL / MEMORY_ENGINE_TOKEN select a restricted local service. Unavailable
or invalid credentials never enable other sources. Without either setting, the legacy
"ontology" connector and its optional snapshot continue to work as before.

Nothing here binds a speaker channel or a voice to a subject. People found here are candidates the
user must still pick and confirm.

Corrections go back only as owner records the user made in 在场, queued locally first so a
failed delivery can be retried without sending a different record.
"""
from __future__ import annotations
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time
import unicodedata
import uuid
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

from runtime_config import (connectors, data_root, memory_configured, memory_endpoint, memory_environment,
                            valid_memory_instance)

sys.dont_write_bytecode = True
TIMEOUT = 1.0
POST_TIMEOUT = 5.0
MAX_BYTES = 8 * 1024 * 1024
MAX_ITEMS = 20000
OUTBOX = 'ontology-outbox.json'
MEMORY_OUTBOX = 'memory-outbox.json'
# 0.4.42 sends every pending "entries" body to its legacy endpoint.
# Use a separate file and field so that even a restored copy cannot be mistaken for its queue.
_OUTBOX_FIELDS = {OUTBOX: 'entries', MEMORY_OUTBOX: 'memory_entries'}


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


_OPENER = build_opener(ProxyHandler({}), _NoRedirect())


class OntologyUnavailable(Exception):
    pass


def settings(config=None):
    if memory_environment():
        instance = os.environ.get('MEMORY_ENGINE_INSTANCE')
        if instance is not None and not valid_memory_instance(instance):
            return dict(memory=True, url=None)
        return dict(memory=True, environment=True, url=memory_endpoint(os.environ.get('MEMORY_ENGINE_URL')),
                    token_file=os.environ.get('MEMORY_ENGINE_TOKEN_FILE'), instance=instance)
    config = connectors() if config is None else config
    if 'memory_engine' in config:
        memory = config['memory_engine']
        if (not isinstance(memory, dict) or set(memory) - {'instance'} != {'url', 'token_file'}
                or 'instance' in memory and not valid_memory_instance(memory['instance'])):
            return dict(memory=True, url=None)
        return dict(memory=True, url=memory_endpoint(memory['url']), token_file=memory['token_file'],
                    instance=memory.get('instance'))
    return config.get('ontology')


def enabled(config=None):
    return bool(settings(config))


def normalize(value):
    return unicodedata.normalize('NFKC', value).strip().casefold() if isinstance(value, str) else ''


def text(value, limit):
    """A display string within limit and without control characters, else None."""
    if (not isinstance(value, str) or not value.strip() or value != value.strip() or len(value) > limit
            or any(unicodedata.category(c).startswith('C') for c in value)):
        return None
    return value


def texts(values, limit, maximum=64):
    return list(dict.fromkeys(v for v in (values if isinstance(values, list) else [])[:maximum] if text(v, limit)))


def http_get(url, timeout=TIMEOUT):
    request = Request(url, headers={'Accept': 'application/json'})
    with _OPENER.open(request, timeout=timeout) as response:
        data = response.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise OntologyUnavailable('ontology_too_large')
    return json.loads(data)


def http_post(url, body, timeout=POST_TIMEOUT):
    """(status, reply). Plain urllib: no Origin, Referer or browser headers."""
    request = Request(url, data=body.encode('utf-8'), method='POST', headers={'Content-Type': 'application/json'})
    try:
        with _OPENER.open(request, timeout=timeout) as response:
            return response.status, json.loads(response.read(MAX_BYTES) or b'{}')
    except HTTPError as error:
        return error.code, {}


def _memory_token(cfg):
    token = os.environ.get('MEMORY_ENGINE_TOKEN') if cfg.get('environment') else None
    path = cfg.get('token_file')
    if path is not None:
        if token is not None or not isinstance(path, str) or not os.path.isabs(path) or '..' in Path(path).parts:
            raise OntologyUnavailable('memory_configuration')
        # Check the opened file itself, before reading. A symlink, hard link or FIFO
        # must not be able to redirect this read or stall the recording worker.
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1
                    or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 258):
                raise OntologyUnavailable('memory_configuration')
            token = os.read(fd, 259).decode('ascii')
            if token.endswith('\n'):
                token = token[:-1].removesuffix('\r')
        finally:
            os.close(fd)
    if not token or not re.fullmatch(r'[A-Za-z0-9._~-]{32,256}', token):
        raise OntologyUnavailable('memory_configuration')
    return token


class CorrectionRejected(Exception):
    pass


def _unique_fields(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise OntologyUnavailable('memory_invalid_response')
    return value


def _memory_call(cfg, op, args, request_id, timeout):
    url = cfg['url']
    instance = cfg.get('instance')
    if not url or url != memory_endpoint(url) or (instance is not None and not valid_memory_instance(instance)):
        raise OntologyUnavailable('memory_configuration')
    try:
        token = _memory_token(cfg)
    except (OSError, ValueError, OntologyUnavailable):
        raise OntologyUnavailable('memory_credential') from None
    body = dict(version='1.0', op=op, request_id=request_id, args=args)
    headers = {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token}
    if instance:
        # A service without instance binding must reject this before applying a correction.
        headers.update({'Authorization': 'Memory-Bound ' + token, 'X-Memory-Instance': instance})
    request = Request(url, method='POST', data=json.dumps(body, ensure_ascii=False, sort_keys=True).encode(),
                      headers=headers)
    try:
        response = _OPENER.open(request, timeout=timeout)
    except HTTPError as error:
        response = error
    with response:
        status = response.status
        if status in (401, 403):
            raise OntologyUnavailable('memory_denied')
        if instance and response.headers.get_all('X-Memory-Instance', []) != [instance]:
            raise OntologyUnavailable('memory_invalid_response')
        raw = response.read(MAX_BYTES + 1)
    if len(raw) > MAX_BYTES or 300 <= status < 400:
        raise OntologyUnavailable('memory_invalid_response')
    reply = json.loads(raw.decode('utf-8'), object_pairs_hook=_unique_fields)
    if not isinstance(reply, dict) or reply.get('version') != '1.0' or reply.get('request_id') != request_id:
        raise OntologyUnavailable('memory_invalid_response')
    if status == 200 and reply.get('ok') is True and 'error' not in reply and isinstance(reply.get('data'), dict):
        return reply['data']
    error = reply.get('error')
    if (reply.get('ok') is False and 'data' not in reply and isinstance(error, dict)
            and error.get('retryable') is False and text(error.get('code'), 128)):
        # Read-only grants return a matching FORBIDDEN even over HTTP 200. Only
        # a definite business rejection can retire the owner's pending record.
        code = error['code'].upper()
        if code == 'FORBIDDEN':
            raise OntologyUnavailable('memory_denied')
        if (op == 'correct' and status in (200, 400, 404, 409, 422)
                and code in ('INVALID_ARGUMENT', 'CONFLICT', 'NOT_FOUND', 'TOO_LARGE')):
            raise CorrectionRejected()
    raise OntologyUnavailable('memory_unavailable')


def _memory_terms(cfg, kinds):
    if not kinds or any(kind not in ('subject', 'project') for kind in kinds):
        raise OntologyUnavailable('memory_invalid_kinds')
    data = _memory_call(cfg, 'terms', dict(kinds=list(kinds)), uuid.uuid4().hex, TIMEOUT)
    value = payload(data)
    rows = value['items']
    ids = {row['id'] for row in rows}
    if (not isinstance(data['items'], list) or len(rows) != len(data['items'])
            or len(ids) != len(rows) or any(row['kind'] not in kinds for row in rows)
            or ids.intersection(value['redirects'])):
        raise OntologyUnavailable('memory_invalid_terms')
    # Keep the spelling projection only. Neither files nor private evidence are needed.
    for index, row in enumerate(rows):
        item = {key: row[key] for key in ('id', 'kind', 'name', 'type', 'organization', 'organization_id', 'role')
                if text(row.get(key), 240)}
        for key in ('aliases', 'misrecognitions'):
            item[key] = texts(row.get(key), 240, maximum=1024)
        rows[index] = item
    return dict(items=rows, redirects=value['redirects'], origin='memory')


def payload(value):
    if not isinstance(value, dict):
        raise OntologyUnavailable('ontology_invalid')
    items = value.get('items')
    items = list(items.values()) if isinstance(items, dict) else items
    if not isinstance(items, list) or len(items) > MAX_ITEMS:
        raise OntologyUnavailable('ontology_invalid')
    rows = [item for item in items if isinstance(item, dict) and text(item.get('id'), 240)
            and item.get('kind') in ('subject', 'project', 'action') and text(item.get('name'), 240)]
    redirects = value.get('redirects') if isinstance(value.get('redirects'), dict) else {}
    return dict(items=rows, redirects={k: v for k, v in redirects.items() if isinstance(k, str) and isinstance(v, str)})


def _read_memory(cfg, kinds=('subject', 'project')):
    """Return a private read plus at most one public recovery step. No writes or legacy probes."""
    try:
        return _memory_terms(cfg, tuple(kinds)), None
    except OntologyUnavailable as exc:
        if str(exc) == 'memory_configuration':
            return None, '请核对本机中心为在场提供的连接配置。'
        if str(exc) in ('memory_credential', 'memory_denied'):
            return None, '请在本机中心确认给在场的词表读取授权。'
    except Exception:
        pass
    return None, '请检查本机的中心记忆服务是否正常运行。'


def read(kinds=('subject', 'project'), *, config=None, fetch=None):
    """{'items', 'redirects', 'origin'} for the given kinds, or None when disabled or unreachable."""
    cfg = settings(config)
    if not cfg:
        return None
    if cfg.get('memory'):
        return _read_memory(cfg, kinds)[0]
    fetch = fetch or http_get
    try:
        items, redirects = [], {}
        for kind in kinds:
            part = payload(fetch(cfg['url'] + '?' + urlencode({'kind': kind}), TIMEOUT))
            items += [item for item in part['items'] if item['kind'] == kind]
            redirects.update(part['redirects'])
        return dict(items=items, redirects=redirects, origin='service')
    except Exception:
        pass
    snapshot = cfg.get('snapshot')
    try:
        path = Path(snapshot)
        if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_BYTES:
            return None
        value = payload(json.loads(path.read_text(encoding='utf-8')))
    except Exception:
        return None
    return dict(items=[item for item in value['items'] if item['kind'] in kinds],
                redirects=value['redirects'], origin='snapshot')


def reference_id(item_id):
    """Stable 在场 reference for one ontology entry; the entry's own id stays its owner's."""
    return 'person:' + hashlib.sha256(('ontology:' + item_id).encode('utf-8')).hexdigest()[:20]


def _evidence(item, snapshot):
    paths = []
    for row in item.get('provenance') if isinstance(item.get('provenance'), list) else []:
        path = row.get('path') if isinstance(row, dict) else None
        if (text(path, 2048) and path.startswith('/') and os.path.normpath(path) == path
                and '..' not in Path(path).parts and path not in paths):
            paths.append(path)
    return paths[:8] or ([snapshot] if snapshot else [])


def people(data, snapshot=None):
    """[(candidate, names, misheard)] for subjects that are people. The organization is shown
    with the person; organizations themselves are not people to pick."""
    subjects = [item for item in data['items'] if item['kind'] == 'subject']
    organizations = {item['id']: item['name'] for item in subjects if item.get('type') == 'organization'}
    found, ids = [], set()
    for item in subjects:
        if item.get('type') != 'person' or not (name := text(item['name'], 80)):
            continue
        identifier = reference_id(item['id'])
        evidence = ['memory:' + identifier] if data.get('origin') == 'memory' else _evidence(item, snapshot)
        if identifier in ids or not evidence:
            continue
        ids.add(identifier)
        organization = (text(item.get('organization'), 240) or
                        text(organizations.get(item.get('organization_id'), ''), 240) or '')
        candidate = dict(reference=dict(id=identifier, name=name, evidence=evidence),
                         organization=organization, role=text(item.get('role'), 240) or '')
        aliases = [a for a in texts(item.get('aliases'), 80) if a != name]
        misheard = [m for m in texts(item.get('misrecognitions'), 80) if m != name and m not in aliases]
        found.append((candidate, [name, *aliases], misheard))
    return found


def read_people(config=None, fetch=None):
    """People from the ontology, or None when it is disabled or unreachable."""
    cfg = settings(config)
    data = read(('subject',), config=config, fetch=fetch) if cfg else None
    return None if data is None else people(data, cfg.get('snapshot'))


def term_owners(config=None, fetch=None):
    """Spelling rows in the shape of shared_terms owners: standard name, aliases, misrecognitions.

    Rows carry `ontology` so callers can keep them out of prompts unless the meeting says them."""
    from shared_terms import valid_word
    cfg = settings(config)
    if not cfg:
        return []
    if cfg.get('memory'):
        data, step = _read_memory(cfg)
    else:
        data, step = read(('subject', 'project'), config=config, fetch=fetch), None
    if data is None:
        return [dict(path='ontology', layer='people', ontology='subject', rows=[], error='OntologyUnavailable',
                     next_step=step)]
    owners = []
    for kind in ('subject', 'project'):
        rows, seen = [], {}
        for item in data['items']:
            if item['kind'] != kind or not valid_word(item['name']):
                continue
            term = item['name']
            aliases = [a for a in texts(item.get('aliases'), 64) if valid_word(a) and normalize(a) != normalize(term)]
            misheard = [m for m in texts(item.get('misrecognitions'), 64) if valid_word(m)
                        and normalize(m) not in {normalize(w) for w in [term, *aliases]}]
            key = term.casefold()
            if key in seen:  # equal display names (numbered ids) share one spelling row
                row = seen[key]
                row['aliases'] += [a for a in aliases if a not in row['aliases']]
                row['misheard'] += [m for m in misheard if m not in row['misheard']]
                continue
            row = dict(term=term, aliases=aliases, misheard=misheard, layer='people',
                       path='ontology:' + kind, ontology=kind)
            seen[key] = row
            rows.append(row)
        owners.append(dict(path='ontology:' + kind, layer='people', ontology=kind, rows=rows, error=None))
    return owners


# ---- Owner corrections back to the ontology -------------------------------------------------

def _locked(update, *, box=OUTBOX):
    path = data_root() / box
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path.with_suffix('.lock'), 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        entries = _read_queue(box)
        result = update(entries)
        handle, temp = tempfile.mkstemp(dir=path.parent, prefix=f'.{path.stem}-')
        with os.fdopen(handle, 'w', encoding='utf-8') as stream:
            json.dump({'schema': 1, _OUTBOX_FIELDS[box]: entries}, stream, ensure_ascii=False)
        os.replace(temp, path)
        return result


def _read_queue(box):
    try:
        path = data_root() / box
        if path.is_symlink():
            raise OntologyUnavailable('outbox_unavailable')
        value = json.loads(path.read_text(encoding='utf-8'))
    except FileNotFoundError:
        return []
    except (OSError, ValueError):
        raise OntologyUnavailable('outbox_unavailable') from None
    entries = value.get(_OUTBOX_FIELDS[box]) if isinstance(value, dict) else None
    if (not isinstance(entries, list) or value.get('schema') != 1
            or any(not isinstance(entry, dict) or not isinstance(entry.get('ref'), str)
                   or ('memory_url' in entry) != (box == MEMORY_OUTBOX) for entry in entries)):
        raise OntologyUnavailable('outbox_unavailable')
    return entries


def pending():
    """List both queues for diagnostics without creating, migrating or rewriting either one."""
    return _read_queue(OUTBOX) + _read_queue(MEMORY_OUTBOX)


def _memory_destination(cfg):
    # A local routing key only. A bound queue never matches the plain URL.
    url = cfg.get('url')
    if not url:
        return ''
    return url + '#instance=' + cfg['instance'] if cfg.get('instance') else url


def queue_misrecognition(item_id, heard, *, session, operation_id, quote, now=None, config=None, person=None):
    """Remember one owner correction (`heard` is how 在场 wrote the name of `item_id`).
    Queuing the same session operation again changes nothing."""
    cfg = settings(config)
    if not cfg:
        return None
    if person is not None:
        if not cfg.get('memory') or not isinstance(person, str) or not re.fullmatch('person:[0-9a-f]{20}', person):
            raise ValueError('ontology_invalid_reference')
    elif not text(item_id, 240):
        raise ValueError('ontology_invalid_correction')
    if not text(heard, 64) or not text(quote, 2000):
        raise ValueError('ontology_invalid_correction')
    if not text(session, 200) or not text(operation_id, 200):
        raise ValueError('ontology_invalid_correction')
    ref = f'zaichang:{session}#{operation_id}'
    entry = dict(ref=ref, item_id=item_id, heard=heard, quote=quote, at=int(time.time() if now is None else now))

    if cfg.get('memory'):
        # Keep the destination, never the credential. Token rotation is safe.
        entry['memory_url'] = _memory_destination(cfg)
        if person is not None:
            entry['person'] = person

    def add(entries):
        if not any(old.get('ref') == ref and old.get('memory_url', False) == entry.get('memory_url', False)
                   for old in entries):
            entries.append(entry)
        return ref
    return _locked(add, box=MEMORY_OUTBOX if cfg.get('memory') else OUTBOX)


def _record(entry, item):
    known = [normalize(w) for w in [item.get('name'), *texts(item.get('aliases'), 240)]]
    current = texts(item.get('misrecognitions'), 240, maximum=1024)
    if normalize(entry['heard']) in known or normalize(entry['heard']) in map(normalize, current):
        return None
    request_id = entry['ref'] if len(entry['ref']) <= 160 else 'zaichang:' + hashlib.sha256(entry['ref'].encode()).hexdigest()
    return dict(op='update', actor='owner', at=entry['at'], id=item['id'], kind=item['kind'],
                fields=dict(misrecognitions=[*current, entry['heard']]),
                evidence=[dict(ref=entry['ref'], quote=entry['quote'])], request_id=request_id)


def _memory_target(data, entry):
    redirects = data['redirects']
    identifier = entry.get('item_id')
    if 'person' in entry:
        ids = {item['id'] for item in data['items'] if item.get('type') == 'person'} | set(redirects)
        matches = [key for key in ids if reference_id(key) == entry['person']]
        if len(matches) != 1:
            return None
        identifier = matches[0]
    seen = set()
    while identifier in redirects:
        if identifier in seen:
            return None
        seen.add(identifier)
        identifier = redirects[identifier]
    for item in data['items']:
        if item['id'] == identifier and ('person' not in entry or
                                        (item['kind'] == 'subject' and item.get('type') == 'person')):
            return item
    return None


def _deliver_memory(cfg):
    destination = _memory_destination(cfg)
    queued = _read_queue(MEMORY_OUTBOX)
    outcomes = {entry['ref']: 'pending' for entry in queued}
    if not destination or not queued:
        return outcomes
    queued = [entry for entry in queued if entry['memory_url'] == destination]
    todo = {entry['ref']: entry for entry in queued if 'body' not in entry}
    kinds = ('subject',) if all('person' in entry for entry in todo.values()) else ('subject', 'project')
    try:
        data = _memory_terms(cfg, kinds) if todo else None
    except Exception:
        data = None
    if data is not None:
        def prepare(entries):
            for current in entries[:]:
                entry = todo.get(current['ref'])
                if current != entry:  # A concurrent delivery may have prepared this record.
                    continue
                item = _memory_target(data, entry)
                if item is None:
                    outcomes[entry['ref']] = 'unresolved'
                    continue
                body = _record(entry, item)
                if body is None:
                    outcomes[entry['ref']] = 'already_known'
                    entries.remove(current)
                else:
                    current.update(body=body)
                    entry.update(current)
        # Persist the exact request before sending. A lost response or process restart
        # must not cause a second read to construct a different operation.
        _locked(prepare, box=MEMORY_OUTBOX)

    completed = []
    for entry in queued:
        body = entry.get('body')
        if not body:
            continue
        try:
            receipt = _memory_call(cfg, 'correct', dict(correction=body), body['request_id'], POST_TIMEOUT)
            item = receipt.get('item')
            if (not text(receipt.get('batch'), 240) or not isinstance(receipt.get('created'), bool)
                    or not isinstance(item, dict) or item.get('id') != body['id'] or item.get('kind') != body['kind']):
                continue
            outcomes[entry['ref']] = 'saved' if receipt['created'] else 'duplicate'
        except CorrectionRejected:
            outcomes[entry['ref']] = 'rejected'
        except Exception:
            break  # An outage should cost at most one write timeout per retry.
        completed.append(entry)
    if completed:
        def acknowledge(entries):
            entries[:] = [entry for entry in entries if entry not in completed]
        _locked(acknowledge, box=MEMORY_OUTBOX)
    return outcomes


def deliver(*, config=None, fetch=None, post=None):
    """Send queued corrections. Returns {ref: outcome}; an unreachable service keeps the entry
    for the next try and the exact same record is resent, so the service sees a duplicate."""
    cfg = settings(config)
    if not cfg:
        return {}
    if cfg.get('memory'):
        return _deliver_memory(cfg)
    fetch, post = fetch or http_get, post or http_post
    outcomes = {}

    if not _read_queue(OUTBOX):
        return {}

    def run(entries):
        keep = []
        for entry in entries:
            ref = entry.get('ref')
            try:
                body = entry.get('body')
                if body is None:
                    try:
                        found = payload(fetch(cfg['url'] + '?' + urlencode({'id': entry['item_id']}), TIMEOUT))['items']
                    except HTTPError as error:
                        if error.code == 404:
                            outcomes[ref] = 'not_found'
                            continue
                        raise
                    if len(found) != 1 or found[0]['kind'] not in ('subject', 'project'):
                        outcomes[ref] = 'not_found'
                        continue
                    body = _record(entry, found[0])
                    if body is None:
                        outcomes[ref] = 'already_known'
                        continue
                    entry['body'] = body  # fixed from now on: a retry must be the same record
                status, _ = post(cfg['url'], json.dumps(body, ensure_ascii=False, sort_keys=True))
            except Exception:
                outcomes[ref] = 'pending'
                keep.append(entry)
                continue
            if status in (200, 201):
                outcomes[ref] = 'saved' if status == 201 else 'duplicate'
            elif status >= 500 or status in (408, 429):
                outcomes[ref] = 'pending'
                keep.append(entry)
            else:
                outcomes[ref] = f'rejected_{status}'
        entries[:] = keep
    _locked(run)
    return outcomes


def report_misrecognition(item_id, heard, *, session, operation_id, quote, config=None, fetch=None, post=None,
                          now=None, person=None):
    """Queue and try to deliver at once. Local saving never depends on the outcome."""
    ref = queue_misrecognition(item_id, heard, session=session, operation_id=operation_id, quote=quote,
                               now=now, config=config, person=person)
    if ref is None:
        return 'disabled'
    return deliver(config=config, fetch=fetch, post=post).get(ref, 'pending')


def resolve_reference(reference, heard=None, *, config=None, fetch=None):
    """The one person entry behind a 在场 reference (`person:<hash>`), re-read from the source.
    None when the source is unreachable, nothing matches or more than one entry does: never a guess.
    With `heard`, a spelling the entry already knows comes back as 'already_known'."""
    if not isinstance(reference, str) or not reference.startswith('person:'):
        return None
    data = read(('subject',), config=config, fetch=fetch)
    if not data:
        return None
    if data['origin'] == 'memory':
        item = _memory_target(data, dict(person=reference))
        if not item:
            return None
    else:
        found = [item for item in data['items'] if item.get('type') == 'person'
                 and reference_id(item['id']) == reference]
        if len(found) != 1:
            return None
        item = found[0]
    known = [item['name'], *texts(item.get('aliases'), 240), *texts(item.get('misrecognitions'), 240, maximum=1024)]
    return 'already_known' if heard is not None and normalize(heard) in map(normalize, known) else item


def main():
    parser = argparse.ArgumentParser(description='Optional local ontology connector.')
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--status', action='store_true', help='where people and terms come from now')
    group.add_argument('--report-misrecognition', metavar='JSON',
                       help='{"item_id" or "person","heard","session","operation_id","quote"} from an owner correction')
    group.add_argument('--deliver', action='store_true', help='retry queued corrections')
    args = parser.parse_args()
    if args.status:
        data = read() if enabled() else None
        print(json.dumps(dict(schema=1, enabled=enabled(), origin=data and data['origin'],
                              subjects=sum(i['kind'] == 'subject' for i in data['items']) if data else 0,
                              projects=sum(i['kind'] == 'project' for i in data['items']) if data else 0,
                              pending=len(pending()) if enabled() else 0)))
        return 0 if not enabled() or data else 1
    if args.deliver:
        print(json.dumps(dict(schema=1, outcomes=deliver()), ensure_ascii=False))
        return 0
    value = json.loads(args.report_misrecognition)
    item_id = value.get('item_id')
    person = None
    if 'person' in value and memory_configured():
        # The user can confirm a previously displayed match while the service is offline.
        person = value['person']
        if not isinstance(person, str) or not re.fullmatch('person:[0-9a-f]{20}', person):
            print(json.dumps(dict(schema=1, outcome='unresolved')))
            return 1
        item_id = None
    elif 'person' in value:  # legacy connector resolves before enqueueing
        if not enabled():
            print(json.dumps(dict(schema=1, outcome='disabled')))
            return 0
        item = resolve_reference(value['person'], value['heard'])
        if item is None:
            print(json.dumps(dict(schema=1, outcome='unresolved')))
            return 1
        if item == 'already_known':
            print(json.dumps(dict(schema=1, outcome='already_known')))
            return 0
        item_id = item['id']
    outcome = report_misrecognition(item_id, value['heard'], session=value['session'],
                                    operation_id=value['operation_id'], quote=value['quote'], person=person)
    print(json.dumps(dict(schema=1, outcome=outcome), ensure_ascii=False))
    return 0 if outcome in ('saved', 'duplicate', 'already_known', 'pending', 'disabled') else 1


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except OntologyUnavailable:
        print(json.dumps(dict(schema=1, outcome='outbox_unavailable')))
        raise SystemExit(1)
