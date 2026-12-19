"""Merge the meeting app's own recording of the same meeting into a 在场 meeting.

When a call is also recorded by the meeting app (for example Tencent Meeting cloud
recording), there are two originals of one meeting. This keeps one: 在场's own
transcript stays the original wherever 在场 heard the speech; the other
transcript only fills what 在场 did not hear (before 在场 started, or while a
microphone was lost), and every line it adds says which account spoke it.

The two are cross-checked first: the clock offset between them is estimated from
the words themselves, each 在场 line is matched against the account that said it,
and the agreement is reported. Where one account clearly maps to one 在场 voice,
and the caller has confirmed who that account is, the voice is named so 在场 can
learn it. An account heard as several voices (a room sharing one login) is never
named from the account alone.

    python3 companion_transcript.py plan --session S --tencent tmeet.json --base 2026-01-02T09:55:28+08:00 \\
        [--people people.json] --out DIR
    python3 companion_transcript.py apply DIR        # 在场 must be quit; backs up first
    python3 companion_transcript.py rollback DIR

`plan` reads only. `people.json` maps an account display name to a confirmed person
name ({"account": "person"}); accounts missing from it are never named.
"""
from __future__ import annotations

import argparse
import audio_chunks
import collections
import datetime as dt
import difflib
import json
import os
import re
import shutil
import subprocess
import sys
import uuid
from pathlib import Path

RUNTIME = Path('/Applications/在场.app/Contents/Resources/Runtime/meeting_context.py')
CACHE = Path.home() / 'Library/Application Support/ZaichangStandalone/SessionCache'
UNNAMED = re.compile(r'^(发言人 \d+|待确认|多人重叠|多人同时发言|句内说话人变化|说话人未知|未识别.*)$')
NEAR = 4.0            # seconds of context either side when comparing text
COVERED, UNSURE = 0.5, 0.25
CLEAN_SHARE, CLEAN_SECONDS = 0.8, 20.0


def norm(text: str) -> str:
    return re.sub(r'[\W_]+', '', text.lower())


def matched_share(text: str, against: str) -> float:
    """Share of `text` (characters, runs of 2+) found in order inside `against`."""
    a, b = norm(text), norm(against)
    if not a or not b:
        return 0.0
    blocks = difflib.SequenceMatcher(None, a, b, autojunk=False).get_matching_blocks()
    return sum(x.size for x in blocks if x.size >= 2) / len(a)


def stamp(value: str) -> float:
    return dt.datetime.fromisoformat(value).timestamp()


def clock(unix: float) -> str:
    return dt.datetime.fromtimestamp(unix, dt.timezone(dt.timedelta(hours=8))).strftime('%H:%M:%S')


# ---------------------------------------------------------------- inputs

def read_turns(session: str, runtime: Path = RUNTIME) -> tuple[dict, list[dict]]:
    """Every projected turn of a meeting through 在场's own read-only reader."""
    turns, offset, meta = [], 0, None
    while True:
        out = subprocess.run([sys.executable, str(runtime), 'read', '--session', session,
                              '--offset', str(offset), '--limit', '120'],
                             capture_output=True, text=True, check=True).stdout
        page = json.loads(out)
        if page.get('status') not in {'ok', 'recording_only'}:
            raise SystemExit(f'在场 读取失败：{page.get("status")}')
        meta = meta or page['meeting']
        for segment in page.get('segments', []):
            for turn in segment['turns']:
                if not turn.get('final') or not turn.get('text', '').strip() or not turn.get('absolute_start'):
                    continue
                turns.append({'id': turn['id'], 'parent': turn['parent'], 'text': turn['text'],
                              'speaker': turn.get('speaker') or '', 'origin': turn.get('speaker_name_origin'),
                              'source': turn.get('source') or '', 'start': turn['start'], 'end': turn['end'],
                              'abs_s': stamp(turn['absolute_start']), 'abs_e': stamp(turn['absolute_end'])})
        following = page.get('next_offset')
        if following is None or following == offset or not page.get('coverage', {}).get('truncated'):
            break
        offset = following
    return meta, sorted(turns, key=lambda t: t['abs_s'])


