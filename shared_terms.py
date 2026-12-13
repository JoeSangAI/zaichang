"""Read-only spelling guides from configured `## 转写词表` owners."""
from __future__ import annotations
import json, os, sys, time, unicodedata
from pathlib import Path
from runtime_config import connectors, memory_configured, memory_environment
sys.dont_write_bytecode = True
HEADING = '## 转写词表'
SEP, ITEM_SEP = '｜', '、'
MAX_ROWS = 400
SKIP_PARTS = {'_archive', 'node_modules', '.runtime', '.git', '__pycache__', '.venv', 'venv'}
_COMPILED = [0.0, None, None]

class TermTableError(ValueError):
    pass


class Row:
    def __init__(self, term: str, aliases: list[str] | None = None, misheard: list[str] | None = None):
        self.term, self.aliases, self.misheard = term, list(aliases or []), list(misheard or [])

    def words(self) -> list[str]:
        return [self.term, *self.aliases]

    def render(self) -> str:
        line = f"- {self.term}"
        if self.aliases or self.misheard:
            line += SEP + ITEM_SEP.join(self.aliases)
        if self.misheard:
            line += SEP + ITEM_SEP.join(self.misheard)
        return line

    def as_dict(self) -> dict:
        return {"term": self.term, "aliases": self.aliases, "misheard": self.misheard}


def valid_word(word: str) -> bool:
    if not isinstance(word, str) or not word or word != word.strip() or len(word) > 64:
        return False
    if any(c in word for c in (SEP, ITEM_SEP, "|", "\n", "[", "]", "`", "*")):
        return False
    if any(unicodedata.category(c).startswith("C") for c in word):
        return False
    return len(word) <= 20 if not word.isascii() else len(word.split()) <= 7


def _items(value: str) -> list[str]:
    return [item.strip() for item in value.split(ITEM_SEP) if item.strip()]


def _section_bounds(lines: list[str]) -> tuple[int, int] | None:
    starts = [i for i, line in enumerate(lines) if line.strip() == HEADING]
    if len(starts) > 1:
        raise TermTableError("duplicate_term_section")
    if not starts:
        return None
    end = next((i for i in range(starts[0] + 1, len(lines)) if lines[i].startswith("#") and not lines[i].startswith("###")), len(lines))
    return starts[0], end


def parse(text: str) -> list[Row]:
    """Rows in file order. Invalid rows raise so that a broken owner is visible."""
    lines = text.splitlines()
    bounds = _section_bounds(lines)
    if bounds is None:
        return []
    rows: list[Row] = []
    seen: dict[str, Row] = {}
    for number, line in enumerate(lines[bounds[0] + 1:bounds[1]], bounds[0] + 2):
        if not line.startswith("- "):
            continue
        parts = line[2:].split(SEP)
        if len(parts) > 3:
            raise TermTableError(f"row_shape:{number}")
        term = parts[0].strip()
        aliases = _items(parts[1]) if len(parts) > 1 else []
        misheard = _items(parts[2]) if len(parts) > 2 else []
        if not all(valid_word(w) for w in [term, *aliases, *misheard]):
            raise TermTableError(f"invalid_word:{number}")
        key = term.casefold()
        if key in seen:  # merge accidental duplicates instead of failing reads
            row = seen[key]
            row.aliases += [a for a in aliases if a not in row.aliases]
            row.misheard += [m for m in misheard if m not in row.misheard]
            continue
        row = Row(term, aliases, misheard)
        seen[key] = row
        rows.append(row)
    if len(rows) > MAX_ROWS:
        raise TermTableError("too_many_rows")
    return rows


def read_owner(path: Path) -> list[Row]:
    return parse(Path(path).read_text(encoding="utf-8"))


def _read(path, layer):
    try:
        if path.is_symlink() or path.stat().st_size > 1024 * 1024:
            raise ValueError('invalid_term_owner')
        rows = [dict(row.as_dict(), layer=layer, path=str(path)) for row in read_owner(path)]
        return dict(path=str(path), layer=layer, rows=rows, error=None)
    except (OSError, ValueError) as exc:
        return dict(path=str(path), layer=layer, rows=[], error=type(exc).__name__)


