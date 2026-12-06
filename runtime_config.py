"""Data-root contract inherited by all Python workers. There is one app, so one data directory."""
import os
import re
from pathlib import Path


def data_root(environment=None):
    env = os.environ if environment is None else environment
    value = env.get('ZAICHANG_DATA_ROOT', '')
    if value and Path(value).is_absolute() and '..' not in Path(value).parts:
        return Path(value)
    if value and '/' not in value and value not in {'.', '..'}:
        return Path.home() / 'Library/Application Support' / value
    return Path.home() / 'Library/Application Support/ZaichangStandalone'


# Every model 在场 calls, one line per job: swapping a model or vendor is an edit here (and in
# native/RuntimeConfiguration.swift, which carries the same lanes for the Swift side).
DASHSCOPE_HOST = 'dashscope.aliyuncs.com'
DASHSCOPE_CHAT_URL = f'https://{DASHSCOPE_HOST}/compatible-mode/v1/chat/completions'
MODEL_ROUTES = {
    'asr':          {'provider': 'dashscope', 'model': 'qwen-audio-3.0-asr-flash-streaming'},
    'coarse_audio': {'provider': 'dashscope', 'model': 'qwen3.8-omni-flash'},
    'overview':     {'provider': 'dashscope', 'model': 'deepseek-v4.1-flash'},
    'title':        {'provider': 'dashscope', 'model': 'deepseek-v4.1-flash'},
    'minutes':      {'provider': 'dashscope', 'model': 'deepseek-v4.1-flash'},
    'translation':  {'provider': 'dashscope', 'model': 'deepseek-v4.1-flash'},
    'listener':     {'provider': 'codex', 'model': 'gpt-6.1-terra'},
    'work':         {'provider': 'codex', 'model': 'gpt-6.1-terra'},
}
# Recordings remember the ASR model they were made with. Every model ever used for live ASR stays listed so
# recordings made under it still recover and resume after the asr lane changes.
PREVIOUS_ASR_MODELS = ('qwen-audio-3.0-asr-flash-streaming',)


# Only the assistant's lanes can be changed by the user, and only between the agents that can run them.
# Claude is never picked by 在场 itself: it runs only when the user's own connectors.json names it.
ASSISTANT_LANES = ('listener', 'work')
ASSISTANT_PROVIDERS = ('codex', 'claude')


def model_for(lane):
    return MODEL_ROUTES[lane]['model']


def accepted_asr_model(value):
    return value == model_for('asr') or value in PREVIOUS_ASR_MODELS


DEFAULT_ASSISTANT_NAME = '小满'


def assistant_name():
    """The name the user gave the assistant (assistant-profile.json), or the default."""
    import json
    try:
        path = data_root() / 'assistant-profile.json'
        if path.stat().st_size > 4096:
            return DEFAULT_ASSISTANT_NAME
        value = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return DEFAULT_ASSISTANT_NAME
    if not isinstance(value, dict) or type(value.get('schema')) is not int or value['schema'] != 1:
        return DEFAULT_ASSISTANT_NAME
    name = value.get('name')
    name = name.strip() if isinstance(name, str) else ''
    if not name or len(name) > 12 or any(ord(c) < 32 or ord(c) == 127 for c in name):
        return DEFAULT_ASSISTANT_NAME
    return name


MAX_READ_ONLY_MCP_SERVERS = 4
LOOPBACK_HOSTS = ('127.0.0.1', 'localhost', '::1')


def loopback_url(value):
    """An http URL on this Mac only (no credentials, query or fragment), or None."""
    from urllib.parse import urlsplit
    if not isinstance(value, str) or len(value) > 512 or any(ord(c) <= 32 for c in value):
        return None
    try:
        url = urlsplit(value)
        url.port
    except ValueError:
        return None
    if (url.scheme != 'http' or url.hostname not in LOOPBACK_HOSTS or url.username or url.password
            or url.query or url.fragment):
        return None
    return value.rstrip('/')