def tencent_sentences(path: Path) -> list[dict]:
    """Sentences of a `tmeet record transcript-get` export: offsets in seconds, account per paragraph."""
    data = json.loads(path.read_text())
    paragraphs = data.get('paragraphs') or data['data']['minutes']['paragraphs']

    def seconds(value: str) -> int:
        parts = [int(x) for x in value.split(':')]
        return parts[0] * 60 + parts[1] if len(parts) == 2 else parts[0] * 3600 + parts[1] * 60 + parts[2]
    rows = []
    for paragraph in paragraphs:
        account = (paragraph.get('speaker') or {}).get('user_name') or ''
        for sentence in paragraph['sentences']:
            text = ''.join(w['text'] for w in sentence['words']).strip()
            if text:
                rows.append({'id': f"{paragraph['pid']}-{sentence['sid']}", 'account': account, 'text': text,
                             'offset_s': seconds(sentence['start_time']),
                             'offset_e': seconds(sentence['end_time']) + 0.999})
    return rows


# ---------------------------------------------------------------- cross-check

def place(external: list[dict], base: float, shift: float) -> list[dict]:
    return [{**e, 'abs_s': base + shift + e['offset_s'], 'abs_e': base + shift + e['offset_e']} for e in external]


def nearby(items, start, end, pad=NEAR):
    return [x for x in items if x['abs_e'] > start - pad and x['abs_s'] < end + pad]


def spans(rows, gap=180.0, pad=5.0) -> list[tuple[float, float]]:
    """Stretches in which an input produced lines, bridging pauses up to `gap` seconds."""
    out = []
    for r in sorted(rows, key=lambda r: r['abs_s']):
        if out and r['abs_s'] - out[-1][1] <= gap:
            out[-1][1] = max(out[-1][1], r['abs_e'])
        else:
            out.append([r['abs_s'], r['abs_e']])
    return [(a - pad, b + pad) for a, b in out]


def within(e, intervals) -> bool:
    middle = (e['abs_s'] + e['abs_e']) / 2
    return any(a <= middle <= b for a, b in intervals)