def compiled_owners(max_age=60.0):
    environment = memory_environment()
    config = {} if environment else connectors()
    if environment or 'memory_engine' in config:
        # Avoid reading local people/project files or reusing another credential's cache.
        import ontology_source
        return ontology_source.term_owners(config)
    key = json.dumps(config, sort_keys=True)
    if len(_COMPILED) != 3 or _COMPILED[2] != key or _COMPILED[1] is None or time.monotonic() - _COMPILED[0] > max_age:
        paths = {}
        for field, layer in [('general_terms', 'general'), ('people_terms', 'people')]:
            if config.get(field): paths[Path(config[field])] = layer
        for root in config.get('project_roots', []):
            if Path(root).is_symlink(): continue
            for base, dirs, files in os.walk(root, followlinks=False):
                dirs[:] = sorted(d for d in dirs if d not in SKIP_PARTS and not d.startswith('.') and 'archive' not in d.casefold() and '归档' not in d and not (Path(base)/d).is_symlink())
                if len(Path(base).parts) - len(Path(root).parts) >= 5: dirs[:] = []
                if Path(base).name == '知识库' and (Path(base).parent/'实体与术语.md').is_file(): continue
                if '实体与术语.md' in files:
                    paths.setdefault(Path(base)/'实体与术语.md', 'project')
        owners = [_read(path, layer) for path, layer in paths.items()]
        if config.get('ontology'):
            import ontology_source
            owners += ontology_source.term_owners(config)
        _COMPILED[:] = [time.monotonic(), owners, key]
    return _COMPILED[1]

PROJECT_MIN_SCORE=3.0
TERM_LIMIT=300

def _searchable(word):
    # Short Latin acronyms (AE, GE, TA) and single characters match too much ordinary speech.
    return len(word)>=3 if word.isascii() else len(word)>=2

def project_scores(text,owners=None):
    """Deterministic, local: which project's own words occur in this transcript text."""
    owners=owners if owners is not None else compiled_owners()
    projects=[o for o in owners if o['layer']=='project' and not o['error'] and o['rows']]
    spread={}
    for owner in projects:
        for word in {w.casefold() for r in owner['rows'] for w in [r['term'],*r['aliases'],*r['misheard']] if _searchable(w)}:
            spread[word]=spread.get(word,0)+1
    folded=text.casefold();scores=[]
    for owner in projects:
        words={w.casefold() for r in owner['rows'] for w in [r['term'],*r['aliases'],*r['misheard']] if _searchable(w)}
        score=sum(min(folded.count(w),5)/spread[w] for w in words if w in folded)
        if score>0:scores.append((round(score,2),owner['path']))
    return sorted(scores,reverse=True)

def detect_project(text,owners=None,title=''):
    """The owning project directory when one project clearly dominates; otherwise None.
    The meeting title counts three times: it is a summary of the whole meeting."""
    scores=project_scores(text+('\n'+title)*3 if title else text,owners)
    if not scores or scores[0][0]<PROJECT_MIN_SCORE:return None
    if len(scores)>1 and scores[0][0]<2*scores[1][0]:return None
    return Path(scores[0][1]).parent

def detect_projects(text,owners=None,title=''):
    """All above-threshold projects for cleanup; ownership detection stays singular."""
    scores=project_scores(text+('\n'+title)*3 if title else text,owners)
    return [Path(path).parent for score,path in scores if score>=PROJECT_MIN_SCORE]

def meeting_segments(cache_dir):
    """Latest finalized segments, respecting provider replay removals."""
    from audio_sources import transcript_tracks
    latest={}
    for track in transcript_tracks(Path(cache_dir)):
        path=Path(cache_dir)/f'{track}-transcript.jsonl'
        if path.is_symlink() or not path.is_file():continue
        for line in path.read_text(encoding='utf-8',errors='replace').splitlines():
            try:event=json.loads(line)
            except ValueError:continue
            if isinstance(event,dict) and event.get('type')=='asr_replay':
                for key in event.get('discard_segment_ids',[]):latest.pop((track,key),None)
            if isinstance(event,dict) and event.get('type')=='segment' and event.get('final') is True and isinstance(event.get('text'),str):
                latest[(track,event.get('segment_id'))]=event['text']
    return latest

def meeting_text(cache_dir,limit=400000):
    return ''.join(meeting_segments(cache_dir).values())[-limit:]

def meeting_title(cache_dir):
    path=Path(cache_dir)/'display-info.json'
    try:value=json.loads(path.read_text(encoding='utf-8')) if path.is_file() and not path.is_symlink() else {}
    except (OSError,ValueError):return ''
    title=value.get('title') if isinstance(value,dict) else None
    return title if isinstance(title,str) and len(title)<=240 else ''