# Optional integration configuration is user-owned, never bundled with the app.
def connectors():
    import json
    from urllib.parse import urlsplit
    try:
        path = data_root() / 'connectors.json'
        if path.stat().st_size > 65536:
            return {}
        value = json.loads(path.read_text(encoding='utf-8'))
        if not isinstance(value, dict) or type(value.get('schema')) is not int or value['schema'] != 1:
            return {}
    except (OSError, ValueError):
        return {}
    result = {'schema': 1}
    def path_value(value):
        if not isinstance(value, str) or not value.strip() or any(ord(c) < 32 for c in value):
            return None
        try:
            path = Path(value).expanduser()
        except (RuntimeError, OSError, ValueError):
            return None
        return str(path) if path.is_absolute() and '..' not in path.parts else None
    roots = value.get('project_roots', [])
    result['project_roots'] = list(dict.fromkeys(p for v in roots if (p := path_value(v)))) if isinstance(roots, list) else []
    for key in ('general_terms', 'people_terms', 'people_loader'):
        if path := path_value(value.get(key)):
            result[key] = path
    hint = value.get('context_hint')
    if isinstance(hint, str) and hint.strip():
        result['context_hint'] = hint.strip()[:16000]
    work_model = value.get('codex_work_model')
    if isinstance(work_model, str) and re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}', work_model):
        result['codex_work_model'] = work_model
    routes = value.get('model_routes')
    if isinstance(routes, dict):
        chosen = {}
        for lane in ASSISTANT_LANES:
            route = routes.get(lane)
            if not isinstance(route, dict) or route.get('provider') not in ASSISTANT_PROVIDERS:
                continue
            model = route.get('model')
            if not (isinstance(model, str) and re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}', model)):
                continue
            entry = {'provider': route['provider'], 'model': model}
            if route['provider'] == 'claude' and (adapter := path_value(route.get('adapter'))):
                entry['adapter'] = adapter
            chosen[lane] = entry
        if chosen:
            result['model_routes'] = chosen
    archive = value.get('archive')
    if isinstance(archive, dict) and isinstance(archive.get('url'), str) and isinstance(archive.get('app_id'), str):
        try:
            url = urlsplit(archive['url'])
            if (url.scheme in ('http', 'https') and url.hostname and not url.username and not url.password
                    and not url.query and not url.fragment and archive['app_id'].strip()):
                result['archive'] = {'url': archive['url'].rstrip('/'), 'app_id': archive['app_id'].strip()}
        except ValueError:
            pass
    ontology = value.get('ontology')
    if isinstance(ontology, str):
        ontology = {'url': ontology}
    if isinstance(ontology, dict) and (url := loopback_url(ontology.get('url'))):
        result['ontology'] = {'url': url}
        if snapshot := path_value(ontology.get('snapshot')):
            result['ontology']['snapshot'] = snapshot
    servers = value.get('read_only_mcp_servers')
    if isinstance(servers, dict):
        # The owner's own read-only lookups (names, projects...), offered to the Claude assistant's every lane.
        # The owner vouches that they only read; each runs as a local stdio command, without a shell.
        chosen = {}
        for name, server in servers.items():
            if len(chosen) >= MAX_READ_ONLY_MCP_SERVERS:
                break
            if not (isinstance(name, str) and re.fullmatch(r'[a-z][a-z0-9_-]{0,31}', name) and name != 'zaichang'
                    and isinstance(server, dict) and (command := path_value(server.get('command')))):
                continue
            args = server.get('args', [])
            if not (isinstance(args, list) and len(args) <= 16 and all(
                    isinstance(a, str) and len(a) <= 1024 and not any(ord(c) < 32 for c in a) for a in args)):
                continue
            chosen[name] = {'command': command, 'args': [str(Path(a).expanduser()) if a.startswith('~/') else a for a in args]}
        if chosen:
            result['read_only_mcp_servers'] = chosen
    bridge = value.get('agent_bridge')
    if isinstance(bridge, dict) and isinstance(bridge.get('tunnel_id'), str) and bridge['tunnel_id'].strip():
        key_file, server = path_value(bridge.get('key_file')), path_value(bridge.get('mcp_server'))
        if key_file and server:
            result['agent_bridge'] = {'tunnel_id':bridge['tunnel_id'].strip(), 'key_file':key_file, 'mcp_server':server}
    return result


def context_guidance():
    config = connectors()
    lines = []
    if config.get('project_roots'):
        lines.append('用户配置的项目资料目录：' + '、'.join(config['project_roots']))
    if config.get('context_hint'):
        lines.append(config['context_hint'])
    return ('\n\n用户配置的资料指引：\n' + '\n'.join(lines)) if lines else ''


def assistant_route(lane, config=None):
    """The listener or work lane: the user's own model_routes entry, else the built-in one.
    An older `codex_work_model` still names the work model while work stays on Codex."""
    config = connectors() if config is None else config
    route = config.get('model_routes', {}).get(lane)
    if route:
        return dict(route)
    route = dict(MODEL_ROUTES[lane])
    if lane == 'work' and route['provider'] == 'codex' and config.get('codex_work_model'):
        route['model'] = config['codex_work_model']
    return route
