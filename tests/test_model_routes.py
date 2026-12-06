import assistant_runtime as ar
import asyncio
import unittest
from unittest.mock import AsyncMock
from codex_runtime import CodexRuntime
from tests.test_incremental_overview import MeetingIncrementalOverviewTests
import runtime_config as rc

class RouteTransportTests(unittest.IsolatedAsyncioTestCase):
    async def test_only_new_thread_is_pinned_and_permissions_unchanged(self):
        runtime=CodexRuntime();runtime.request=AsyncMock(return_value={'thread':{'id':'test'}})
        await runtime.start_thread('/tmp',model=rc.model_for('listener'),effort='medium',sandbox='read-only',approval_policy='never')
        sent=runtime.request.await_args.args[1]
        self.assertEqual(sent['model'],rc.model_for('listener'))
        self.assertEqual(sent['config']['model_reasoning_effort'],'medium')
        self.assertEqual(sent['sandbox'],'read-only')
        await runtime.start_turn('existing','existing user selection retained')
        sent=runtime.request.await_args.args[1]
        self.assertNotIn('model',sent);self.assertNotIn('effort',sent)

class PurposeRoutes(MeetingIncrementalOverviewTests):
    async def test_overview_goes_to_bailian_and_opens_no_codex_thread(self):
        await self.context(1);await self.settle()
        self.assertEqual(self.fake.thread_options,[])
        self.assertEqual(len(self.overview_model.calls),1)
        self.assertEqual(ar.OVERVIEW_MODEL,rc.model_for('overview'))
        self.assertEqual(ar.OVERVIEW_API_URL,rc.DASHSCOPE_CHAT_URL)

class ModelTable(unittest.TestCase):
    LANES={'asr','coarse_audio','overview','title','minutes','translation','listener','work'}

    def test_every_lane_names_a_provider_and_a_model(self):
        self.assertEqual(set(rc.MODEL_ROUTES),self.LANES)
        for lane,route in rc.MODEL_ROUTES.items():
            self.assertEqual(set(route),{'provider','model'},lane)
            self.assertTrue(route['provider'] and route['model'],lane)

    def test_text_jobs_share_one_dashscope_account(self):
        for lane in ('overview','title','minutes','translation'):
            self.assertEqual(rc.MODEL_ROUTES[lane]['provider'],'dashscope',lane)

    def test_swift_table_carries_the_same_lanes_and_models(self):
        import re
        from pathlib import Path
        swift=(Path(rc.__file__).resolve().parent/'native/RuntimeConfiguration.swift').read_text(encoding='utf-8')
        names={'coarseAudio':'coarse_audio'}
        found={names.get(n,n):(p,m) for n,p,m in re.findall(r'static let (\w+)=Route\(provider:"([^"]+)",model:"([^"]+)"\)',swift)}
        self.assertEqual(found,{k:(v['provider'],v['model']) for k,v in rc.MODEL_ROUTES.items()})
        self.assertIn(f'dashScopeHost="{rc.DASHSCOPE_HOST}"',swift)

    def test_recordings_from_any_asr_model_ever_used_still_resume(self):
        self.assertTrue(rc.accepted_asr_model(rc.model_for('asr')))
        self.assertTrue(rc.accepted_asr_model('qwen-audio-3.0-asr-flash-streaming'))
        self.assertFalse(rc.accepted_asr_model('unknown-model'))
        self.assertFalse(rc.accepted_asr_model(None))