def meeting_project(cache_dir):
    return detect_project(meeting_text(cache_dir),title=meeting_title(cache_dir))

def _heard(row,folded):
    return any(_searchable(w) and w.casefold() in folded for w in [row['term'],*row['aliases'],*row['misheard']])

def project_rows(project_dir=None,text=None):
    """Rows for one meeting in priority order: project, shared people, general.
    Ontology rows (hundreds of names) join only when this meeting's text says one of them."""
    owners = compiled_owners()
    chosen = [owner for owner in owners if owner['layer'] != 'project' and not owner.get('ontology')]
    if text:
        folded=text.casefold()
        chosen += [dict(owner,rows=[row for row in owner['rows'] if _heard(row,folded)])
                   for owner in owners if owner.get('ontology') and not owner.get('error')]
    if project_dir is not None:
        directory = Path(project_dir).resolve()
        candidates = [o for o in owners if o['layer'] == 'project' and directory.is_relative_to(Path(o['path']).parent.resolve())]
        if candidates:
            chosen.append(max(candidates, key=lambda o: len(Path(o['path']).parts)))
    order = {'project': 0, 'people': 1, 'general': 2}
    return sorted([row for owner in chosen for row in owner['rows']], key=lambda row: order[row['layer']])

def meeting_projects(cache_dir,text=None):
    """Detect from this meeting's text and title; no derived term snapshot."""
    return detect_projects(meeting_text(cache_dir) if text is None else text,title=meeting_title(cache_dir))

def cleanup_terms(project_dir=None,limit=TERM_LIMIT,*,project_dirs=None,text=None):
    """Structured spelling evidence; ambiguous mishearings are never replacements.
    An ontology row's misrecognitions were recorded for that one entry, so they count like a project's."""
    rows=[];seen={}
    for directory in project_dirs or [project_dir]:
        for row in (project_rows(directory,text=text) if text else project_rows(directory)):
            own=(row['layer']=='project' and directory is not None) or bool(row.get('ontology'))
            row=dict(row,misheard=[w for w in row['misheard'] if not row.get('ontology') or _searchable(w)] if own else [])
            key=row['term'].casefold()
            if key not in seen:
                merged=dict(row,aliases=list(row['aliases']),misheard=list(row['misheard']))
                rows.append(merged);seen[key]=merged
            else:
                if row['layer']=='project' and directory is not None:seen[key]['layer']='project'
                for field in ('aliases','misheard'):
                    seen[key][field]=list(dict.fromkeys([*seen[key][field],*row[field]]))
    rows.sort(key=lambda row:{'project':0,'people':1,'general':2}[row['layer']])
    targets={};known={}
    for row in rows:
        for word in [row['term'],*row['aliases']]:
            known.setdefault(word.casefold(),set()).add(row['term'].casefold())
        for word in row['misheard']:
            targets.setdefault(word.casefold(),set()).add(row['term'].casefold())
    conflicts={word for word,values in targets.items()
               if len(values|known.get(word,set()))>1}
    result=[]
    for row in rows[:limit]:
        value=dict(row)
        value['misheard']=[word for word in row['misheard'] if word.casefold() not in conflicts]
        result.append(value)
    return result, sorted(conflicts)

def term_guide(project_dir=None,limit=TERM_LIMIT,*,project_dirs=None,text=None):
    """Prompt lines for the pause cleanup: standard spelling, aliases and known misrecognitions."""
    rows,conflicts=(cleanup_terms(project_dir,limit,project_dirs=project_dirs,text=text) if text
                    else cleanup_terms(project_dir,limit,project_dirs=project_dirs))
    lines=[]
    for row in rows:
        line=row['term']
        if row['aliases']:line+='（也称'+'、'.join(row['aliases'])+'）'
        safe=row['misheard']
        if safe:line+='；常被误识为'+'、'.join(safe)
        lines.append(line[:300])
    for word in sorted(conflicts):
        lines.append('待核：'+word+' 存在词表冲突，保留原写法，不自动纠正。')
    return lines

TITLE_TERM_LIMIT=80

def _root_names():
    if memory_configured():return []
    names=[]
    for root in connectors().get('project_roots') or []:
        name=Path(root).name
        if name and name not in names:names.append(name)
    return names

