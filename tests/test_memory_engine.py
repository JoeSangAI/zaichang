"""Restricted memory connector. Synthetic responses only, no local service needed."""
import contextlib
from email.message import Message
import io
import json
import os
import secrets
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

import ontology_source as source
import shared_people
import shared_terms


URL = 'http://127.0.0.1:8766/api/memory'
TOKEN = 'synthetic-' * 4
ITEMS = [
    dict(kind='subject', id='p1', name='示例甲', type='person', aliases=['甲甲'], misrecognitions=['示力甲'],
         organization_id='o1', role='测试', provenance=[dict(path='/tmp/private.md')]),
    dict(kind='subject', id='o1', name='示例公司', type='organization'),
    dict(kind='project', id='j1', name='示例项目'),
]
PERSON = source.reference_id('p1')
CORRECTION = dict(session='synthetic', operation_id='op-1', quote='手动确认', heard='示列甲')
REF = 'zaichang:synthetic#op-1'


class MemoryEngineTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = patch.dict(os.environ, dict(ZAICHANG_DATA_ROOT=temp.name, MEMORY_ENGINE_URL=URL,
                                               MEMORY_ENGINE_TOKEN=TOKEN))
        self.env.start()
        self.addCleanup(self.env.stop)
        os.environ.pop('MEMORY_ENGINE_TOKEN_FILE', None)
        self.status = 200
        self.token = TOKEN
        self.binding = self.echo = None
        self.requests = []
        self.opener = patch.object(source._OPENER, 'open', side_effect=self.request)
        self.transport = self.opener.start()
        self.addCleanup(self.opener.stop)
        self.failure = None
        self.created = True
        self.reply_override = {}

    def request(self, request, timeout):
        self.assertEqual(request.get_method(), 'POST')
        self.assertEqual(request.full_url, URL)
        scheme = 'Memory-Bound ' if self.binding else 'Bearer '
        self.assertEqual(request.get_header('Authorization'), scheme + self.token)
        self.assertEqual(request.get_header('X-memory-instance'), self.binding)
        body = json.loads(request.data)
        self.requests.append(body)
        self.assertEqual(set(body), {'version', 'op', 'request_id', 'args'})
        self.assertEqual(body['version'], '1.0')
        self.assertTrue(body['request_id'])
        if self.failure == body['op']:
            raise OSError('offline')
        if body['op'] == 'terms':
            self.assertEqual(timeout, source.TIMEOUT)
            self.assertEqual(set(body['args']), {'kinds'})
            data = dict(items=[row for row in ITEMS if row['kind'] in body['args']['kinds']],
                        redirects={'p0': 'p1'})
        else:
            self.assertEqual(body['op'], 'correct')
            self.assertEqual(timeout, source.POST_TIMEOUT)
            correction = body['args']['correction']
            self.assertEqual(body['request_id'], correction['request_id'])
            target = URL + '#instance=' + self.binding if self.binding else URL
            pending, = [e for e in source.pending() if e.get('memory_url') == target
                        and e.get('body', {}).get('request_id') == body['request_id']]
            self.assertEqual(pending['body'], correction)
            data = dict(batch='b1', item=dict(id=correction['id'], kind=correction['kind']), created=self.created)
        envelope = dict(version='1.0', request_id=body['request_id'], ok=True, data=data)
        if self.reply_override.get('ok') is False:
            del envelope['data']  # Error responses have no successful result.
        envelope.update(self.reply_override)
        stream = io.BytesIO(json.dumps(envelope).encode())
        stream.status = self.status
        stream.headers = Message()
        echoed = self.echo if self.echo is not None and body['op'] == 'correct' else [self.binding]
        for instance in echoed:
            if instance:
                stream.headers['X-Memory-Instance'] = instance
        return stream

    def test_projection_and_restricted_people(self):
        data = source.read()
        self.assertEqual(data['origin'], 'memory')
        self.assertNotIn('/tmp/private', json.dumps(data))
        self.assertEqual(self.requests[0]['args'], {'kinds': ['subject', 'project']})
        result = shared_people.search_people('示力甲')
        self.assertTrue(result['requires_confirmation'])
        self.assertEqual(result['candidates'], [dict(reference=dict(id=PERSON, name='示例甲',
                evidence=['memory:' + PERSON]), role='测试', organization='示例公司')])
        self.assertEqual(self.requests[-1]['args'], {'kinds': ['subject']})
        self.assertEqual([row['term'] for owner in shared_terms.compiled_owners() for row in owner['rows']],
                         ['示例甲', '示例公司', '示例项目'])
        self.assertEqual(shared_people.resolve_names(['甲甲', '示力甲', '示例项目'])['resolved'],
                         {'甲甲': '示例甲', '示力甲': '示例甲'})
        self.assertEqual(shared_terms.term_guide(), [])

    def test_diagnostics_follow_active_source_without_leaking_names_or_token(self):
        from scripts.check_connectors import check
        (self.root / 'connectors.json').write_text(json.dumps(dict(schema=1, ontology=URL.replace('memory','ontology'),
            people_loader=str(self.root / 'absent.py'), people_terms=str(self.root / 'absent.md'))))
        state = check()
        self.assertTrue(state['ok'] and state['memory_engine_enabled'] and state['memory_engine_reachable'])
        self.assertFalse(state['ontology_enabled'] or state['ontology_reachable'] or state['people_loader_enabled'])
        self.assertIsNone(state['memory_engine_next_step'])
        self.assertNotIn(TOKEN, json.dumps(state))
        self.assertNotIn(ITEMS[0]['name'], json.dumps(state, ensure_ascii=False))
        self.failure = 'terms'
        failed = check()
        self.assertFalse(failed['ok'] or failed['memory_engine_reachable'] or failed['ontology_enabled'])
        self.assertTrue(failed['memory_engine_enabled'])
        self.assertIn('服务', failed['memory_engine_next_step'])
        self.failure = None
        self.status = 403
        self.assertIn('授权', check()['memory_engine_next_step'])
        with patch.dict(os.environ, MEMORY_ENGINE_URL=''):
            self.assertIn('配置', check()['memory_engine_next_step'])
        self.assertEqual({request['op'] for request in self.requests}, {'terms'})

    def test_corrupt_outbox_survives_a_later_owner_confirmation(self):
        self.failure = 'terms'
        self.assertEqual(self.report_ui(), 'pending')
        outbox = self.root / source.MEMORY_OUTBOX
        broken = outbox.read_bytes()[:-1]
        outbox.write_bytes(broken)
        with self.assertRaisesRegex(source.OntologyUnavailable, 'outbox'):
            source.queue_misrecognition('p1', **dict(CORRECTION, operation_id='op-2'))
        self.assertEqual(outbox.read_bytes(), broken)

    def test_partial_invalid_and_external_addresses_never_enable_legacy(self):
        legacy = dict(ontology=dict(url='http://127.0.0.1:8766/api/ontology', snapshot=str(self.root/'secret')))
        (self.root/'secret').write_text(json.dumps(dict(items=ITEMS)))
        for url, token in [(None, 'x'), (URL, None), ('', ''), (URL, 'bad\nvalue'), (URL, ' ')] + [
            (url, TOKEN) for url in ('https://127.0.0.1/api/memory', 'http://outside.invalid/api/memory',
                                   'http://127.0.0.1@outside.invalid/api/memory', 'http://127.0.0.1:65536/api/memory',
                                   URL+'?', URL+'#', URL+'/', URL.replace('/memory', '/ontology'))]:
            with self.subTest(url=url):
                for key, value in (('MEMORY_ENGINE_URL', url), ('MEMORY_ENGINE_TOKEN', token)):
                    if value is None:
                        os.environ.pop(key, None)
                    else:
                        os.environ[key] = value
                self.assertTrue(source.enabled())
                self.assertIsNone(source.read(config=legacy))
                with patch.object(shared_people, 'load_authoritative_people') as loader:
                    with self.assertRaises(shared_people.SharedPeopleUnavailable):
                        shared_people.search_people('甲')
                    loader.assert_not_called()
                with patch.object(shared_terms, 'connectors') as connector:
                    self.assertEqual(shared_terms.compiled_owners()[0]['error'], 'OntologyUnavailable')
                    connector.assert_not_called()
        self.transport.assert_not_called()

    def test_no_redirect_and_no_other_kinds(self):
        self.assertIsNone(source._NoRedirect().redirect_request(None, None, 307, '', {}, URL))
        self.assertIsNone(source.read(('action',)))
        self.transport.assert_not_called()
        self.transport.side_effect = HTTPError(URL, 302, 'redirect', {'Location': 'http://outside.invalid'}, io.BytesIO())
        self.assertIsNone(source.read())
        self.assertEqual(self.transport.call_count, 1)

    def test_invalid_response_never_uses_legacy(self):
        for reply in [dict(version=1), dict(request_id='foreign'), dict(ok=1),
                      dict(ok=False, error=dict(code='unauthorized', retryable=False)),
                      dict(data=dict(items=ITEMS+[ITEMS[0]])), dict(data=dict(items=[dict(ITEMS[0], kind='action')]))]:
            self.reply_override = reply
            self.assertIsNone(source.read())
        self.assertEqual(len(self.requests), 6)

    def report_ui(self, person=PERSON):
        out = io.StringIO()
        with patch('sys.argv', ['connector', '--report-misrecognition', json.dumps(dict(CORRECTION, person=person))]), \
                contextlib.redirect_stdout(out):
            source.main()
        return json.loads(out.getvalue())['outcome']

    def test_ui_offline_then_lost_reply_replays_same_record(self):
        self.failure = 'terms'
        self.assertEqual(self.report_ui(source.reference_id('p0')), 'pending')
        self.assertNotIn('body', source.pending()[0])
        self.failure = 'correct'
        self.assertEqual(source.deliver(), {REF: 'pending'})
        sent = self.requests[-1]
        self.assertEqual(sent['request_id'], REF)
        self.assertEqual(sent['args']['correction']['fields'], dict(misrecognitions=['示力甲', '示列甲']))
        self.assertEqual(sent['args']['correction']['evidence'], [dict(ref=REF, quote='手动确认')])
        self.assertNotIn(TOKEN, (self.root/source.MEMORY_OUTBOX).read_text())
        self.failure = None
        self.created = False
        self.assertEqual(source.deliver(), {REF: 'duplicate'})
        self.assertEqual(self.requests[-2:], [sent, sent])
        self.assertEqual(source.pending(), [])

    def test_do_not_acknowledge_malformed_or_denied_correction(self):
        self.failure = 'correct'
        self.assertEqual(source.report_misrecognition('p1', **CORRECTION), 'pending')
        self.failure = None
        for reply in [dict(request_id='other'), dict(data={}), dict(ok=False, error=dict(code='offline', retryable=True)),
                      dict(data=dict(batch='x', item=dict(id='o1', kind='subject'), created=True))]:
            self.reply_override = reply
            self.assertEqual(source.deliver(), {REF: 'pending'})
        self.reply_override = dict(ok=False, error=dict(code='auth', retryable=False))
        for status in (401, 403):
            self.status = status
            self.assertEqual(source.deliver(), {REF: 'pending'})
        self.reply_override = {}
        self.status = 200
        self.assertEqual(source.deliver(), {REF: 'saved'})
        self.assertEqual(source.pending(), [])

    def test_different_destination_never_receives_pending_record(self):
        self.failure = 'correct'
        self.assertEqual(self.report_ui(), 'pending')
        self.transport.reset_mock()
        with patch.dict(os.environ, MEMORY_ENGINE_URL=URL.replace('8766', '8767')):
            self.assertEqual(source.deliver(), {REF: 'pending'})
        for key in ('MEMORY_ENGINE_URL', 'MEMORY_ENGINE_TOKEN'):
            del os.environ[key]
        legacy = dict(ontology=dict(url='http://127.0.0.1:8766/api/ontology'))
        self.assertEqual(source.deliver(config=legacy), {})
        source.queue_misrecognition('p1', **dict(CORRECTION, operation_id='op-2'), config=legacy)
        with patch.dict(os.environ, MEMORY_ENGINE_URL=URL, MEMORY_ENGINE_TOKEN=''):
            self.assertEqual(source.deliver(), {REF: 'pending'})
        self.transport.assert_not_called()
        self.assertEqual(len(source.pending()), 2)

    def test_downgrade_cannot_read_or_consume_prepared_memory_corrections(self):
        legacy = dict(ontology=dict(url=URL.replace('memory', 'ontology')))
        old_path = self.root / source.OUTBOX
        with patch.dict(os.environ, clear=True, ZAICHANG_DATA_ROOT=str(self.root)):
            old_ref = source.queue_misrecognition('p1', **dict(CORRECTION, operation_id='op-2'), config=legacy)
        original = old_path.read_bytes()
        self.failure = 'correct'
        self.assertEqual(self.report_ui(), 'pending')
        sent = self.requests[-1]
        self.assertEqual(old_path.read_bytes(), original)
        self.assertEqual([row['ref'] for row in json.loads(original)['entries']], [old_ref])
        memory = self.root / source.MEMORY_OUTBOX
        preserved = memory.read_bytes()
        # 0.4.42 reads every entry under this key without checking its destination.
        self.assertNotIn('entries', json.loads(preserved))
        self.assertCountEqual([row['ref'] for row in source.pending()], [old_ref, REF])
        posts = []
        with patch.dict(os.environ, clear=True, ZAICHANG_DATA_ROOT=str(self.root)):
            def post(url, body):
                posts.append((url, json.loads(body)['request_id']))
                return 201, {}
            self.assertEqual(source.deliver(config=legacy, fetch=lambda *_: dict(items=ITEMS[:1]), post=post),
                             {old_ref: 'saved'})
            self.assertEqual(source.deliver(config=legacy, post=post), {})
        self.assertEqual(posts, [(legacy['ontology']['url'], old_ref)])
        self.assertEqual(memory.read_bytes(), preserved)
        self.failure = None
        self.created = False
        self.assertEqual(source.deliver(), {REF: 'duplicate'})
        self.assertEqual(source.deliver(), {})
        self.assertEqual([req for req in self.requests if req['op'] == 'correct'], [sent, sent])
        self.assertFalse(source.pending())

    def test_wrong_queue_is_not_reinterpreted_or_rewritten(self):
        self.failure = 'correct'
        self.assertEqual(self.report_ui(), 'pending')
        memory = self.root / source.MEMORY_OUTBOX
        old_path = self.root / source.OUTBOX
        self.assertFalse(old_path.exists())
        wrong = memory.read_bytes()
        old_path.write_bytes(wrong)
        self.transport.reset_mock()
        with patch.dict(os.environ, clear=True, ZAICHANG_DATA_ROOT=str(self.root)):
            with self.assertRaisesRegex(source.OntologyUnavailable, 'outbox'):
                source.deliver(config=dict(ontology=dict(url=URL.replace('memory', 'ontology'))))
        self.transport.assert_not_called()
        self.assertEqual(old_path.read_bytes(), wrong)
        self.assertEqual(memory.read_bytes(), wrong)

    def test_same_port_and_operation_remain_separate_for_each_binding(self):
        a, b = secrets.token_hex(32), secrets.token_hex(32)
        self.failure = 'terms'
        self.assertEqual(self.report_ui(), 'pending')
        for fingerprint in (a, b, a):
            with patch.dict(os.environ, MEMORY_ENGINE_INSTANCE=fingerprint):
                self.binding = fingerprint
                self.assertEqual(self.report_ui(), 'pending')
        self.assertEqual(len(source.pending()), 3)
        self.failure = None
        for fingerprint in (b, a):
            with patch.dict(os.environ, MEMORY_ENGINE_INSTANCE=fingerprint):
                self.binding = fingerprint
                self.assertEqual(source.deliver(), {REF: 'saved'})
                self.assertNotIn(URL + '#instance=' + fingerprint, [row['memory_url'] for row in source.pending()])
        self.assertEqual([row['memory_url'] for row in source.pending()], [URL])
        self.binding = None
        self.assertEqual(source.deliver(), {REF: 'saved'})
        self.assertFalse(source.pending())

    def test_bound_correction_waits_for_one_matching_response_header(self):
        self.binding = secrets.token_hex(32)
        with patch.dict(os.environ, MEMORY_ENGINE_INSTANCE=self.binding):
            self.echo = []
            self.assertEqual(self.report_ui(), 'pending')
            original = self.requests[-1]
            for self.echo in ([secrets.token_hex(32)], [self.binding, self.binding]):
                self.assertEqual(source.deliver(), {REF: 'pending'})
                self.assertEqual(self.requests[-1], original)
            self.echo = None
            self.assertEqual(source.deliver(), {REF: 'saved'})
            self.assertEqual(self.requests[-1], original)

    def test_instance_presence_selects_restricted_mode_even_if_only_partly_configured(self):
        path = self.root / 'access'
        path.write_text(TOKEN)
        path.chmod(0o600)
        memory = dict(url=URL, token_file=str(path))
        for value in (None, False, '', 'A' * 64, secrets.token_hex(31), secrets.token_hex(32) + '\n'):
            self.persistent(dict(memory, instance=value))
            self.assertEqual(source.connectors()['memory_engine'], {})
            self.assertIsNone(source.read())
        self.binding = secrets.token_hex(32)
        self.persistent(dict(memory, instance=self.binding))
        with patch.dict(os.environ, MEMORY_ENGINE_INSTANCE=self.binding):
            self.assertTrue(source.memory_configured())
            self.assertIsNone(source.read())
        self.transport.assert_not_called()
        self.assertEqual(source.read()['origin'], 'memory')

    def test_no_write_for_known_or_ambiguous_person(self):
        self.assertEqual(source.report_misrecognition('p1', **dict(CORRECTION, heard='示力甲')), 'already_known')
        self.assertEqual(source.pending(), [])
        self.assertEqual(self.report_ui(source.reference_id('o1')), 'unresolved')
        self.assertTrue(all(call['op'] == 'terms' for call in self.requests))

    def test_nonretryable_business_error_acknowledged_once(self):
        self.failure = 'correct'
        self.assertEqual(self.report_ui(), 'pending')
        self.failure = None
        self.reply_override = dict(ok=False, error=dict(code='conflict', retryable=False))
        self.assertEqual(source.deliver(), {REF: 'rejected'})
        self.assertEqual(source.deliver(), {})
        self.assertEqual(source.pending(), [])

    def test_read_only_grant_retains_original_correction_until_authorized(self):
        self.failure = 'correct'
        self.assertEqual(self.report_ui(), 'pending')
        original = self.requests[-1]
        self.failure = None
        self.reply_override = dict(ok=False, error=dict(code='FORBIDDEN', retryable=False))
        self.assertEqual(source.deliver(), {REF: 'pending'})
        self.assertEqual(source.pending()[0]['body'], original['args']['correction'])
        self.reply_override = {}
        self.assertEqual(source.deliver(), {REF: 'saved'})
        self.assertEqual(self.requests[-2:], [original, original])
        self.assertEqual(source.pending(), [])

    def test_conflicting_or_duplicate_fields_cannot_acknowledge_corrections(self):
        self.failure = 'correct'
        self.assertEqual(self.report_ui(), 'pending')
        self.failure = None
        for extra in (dict(error=dict(code='CONFLICT', retryable=False)),
                      dict(ok=False, error=dict(code='CONFLICT', retryable=False), data={})):
            self.reply_override = extra
            self.assertEqual(source.deliver(), {REF: 'pending'})
        self.reply_override = {}
        def duplicate(request, timeout):
            stream = self.request(request, timeout)
            reply = io.BytesIO(b'{"ok":false,' + stream.read()[1:])
            reply.status = stream.status
            return reply
        self.transport.side_effect = duplicate
        self.assertEqual(source.deliver(), {REF: 'pending'})
        self.assertIsNone(source.read())
        self.transport.side_effect = self.request
        self.assertEqual(source.deliver(), {REF: 'saved'})

    def test_file_token_permissions_owner_links_and_mutual_exclusion(self):
        path = self.root / 'access'
        path.write_text(TOKEN + '\n')
        path.chmod(0o600)
        os.environ['MEMORY_ENGINE_TOKEN_FILE'] = str(path)
        self.assertIsNone(source.read())
        del os.environ['MEMORY_ENGINE_TOKEN']
        path.chmod(0o644)
        self.assertIsNone(source.read())
        path.chmod(0o600)
        with patch.object(os, 'getuid', return_value=os.getuid()+1):
            self.assertIsNone(source.read())
        other = self.root/'other'
        os.link(path, other)
        self.assertIsNone(source.read())
        other.unlink()
        other.symlink_to(path)
        with patch.dict(os.environ, MEMORY_ENGINE_TOKEN_FILE=str(other)):
            self.assertIsNone(source.read())
        self.transport.assert_not_called()
        self.assertEqual(source.read()['origin'], 'memory')
        del os.environ['MEMORY_ENGINE_URL']
        self.assertTrue(source.enabled())
        self.assertIsNone(source.read())

    def test_strict_token_format(self):
        for value in ('x'*31, 'x'*257, TOKEN + ':', TOKEN + '\n', '字'*40):
            with patch.dict(os.environ, MEMORY_ENGINE_TOKEN=value):
                self.assertIsNone(source.read())
        self.transport.assert_not_called()
        for length in (32, 256):
            token = '._~-' * (length // 4)
            with patch.dict(os.environ, MEMORY_ENGINE_TOKEN=token):
                self.assertEqual(source._memory_token(source.settings()), token)

    def persistent(self, memory):
        for key in ('MEMORY_ENGINE_URL', 'MEMORY_ENGINE_TOKEN', 'MEMORY_ENGINE_TOKEN_FILE'):
            os.environ.pop(key, None)
        config = dict(schema=1, memory_engine=memory, ontology='http://localhost:8766/api/ontology')
        (self.root/'connectors.json').write_text(json.dumps(config))

    def test_persistent_service_rotation_revocation_and_env_priority(self):
        path = self.root/'access'
        path.write_text(TOKEN)
        path.chmod(0o600)
        self.persistent(dict(url=URL, token_file=str(path)))
        self.assertEqual(shared_people.search_people('甲甲')['candidates'][0]['reference']['id'], PERSON)
        self.assertTrue(shared_terms.compiled_owners()[0]['rows'])
        self.failure = 'correct'
        self.assertEqual(self.report_ui(), 'pending')
        first = self.requests[-1]
        self.failure = None
        path.unlink()
        self.transport.reset_mock()
        with self.assertRaises(shared_people.SharedPeopleUnavailable):
            shared_people.search_people('甲甲')
        self.assertEqual(shared_terms.compiled_owners()[0]['error'], 'OntologyUnavailable')
        self.assertEqual(source.deliver(), {REF: 'pending'})
        self.transport.assert_not_called()
        self.token = 'rotated-' * 5
        path.write_text(self.token)
        path.chmod(0o600)
        with patch.dict(os.environ, MEMORY_ENGINE_TOKEN=TOKEN):
            self.assertIsNone(source.read())
            self.transport.assert_not_called()
        self.assertEqual(source.deliver(), {REF: 'saved'})
        self.assertEqual(self.requests[-1], first)
        self.assertEqual(source.pending(), [])

    def test_persistent_rejects_incomplete_and_inline_credentials(self):
        for memory in (None, '', {}, dict(url=URL), dict(token_file='/tmp/access'), dict(url=URL, token=TOKEN),
                       dict(url=URL, token_file='relative'), dict(url=URL, token_file='/tmp/access', token=TOKEN)):
            self.persistent(memory)
            self.assertTrue(source.enabled())
            self.assertEqual(source.connectors()['memory_engine'], {})
            self.assertIsNone(source.read())
            with self.assertRaises(shared_people.SharedPeopleUnavailable):
                shared_people.search_people('甲甲')
            with patch.dict(os.environ, MEMORY_ENGINE_URL=URL, MEMORY_ENGINE_TOKEN=TOKEN):
                self.assertEqual(source.read()['origin'], 'memory')
        self.assertEqual(self.transport.call_count, 8)

    def test_assistant_processes_do_not_inherit_credentials(self):
        import asyncio
        import claude_runtime
        import codex_runtime
        with patch.dict(os.environ, MEMORY_ENGINE_TOKEN_FILE='/example/secret'):
            with patch('asyncio.create_subprocess_exec', side_effect=FileNotFoundError) as launch:
                with self.assertRaises(codex_runtime.RuntimeErrorCode):
                    asyncio.run(codex_runtime.CodexRuntime().start())
            for env in (launch.call_args.kwargs['env'], claude_runtime.clean_environment()):
                self.assertNotIn('MEMORY_ENGINE_TOKEN', env)
                self.assertNotIn('MEMORY_ENGINE_TOKEN_FILE', env)

    def test_long_reference_keeps_full_evidence_but_hashes_request_id(self):
        import hashlib
        session = 's' * 180
        ref = 'zaichang:' + session + '#op-1'
        self.assertEqual(source.report_misrecognition('p1', **dict(CORRECTION, session=session)), 'saved')
        sent = self.requests[-1]
        self.assertEqual(sent['request_id'], 'zaichang:' + hashlib.sha256(ref.encode()).hexdigest())
        self.assertEqual(sent['args']['correction']['evidence'][0]['ref'], ref)