def estimate_shift(turns, external, base, span=120.0) -> float:
    """Clock offset that makes the two transcripts agree best on their words."""
    sample = [t for t in turns if len(norm(t['text'])) >= 6][::max(1, len(turns) // 300)]

    def score(shift):
        placed = place(external, base, shift)
        return sum(matched_share(t['text'], ''.join(e['text'] for e in nearby(placed, t['abs_s'], t['abs_e'], 1.0)))
                   for t in sample)
    coarse = max((score(s), s) for s in range(int(-span), int(span) + 1))[1]
    return max((score(coarse + s / 4), coarse + s / 4) for s in range(-8, 9))[1]


def attribute(turn, placed) -> tuple[str | None, float, dict]:
    """The account whose nearby words make up this 在场 line, when one clearly does."""
    by = collections.defaultdict(str)
    for e in nearby(placed, turn['abs_s'], turn['abs_e']):
        by[e['account']] += e['text']
    shares = {a: matched_share(turn['text'], text) for a, text in by.items()}
    if not shares:
        return None, 0.0, shares
    best, value = max(shares.items(), key=lambda x: x[1])
    second = sorted(shares.values())[-2] if len(shares) > 1 else 0.0
    return (best if value >= 0.6 and value - second >= 0.3 else None), value, shares


def cross_check(turns, external, base, shift=None) -> dict:
    shift = estimate_shift(turns, external, base) if shift is None else shift
    placed = place(external, base, shift)
    for t in turns:
        t['account'], t['share'], _ = attribute(t, placed)
    heard_by = collections.defaultdict(list)          # account -> attributed 在场 turns
    for t in turns:
        if t['account']:
            heard_by[t['account']].append(t)
    # Which 在场 input hears each account (the room microphone, or the meeting app),
    # and when that input was actually producing a transcript.
    side = {a: collections.Counter(t['source'] for t in rows).most_common(1)[0][0] for a, rows in heard_by.items()}
    active = {source: spans([t for t in turns if t['source'] == source]) for source in {t['source'] for t in turns}}
    everywhere = spans(turns)
    for e in placed:
        around = nearby(turns, e['abs_s'], e['abs_e'])
        e['match'] = matched_share(e['text'], ''.join(t['text'] for t in around))
        same_side = any(t['account'] == e['account'] for t in around)
        listening = within(e, active[side[e['account']]] if e['account'] in side else everywhere)
        # 在场 is the original wherever it was listening to this speaker's side: a
        # differently worded line there is a transcription difference, not a gap.
        e['covered'] = listening or e['match'] >= COVERED or (e['match'] >= UNSURE and same_side)
        e['differs'] = listening and e['match'] < UNSURE
    return {'shift': shift, 'placed': placed, 'turns': turns, 'heard_by': heard_by}


def voices(turns) -> dict:
    """Per 在场 voice (speaker label), seconds attributed to each account."""
    table = collections.defaultdict(collections.Counter)
    total = collections.Counter()
    for t in turns:
        if t['speaker'] in {'待确认', '多人重叠', '多人同时发言', '句内说话人变化', '说话人未知'}:
            continue
        seconds = max(0.0, t['abs_e'] - t['abs_s'])
        total[t['speaker']] += seconds
        if t['account']:
            table[t['speaker']][t['account']] += seconds
    return {'table': table, 'total': total}


# ---------------------------------------------------------------- voices

SR = 16000
CAMPP = RUNTIME.parent / 'native/local-embedding-install/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx'
SAME_VOICE, OTHER_VOICE = 0.7, 0.5


def _fbank(x):
    import numpy as np
    n = 1 + (len(x) - 400) // 160
    if n < 10:
        return None
    if not hasattr(_fbank, 'bank'):
        mel = lambda f: 1127.0 * np.log(1 + f / 700.0)
        centers = np.linspace(mel(20.0), mel(8000.0), 82)
        freqs = mel(np.arange(257) * SR / 512)
        bank = np.zeros((80, 257))
        for m in range(80):
            lo, c, hi = centers[m], centers[m + 1], centers[m + 2]
            bank[m] = np.maximum(0, np.minimum((freqs - lo) / (c - lo), (hi - freqs) / (hi - c)))
        _fbank.bank = bank
        _fbank.window = (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 399)) ** 0.85
    f = x[np.arange(400)[None, :] + 160 * np.arange(n)[:, None]].astype(np.float64)
    f -= f.mean(axis=1, keepdims=True)
    f = np.concatenate([f[:, :1] * 0.03, f[:, 1:] - 0.97 * f[:, :-1]], axis=1) * _fbank.window
    feat = np.log(np.maximum((np.abs(np.fft.rfft(f, 512)) ** 2) @ _fbank.bank.T, np.finfo(float).eps))
    return (feat - feat.mean(axis=0)).astype(np.float32)


class VoiceProbe:
    """Speaker embeddings of 在场's own saved audio (CAM++ bundled with 在场), read-only."""
    def __init__(self, directory: Path):
        import numpy as np
        import onnxruntime as ort
        self.np, self.directory = np, directory
        self.model = ort.InferenceSession(str(CAMPP))
        origin = json.loads((directory / 'meeting.json').read_text())['capture_origin_uptime']
        self.track_of, self.offset, self.manifest = {}, {}, {}
        for file in directory.glob('*-transcript.jsonl'):
            track = file.name.removesuffix('-transcript.jsonl')
            for line in file.read_text().splitlines():
                try:
                    segment = json.loads(line).get('segment_id')
                except ValueError:
                    continue
                if segment:
                    self.track_of[segment] = track
            manifest = json.loads((directory / f'{track}-manifest.json').read_text())
            self.manifest[track] = sorted(manifest['chunks'], key=lambda c: c['start_sample'])
            self.offset[track] = manifest.get('origin_uptime', origin) - origin

    def _audio(self, track, a, b):
        np = self.np
        s0, s1, out = int(a * SR), int(b * SR), []
        for c in self.manifest[track]:
            cs = c['start_sample']; ce = cs + c['bytes'] // 2
            if ce <= s0 or cs >= s1:
                continue
            data = np.frombuffer(audio_chunks.read_chunk(self.directory / f"{track}-{c['index']:06d}.pcm"), dtype='<i2')
            out.append(data[max(0, s0 - cs):min(len(data), s1 - cs)])
        return np.concatenate(out).astype(np.float32) / 32768.0 if out else np.zeros(0, np.float32)

    def centroid(self, turns, limit=24):
        np, vectors = self.np, []
        for t in turns:
            track = self.track_of.get(t['parent'])
            if not track or t['end'] - t['start'] < 3:
                continue
            a, b = t['start'] - self.offset[track], t['end'] - self.offset[track]
            while a + 3 <= b + 0.01 and len(vectors) < limit:
                feat = _fbank(self._audio(track, a, a + 3))
                if feat is not None:
                    v = self.model.run(None, {'x': feat[None]})[0][0]
                    vectors.append(v / np.linalg.norm(v))
                a += 3
        if len(vectors) < 3:
            return None
        mean = np.mean(vectors, 0)
        return mean / np.linalg.norm(mean)

    def similarity(self, turns, voice_list, account) -> float | None:
        """Lowest voice-to-voice similarity among an account's voices (1.0 = identical)."""
        cents = [self.centroid([t for t in turns if t['speaker'] == v and t['account'] == account and t['share'] >= 0.85])
                 for v in voice_list]
        if any(c is None for c in cents):
            return None
        return min(float(a @ b) for i, a in enumerate(cents) for b in cents[i + 1:])


def concurrent(turns, voice_list, account, slack=30.0) -> bool:
    """Do two voices of one account take turns within the same stretch? Voices that
    follow one another (在场 restarted a capture, or numbered one person twice in two
    halves) are one person; voices interleaved in time are a room sharing a login."""
    spans = []
    for voice in voice_list:
        times = [(t['abs_s'], t['abs_e']) for t in turns if t['speaker'] == voice and t['account'] == account]
        times.sort()
        spans.append((times[0][0], times[-1][1]) if times else None)
    spans = [x for x in spans if x]
    return any(a[0] < b[1] - slack and b[0] < a[1] - slack for i, a in enumerate(spans) for b in spans[i + 1:])


def naming(result, people: dict, probe: 'VoiceProbe | None' = None) -> dict:
    """Name a voice from an account only when the account is one voice and the person is confirmed."""
    table, total = voices(result['turns'])['table'], voices(result['turns'])['total']
    clean = {}                                         # voice -> account
    for voice, accounts in table.items():
        attributed = sum(accounts.values())
        account, seconds = accounts.most_common(1)[0]
        if seconds >= CLEAN_SECONDS and seconds / attributed >= CLEAN_SHARE and attributed / max(total[voice], 1) >= 0.4:
            clean[voice] = account
    by_account = collections.defaultdict(list)
    for voice, account in clean.items():
        by_account[account].append(voice)
    decisions, sentences, confirmations = [], {}, []
    for account, voice_list in sorted(by_account.items()):
        person = people.get(account)
        named_voices = {v for v in voice_list if not UNNAMED.match(v)}
        voice_check = None
        if len(voice_list) > 1 and not (len(named_voices) == 1 and named_voices == set(voice_list)) \
                and concurrent(result['turns'], voice_list, account):
            # Interleaved voices: 在场 numbering one person twice, or a room on one login.
            # Only the voices themselves can tell; without a clear answer, name no one.
            voice_check = probe.similarity(result['turns'], voice_list, account) if probe else None
            if voice_check is None or voice_check < SAME_VOICE:
                why = ('同一账号在同一时段交替出现多个声音，' + (
                    f'声音相似度 {voice_check:.2f}，是不同的人：一个账号多人共用' if voice_check is not None and voice_check <= OTHER_VOICE
                    else '无法确认是否同一人') + '；不按账号命名')
                decisions.append({'account': account, 'voices': voice_list, 'action': 'skip', 'why': why,
                                  'voice_similarity': voice_check})
                continue
        if not person:
            decisions.append({'account': account, 'voices': voice_list, 'action': 'skip', 'why': '账号对应的人未经确认'})
            continue
        other = sorted(v for v in named_voices if v != person)
        if other:
            decisions.append({'account': account, 'voices': voice_list, 'action': 'skip',
                              'why': f'在场已认出「{"、".join(other)}」，与账号确认的「{person}」不一致，留给人工'})
            continue
        agree = bool(named_voices)
        turns = [t for t in result['turns'] if t['speaker'] in voice_list and t['account'] in (None, account)]
        for t in turns:
            if t['speaker'] != person:
                sentences[t['id']] = person
        strong = [t['id'] for t in turns if t['account'] == account and t['share'] >= 0.85 and t['abs_e'] - t['abs_s'] >= 2.0][:64]
        if strong:
            confirmations.append({'name': person, 'segmentIDs': sorted(strong)})
        decisions.append({'account': account, 'voices': voice_list, 'person': person, 'voice_similarity': voice_check,
                          'action': 'agree' if agree and named_voices == set(voice_list) else 'name', 'lines': len(turns), 'learn_samples': len(strong)})
    return {'decisions': decisions, 'sentences': sentences, 'confirmations': confirmations,
            'voices': {v: dict(c) for v, c in table.items()}}


# ---------------------------------------------------------------- plan / apply

def companion_rows(result, anchor: float, origin: str) -> tuple[list[dict], list[dict]]:
    """Lines only the other recording heard: (during 在场's recording, before it started)."""
    during, before = [], []
    for e in result['placed']:
        if e['covered']:
            continue
        start, end = e['abs_s'] - anchor, e['abs_e'] - anchor
        row = {'id': e['id'], 'text': e['text'], 'account': e['account'], 'origin': origin,
               'start': round(start, 3), 'end': round(end, 3), 'absolute_start': clock(e['abs_s'])}
        (during if start >= 0 else before).append(row)
    return during, before


def cache_dir(session: str) -> Path:
    hits = [d for d in CACHE.iterdir() if (d / 'meeting.json').is_file()
            and json.loads((d / 'meeting.json').read_text()).get('session') == session]
    if len(hits) != 1:
        raise SystemExit(f'找不到会议缓存：{session}')
    return hits[0]


def plan(args) -> None:
    meta, turns = read_turns(args.session)
    external = tencent_sentences(Path(args.tencent))
    result = cross_check(turns, external, stamp(args.base))
    directory = cache_dir(args.session)
    anchor = json.loads((directory / 'meeting.json').read_text())['absolute_clock']['anchors'][0]['unix_time']
    during, before = companion_rows(result, anchor, args.origin)
    people = json.loads(Path(args.people).read_text()) if args.people else {}
    try:
        probe = VoiceProbe(directory)
    except Exception as error:   # numpy/onnxruntime missing: stay conservative
        print('声音比对不可用：', error, file=sys.stderr)
        probe = None
    names = naming(result, people, probe)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    matched = [t for t in turns if t['account']]
    placed = result['placed']
    summary = {
        'session': args.session, 'cache': directory.name, 'title': meta.get('title'),
        'clock_shift_seconds': result['shift'],
        'zaichang_lines': len(turns), 'zaichang_lines_matched_to_account': len(matched),
        'external_sentences': len(placed), 'external_covered_by_zaichang': sum(e['covered'] for e in placed),
        'added_during': len(during), 'added_before_start': len(before),
        'added_by_account': dict(collections.Counter(r['account'] for r in during + before)),
        'naming': names['decisions'], 'voices': names['voices'],
    }
    (out / 'plan.json').write_text(json.dumps({**summary, 'companion': during, 'prelude': before,
                                               'sentences': names['sentences'],
                                               'confirmations': names['confirmations']},
                                              ensure_ascii=False, indent=1))
    (out / '核对报告.md').write_text(report(summary, result, during, before), encoding='utf-8')
    print(json.dumps(summary, ensure_ascii=False, indent=1))


def report(summary, result, during, before) -> str:
    lines = [f"# 两份原文核对：{summary['title']}", '',
             f"- 时钟差：腾讯会议比在场 {summary['clock_shift_seconds']:+.1f} 秒（按文字自动对齐）",
             f"- 在场 {summary['zaichang_lines']} 句，其中 {summary['zaichang_lines_matched_to_account']} 句能明确对上腾讯会议账号",
             f"- 腾讯会议 {summary['external_sentences']} 句，其中 {summary['external_covered_by_zaichang']} 句在场已有（保留在场原文）",
             f"- 在场没录到、由腾讯会议补入：录音期间 {len(during)} 句，在场开始前 {len(before)} 句；按账号 {summary['added_by_account']}",
             '', '## 声音与账号', '', '| 在场声音 | 对上的账号（秒） |', '|---|---|']
    for voice, accounts in sorted(summary['voices'].items()):
        lines.append(f"| {voice} | " + '、'.join(f"{a} {s:.0f}" for a, s in sorted(accounts.items(), key=lambda x: -x[1])) + ' |')
    lines += ['', '## 命名与声纹学习', '']
    for d in summary['naming']:
        if d['action'] == 'skip':
            lines.append(f"- {d['account']}（{'、'.join(d['voices'])}）：不命名。{d['why']}")
        else:
            verb = '与在场声纹一致' if d['action'] == 'agree' else f"命名为 {d['person']}"
            same = f"（声音相似度 {d['voice_similarity']:.2f}，同一人被分成了 {len(d['voices'])} 个编号）" if d.get('voice_similarity') else ''
            lines.append(f"- {d['account']} → {'、'.join(d['voices'])}：{verb}{same}，{d['lines']} 句；声纹学习样本 {d['learn_samples']} 段")
    differs = [e for e in result['placed'] if e.get('differs')]
    if differs:
        lines += ['', f'## 两份文字差异大的句子（{len(differs)} 句，保留在场原文，供抽查）', '']
        lines += [f"- [{clock(e['abs_s'])}] {e['account']}：{e['text']}（与在场文字重合 {e['match']:.0%}）" for e in differs[:40]]
    lines += ['', '## 补入的句子', '']
    lines += [f"- [{r['absolute_start']}] {r['account']}：{r['text']}" for r in before + during]
    return '\n'.join(lines) + '\n'


def _quit_required():
    if subprocess.run(['pgrep', '-x', 'MeetingAssistant'], capture_output=True).returncode == 0:
        raise SystemExit('在场还开着：先退出在场再写入。')


def apply(args) -> None:
    _quit_required()
    folder = Path(args.dir)
    p = json.loads((folder / 'plan.json').read_text())
    directory = CACHE / p['cache']
    backup = folder / 'backup'
    backup.mkdir(exist_ok=True)
    for name in ('meeting.json', 'session-names.json', 'companion-transcript.jsonl', 'archived-preappend.txt'):
        if (directory / name).exists() and not (backup / name).exists():
            shutil.copy2(directory / name, backup / name)
    (backup / 'present.json').write_text(json.dumps(
        [n for n in ('companion-transcript.jsonl', 'archived-preappend.txt') if (directory / n).exists()]))
    def write(path: Path, data: str):
        tmp = path.with_suffix(path.suffix + '.tmp')
        tmp.write_text(data, encoding='utf-8'); os.chmod(tmp, 0o600); os.replace(tmp, path)
    if p['companion']:
        write(directory / 'companion-transcript.jsonl',
              ''.join(json.dumps(r, ensure_ascii=False) + '\n' for r in p['companion']))
    if p['prelude']:
        meeting = json.loads((directory / 'meeting.json').read_text())
        if (directory / 'archived-preappend.txt').exists() or meeting.get('archive_only_before_append'):
            raise SystemExit('这场会已有开头原文，未自动合并开头补入部分。')
        origin = p['prelude'][0].get('origin', '外部会议录制')
        text = f"（{origin}：在场开始录音前）\n" + '\n'.join(
            f"[{r['absolute_start']}] {r['account']}（会议账号）：{r['text']}" for r in p['prelude'])
        write(directory / 'archived-preappend.txt', text + '\n')
        meeting['archive_only_before_append'] = True
        write(directory / 'meeting.json', json.dumps(meeting, ensure_ascii=False, sort_keys=True, separators=(',', ':')))
    if p['sentences'] or p['confirmations']:
        names = json.loads((directory / 'session-names.json').read_text())
        session = names['session']
        sentences = names.get('sentences') or {}
        added = sum(1 for k in p['sentences'] if k not in sentences)
        for k, v in p['sentences'].items():
            sentences.setdefault(k, v)          # never overwrite a line someone named by hand
        names['sentences'] = sentences
        now = dt.datetime.now(dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        names['voiceConfirmations'] = (names.get('voiceConfirmations') or []) + [
            {'id': str(uuid.uuid4()).upper(), 'session': session, 'name': c['name'],
             'segmentIDs': c['segmentIDs'], 'createdAt': now} for c in p['confirmations']]
        write(directory / 'session-names.json', json.dumps(names, ensure_ascii=False, sort_keys=True))
        print('命名', added, '句；学习样本', sum(len(c['segmentIDs']) for c in p['confirmations']), '段')
    print('补入', len(p['companion']), '句（录音期间）', len(p['prelude']), '句（开始前）')


def rollback(args) -> None:
    _quit_required()
    folder = Path(args.dir)
    p = json.loads((folder / 'plan.json').read_text())
    directory, backup = CACHE / p['cache'], folder / 'backup'
    present = set(json.loads((backup / 'present.json').read_text()))
    for name in ('companion-transcript.jsonl', 'archived-preappend.txt'):
        if name not in present:
            (directory / name).unlink(missing_ok=True)
    for name in ('meeting.json', 'session-names.json', 'companion-transcript.jsonl', 'archived-preappend.txt'):
        if (backup / name).exists():
            shutil.copy2(backup / name, directory / name)
    print('已还原')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('plan')
    p.add_argument('--session', required=True)
    p.add_argument('--tencent', required=True, help='tmeet record transcript-get export (all paragraphs)')
    p.add_argument('--base', required=True, help='absolute time of the export offsets 00:00 (ISO 8601)')
    p.add_argument('--people', help='JSON {account: confirmed person name}')
    p.add_argument('--origin', default='腾讯会议录制')
    p.add_argument('--out', required=True)
    for name in ('apply', 'rollback'):
        sub.add_parser(name).add_argument('dir')
    args = parser.parse_args()
    {'plan': plan, 'apply': apply, 'rollback': rollback}[args.command](args)


if __name__ == '__main__':
    main()