def title_context(cache_dir,owners=None):
    """Local background for naming a meeting: the user's own workspaces, the
    projects this meeting's words point to, and the standard spelling of
    every registered term actually heard. Nothing is written."""
    text=meeting_text(cache_dir)
    owners=owners if owners is not None else compiled_owners()
    roots=_root_names()
    # Ownership must come from the words alone: the old title is what is being replaced.
    projects=[];top=None
    for score,path in project_scores(text,owners):
        if score<PROJECT_MIN_SCORE:continue
        top=top or path
        folder=Path(path).parent
        label=next((str(Path(r.name)/folder.relative_to(r)) for r in (Path(x) for x in connectors().get('project_roots') or [])
                    if folder.is_relative_to(r)),folder.name)
        if label not in projects:projects.append(label)
    folded=text.casefold();seen=set();terms=[];domains=list(roots);unheard=[];spellings=[]
    root_keys={name.casefold() for name in roots}
    order={'project':0,'people':1,'general':2}
    # A title's misheard spelling is replaced only from the leading project's
    # own table (shared tables list everyday words such as 长城), and only when
    # it points to one term and is not itself another term's spelling.
    known={};targets={}
    for owner in owners:
        if owner.get('error'):continue
        for row in owner['rows']:
            for word in [row['term'],*row['aliases']]:known.setdefault(word.casefold(),set()).add(row['term'].casefold())
            for word in row['misheard']:targets.setdefault(word.casefold(),set()).add(row['term'].casefold())
    ambiguous={word for word,values in targets.items() if len(values|known.get(word,set()))>1}
    for owner in owners:
        if owner['path']!=top or owner.get('layer')!='project' or owner.get('error'):continue
        for row in owner['rows']:
            spellings.extend([word,row['term']] for word in row['misheard']
                             if _searchable(word) and len(word)<=40 and len(row['term'])<=40 and word.casefold() not in ambiguous)
    # An ontology entry's own misrecognitions, when this meeting says one; its project names
    # are background for the title like the detected projects.
    for owner in owners:
        if not owner.get('ontology') or owner.get('error'):continue
        for row in owner['rows']:
            heard=[w for w in row['misheard'] if _searchable(w) and w.casefold() in folded]
            spellings.extend([word,row['term']] for word in heard
                             if len(word)<=40 and len(row['term'])<=40 and word.casefold() not in ambiguous)
            if owner['ontology']=='project' and row['term'] not in projects and _heard(row,folded):projects.append(row['term'])
    for owner in sorted(owners,key=lambda o:(bool(o.get('ontology')),order.get(o.get('layer'),3))):
        if owner.get('error'):continue
        for row in owner['rows']:
            words=[row['term'],*row['aliases']]
            own=bool(root_keys & {w.casefold() for w in words})
            if own:domains.append('、'.join(w for w in words if w.casefold() not in root_keys))
            key=row['term'].casefold()
            if key in seen:continue
            if not any(_searchable(w) and w.casefold() in folded for w in [*words,*row['misheard']]):
                # Registered names never said here: a title naming one is wrong.
                if not own:unheard.extend(w for w in words if _searchable(w) and len(w)<=40 and w not in unheard)
                continue
            seen.add(key)
            line=row['term']
            if row['aliases']:line+='（也称'+'、'.join(row['aliases'])+'）'
            if row['misheard']:line+='；常被误识为'+'、'.join(row['misheard'])
            terms.append(line[:160])
    heard={w.casefold() for line in terms for w in [line]}
    unheard=[w for w in unheard if not any(w.casefold() in h for h in heard)]
    return dict(schema=1,domains=[d for d in domains if d][:12],projects=projects[:4],terms=terms[:TITLE_TERM_LIMIT],unheard=unheard[:2000],
                spellings=spellings[:400])

if __name__=='__main__':
    import argparse
    parser=argparse.ArgumentParser(description='Local meeting naming background.')
    parser.add_argument('--title-context',required=True,help='meeting cache directory')
    folder=Path(parser.parse_args().title_context)
    try:
        if folder.is_symlink() or not (folder/'meeting.json').is_file():raise ValueError('scope')
        print(json.dumps(title_context(folder),ensure_ascii=False))
    except Exception:
        print(json.dumps(dict(schema=1,domains=[],projects=[],terms=[],unheard=[],spellings=[])))
        raise SystemExit(1)
