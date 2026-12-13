"""Exercise optional integrations with user-owned temporary source files."""
import asyncio
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import AsyncMock, patch
import runtime_config
import shared_terms
import shared_people
from assistant_runtime import AssistantRuntime
from claude_runtime import ClaudeAcpRuntime
from codex_runtime import CodexRuntime


class ConnectorTests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory();self.addCleanup(tmp.cleanup)
        self.root=Path(tmp.name).resolve()
        env=patch.dict(os.environ, {'ZAICHANG_DATA_ROOT':str(self.root)})
        env.start();self.addCleanup(env.stop)
        self.path=self.root/'connectors.json'

    def write(self, value):
        self.path.write_text(json.dumps(value,ensure_ascii=False))

    def fixture(self):
        project=self.root/'projects'/'demo';project.mkdir(parents=True)
        (project/'实体与术语.md').write_text('正文里不能读取人名。\n## 转写词表\n- 项目甲｜甲产品｜误写甲\n## 其他\n- 不读取\n')
        general=self.root/'general.md';general.write_text('## 转写词表\n- 通用词｜通用别名｜通用误写\n')
        people=self.root/'people.md';people.write_text('## 转写词表\n- 张三｜小张｜误写姓名\n')
        master=self.root/'projects/公司资料/内部人员与长期协作方.md';master.parent.mkdir()
        master.write_text('## 人员\n- **合成甲（Alpha / 共用别名）：** 示例角色。\n')
        return {'schema':1,'project_roots':[str(project.parent)],'general_terms':str(general),
                'people_terms':str(people),'people_loader':str(Path('tests/fixtures/people_loader.py').resolve()),
                'archive':{'url':'http://127.0.0.1:18766','app_id':'example-archive'},'context_hint':'资料以项目上下文为准。'},project

    def test_missing_malformed_and_unsupported_config_are_inert(self):
        for raw in (None,'{bad','[]','{"schema":2}','{"schema":true}'):
            if raw is not None:self.path.write_text(raw)
            self.assertEqual(runtime_config.connectors(),{})
            self.assertEqual(shared_terms.compiled_owners(),[])
            self.assertEqual(shared_people.search_people('张三')['candidates'],[])
            self.assertEqual(runtime_config.context_guidance(),'')

    def test_all_connectors_work(self):
        config,project=self.fixture();self.write(config)
        for _ in (1,):
            with self.subTest():
                rows,_=shared_terms.cleanup_terms(project)
                self.assertEqual([r['layer'] for r in rows],['project','people','general'])
                self.assertEqual([r['misheard'] for r in rows],[['误写甲'],[],[]])
                self.assertEqual(shared_terms.detect_project('项目甲项目甲项目甲'),project)
                self.assertEqual(len(shared_people.search_people('Alpha')['candidates']),1)
                self.assertEqual(runtime_config.connectors()['archive'],config['archive'])
                for kind in ('chat',):
                    prompt=AssistantRuntime._listener_prompt()
                    self.assertIn(config['context_hint'],prompt)
                    self.assertIn(str(project.parent),prompt)
                self.assertNotIn(config['context_hint'],AssistantRuntime._overview_prompt(None, {}))

    def test_multiline_guidance_stays_current_and_out_of_meeting_evidence(self):
        config = dict(schema=1, project_roots=[str(self.root / 'docs')],
                      context_hint='先看项目摘要。\n附件仅作背景。\n资料缺失时说明。')
        self.write(config)
        prompts = (AssistantRuntime._listener_prompt, AssistantRuntime._request_prompt, AssistantRuntime._worker_prompt)
        before = [prompt() for prompt in prompts]
        overview = AssistantRuntime._overview_prompt(None, {})
        previous = config['context_hint']
        current = '先看项目摘要，再看已确认的进度。\n附件仅作背景。\n资料缺失时说明哪一项待核对。'
        config['context_hint'] = current
        self.write(config)
        expected = [text.replace(previous, current) for text in before]
        self.assertTrue(all(text.count(current) == 1 for text in expected))
        self.assertEqual([prompt() for prompt in prompts], expected)
        # A valid, incomplete, or temporarily unavailable central service must not rewrite user guidance.
        for connection in ({'url': 'http://127.0.0.1:8766/api/memory', 'token_file': str(self.root / 'credentials')}, {}):
            self.write(dict(config, memory_engine=connection))
            self.assertTrue(runtime_config.memory_configured())
            self.assertEqual([prompt() for prompt in prompts], expected)
            self.assertEqual(AssistantRuntime._overview_prompt(None, {}), overview)
        self.assertNotIn(previous, overview)
        self.path.unlink()
        self.assertTrue(all(current not in prompt() for prompt in prompts))

    def test_guidance_reaches_both_provider_protocols_without_service_secrets(self):
        hint = '示例项目先读进度。\n原文单独核对。\n暂缺资料时说明。'
        credential = str(self.root / 'private-token-file')
        endpoint = 'http://127.0.0.1:8766/api/memory'
        self.write(dict(schema=1, context_hint=hint, memory_engine=dict(url=endpoint, token_file=credential)))

        async def verify():
            codex, claude = CodexRuntime(), ClaudeAcpRuntime()
            codex.request = AsyncMock(return_value={'thread': {'id': 'fixture'}})
            claude.request = AsyncMock(return_value={'sessionId': 'fixture'})
            for prompt, lane in ((AssistantRuntime._listener_prompt, 'listener'),
                                 (AssistantRuntime._request_prompt, 'work'),
                                 (AssistantRuntime._worker_prompt, 'work')):
                instructions = prompt()
                await codex.start_thread(str(self.root), developer_instructions=instructions)
                await claude.start_thread(str(self.root), lane=lane, developer_instructions=instructions)
                first = codex.request.await_args.args[1]
                second = claude.request.await_args.args[1]
                self.assertEqual(first['developerInstructions'], instructions)
                self.assertEqual(second['_meta']['systemPrompt'],
                                 instructions if lane == 'listener' else {'append': instructions})
                for payload in first, second:
                    encoded = json.dumps(payload, ensure_ascii=False)
                    self.assertNotIn(credential, encoded)
                    self.assertNotIn(endpoint, encoded)
                    self.assertEqual(encoded.count(json.dumps(hint, ensure_ascii=False)[1:-1]), 1)
        asyncio.run(verify())

    def test_removing_configuration_invalidates_cached_terms(self):
        config,project=self.fixture();self.write(config)
        self.assertTrue(shared_terms.compiled_owners())
        self.path.unlink()
        self.assertEqual(shared_terms.compiled_owners(),[])
        self.assertEqual(shared_terms.project_rows(project),[])

    def test_nearest_project_only_and_no_outside_owner(self):
        config,project=self.fixture();self.write(config)
        child=project/'nested';child.mkdir()
        (child/'实体与术语.md').write_text('## 转写词表\n- 子项目｜｜子误写\n')
        rows=shared_terms.project_rows(child)
        self.assertEqual([r['term'] for r in rows if r['layer']=='project'],['子项目'])
        self.assertFalse(any(r['layer']=='project' for r in shared_terms.project_rows(self.root)))

    def test_terms_duplicate_merge_and_malformed_owner(self):
        config,project=self.fixture();self.write(config)
        owner=project/'实体与术语.md'
        owner.write_text('## 转写词表\n- 项目甲｜甲一\n- 项目甲｜甲二\n')
        self.assertEqual(shared_terms.project_rows(project)[0]['aliases'],['甲一','甲二'])
        owner.write_text('## 转写词表\n- 一｜二｜三｜四\n')
        shared_terms.compiled_owners(max_age=-1)
        self.assertFalse(any(r['layer']=='project' for r in shared_terms.project_rows(project)))

    def test_invalid_optional_values_do_not_enable_integrations(self):
        self.write({'schema':1,'project_roots':['relative','/tmp/../wrong',9], 'people_loader':False,
                    'context_hint':[], 'archive':{'url':'file:///tmp/service','app_id':'sample'}})
        config=runtime_config.connectors()
        self.assertEqual(config,{'schema':1,'project_roots':[]})

    def test_optional_bridge_parameters_are_paths_only(self):
        self.write({'schema':1,'agent_bridge':{'tunnel_id':'example-tunnel','key_file':str(self.root/'not-read.env'),'mcp_server':str(self.root/'server.py')}})
        self.assertEqual(runtime_config.connectors()['agent_bridge']['tunnel_id'],'example-tunnel')
        self.assertFalse((self.root/'not-read.env').exists())

    def test_connector_template_contract(self):
        config,project=self.fixture()
        self.write(config)
        self.assertEqual(shared_terms.term_guide(project),['项目甲（也称甲产品）；常被误识为误写甲','张三（也称小张）','通用词（也称通用别名）'])
        self.assertEqual(shared_people.search_people('Alpha')['candidates'][0]['reference']['name'],'合成甲')


if __name__=='__main__':unittest.main()
