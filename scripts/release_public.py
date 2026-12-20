#!/usr/bin/env python3
"""Turn this repository's version into the GitHub release every installed 在场 offers.

Normally runs by itself from .githooks/pre-push: a push that changes VERSION in app_version.py builds and
checks the release before anything leaves, and publishes it once the commit is on GitHub. Built from a
clean checkout at HEAD, so what users receive is exactly the published source. A version already released
is left alone.

  release_public.py                  build, check and publish if this version has no release yet
  release_public.py --needs-release  exit 0 when this version has no release yet
  release_public.py --build-only     build and check into .runtime/release/<version>, publish nothing
  release_public.py --publish-built  wait for HEAD on GitHub, then publish what --build-only made
  release_public.py --wait           wait until no publish is running, then say whether this version is out
"""
from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPO = 'JoeSangAI/zaichang'
TEAM = '3BVM9N9HS4'
REQUIREMENT = f'identifier "com.joesang.zaichang.standalone" and anchor apple generic and certificate leaf[subject.OU] = "{TEAM}"'
MODEL_FOLDERS = ('Contents/Resources/Runtime/native/local-speaker-install', 'Contents/Resources/Runtime/native/local-embedding-install')
MINIMUM_OS = (15, 0)


def run(*args, **options):
    return subprocess.run([str(arg) for arg in args], check=True, capture_output=True, text=True, **options).stdout


def sha(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''): digest.update(chunk)
    return digest.hexdigest()


def notes(version, changelog):
    """What this version's section of the changelog says; users read it on the update card."""
    lines, keeping = [], False
    for line in Path(changelog).read_text(encoding='utf-8').splitlines():
        if line.startswith('## '):
            if keeping: break
            keeping = line.split()[1] == version
        elif keeping: lines.append(line)
    return '\n'.join(lines).strip()


def changelog_problem(version, changelog):
    return '' if notes(version, changelog) else f'public/CHANGELOG.md 还没有 {version} 这一节：用户更新时看的就是它，写好再发版'


def released(version):
    """Published, not a draft: a draft reaches nobody, so a version with only a draft still needs releasing."""
    found = subprocess.run(['gh', 'release', 'view', f'v{version}', '--repo', REPO, '--json', 'isDraft'], capture_output=True, text=True)
    return found.returncode == 0 and json.loads(found.stdout).get('isDraft') is False


def clone_version(clone):
    text = (Path(clone) / 'app_version.py').read_text(encoding='utf-8')
    return re.search(r"^VERSION = '([^']+)'", text, re.M).group(1)


def certificate_days_left(identity):
    """Days until the signing certificate runs out; a release must be signed before that."""
    pem = run('security', 'find-certificate', '-a', '-Z', '-p', '-c', 'Apple Development')
    for block in re.findall(r'SHA-1 hash: ([0-9A-F]{40})\n(-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----)', pem, re.S):
        if block[0] == identity:
            text = run('openssl', 'x509', '-noout', '-enddate', input=block[1])
            end = dt.datetime.strptime(text.strip().split('=', 1)[1].replace(' GMT', ''), '%b %d %H:%M:%S %Y')
            return (end - dt.datetime.now(dt.timezone.utc).replace(tzinfo=None)).days
    return None


def signing_identity():
    """The release identity. After a renewal the old and new certificates sit side by side for a while;
    the one that lasts longer signs. Changing the team strands every installed copy."""
    found = run('security', 'find-identity', '-v', '-p', 'codesigning')
    choices = re.findall(r'\) ([0-9A-F]{40}) "Apple Development:[^"\n]+"', found)
    if not choices: raise RuntimeError('这台 Mac 上没有可用的开发者签名证书：先在 Xcode 的帐户设置里续期')
    return max(choices, key=lambda identity: certificate_days_left(identity) or -1)


def problems_in(app, version, home=None):
    """Why this bundle must not reach anyone: it has only ever been built on the machine it ran on."""
    app = Path(app); home = str(home or Path.home())
    found = []
    for path in sorted(p for p in app.rglob('*') if p.is_file()):
        if '__pycache__' in path.parts or path.suffix == '.pyc': found.append(f'{path.name}: Python 缓存进了应用包')
        if path.is_symlink() or path.stat().st_size < 4 or path.read_bytes()[:4] not in {b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe'}: continue
        name = path.relative_to(app)
        build = subprocess.run(['vtool', '-show-build', str(path)], capture_output=True, text=True).stdout
        minimum = re.search(r'minos (\d+)\.(\d+)', build)
        if minimum and (int(minimum[1]), int(minimum[2])) > MINIMUM_OS: found.append(f'{name}: 要求系统 {minimum[1]}.{minimum[2]}，高于 15.0')
        # The first line of otool's answer is the file itself; only what it loads matters.
        links = subprocess.run(['otool', '-L', str(path)], capture_output=True, text=True).stdout.splitlines()[1:]
        rpaths = subprocess.run(['otool', '-l', str(path)], capture_output=True, text=True).stdout
        if any(home in line for line in links) or f'path {home}' in rpaths: found.append(f'{name}: 依赖本机路径')
    info = run('/usr/libexec/PlistBuddy', '-c', 'Print :CFBundleShortVersionString', app / 'Contents/Info.plist').strip()
    if info != version: found.append(f'版本号是 {info}，应为 {version}')
    return found


def verify_signature(app):
    run('codesign', '--verify', '--deep', '--strict', f'-R={REQUIREMENT}', app)


def models_tag(models_id):
    return f'models-{models_id[:12]}'


def package(app, dist, version, repo=REPO):
    """The small zip (everything but the models) and the whole zip every release, the models zip once per
    models id on its own fixed release. Copies older than the models in use need the whole one, and they
    don't read the "models" key. The small one is proven to reassemble with the models into a correctly signed app."""
    app, dist = Path(app), Path(dist)
    if dist.exists(): shutil.rmtree(dist)
    dist.mkdir(parents=True)
    models_id = (app / 'Contents/Resources/Runtime/models.id').read_text().strip()
    whole, small, models = dist / 'Zaichang.zip', dist / 'Zaichang-update.zip', dist / 'Zaichang-models.zip'
    with tempfile.TemporaryDirectory(dir=dist) as temporary:
        stripped = Path(temporary) / app.name
        run('cp', '-Rc', app, stripped)
        for relative in MODEL_FOLDERS: shutil.rmtree(stripped / relative)
        run('ditto', '-c', '-k', '--keepParent', stripped, small)
        # Model folders only, at their paths inside the app, so a fresh install lays them into the small one.
        only = Path(temporary) / 'models' / app.name
        for relative in MODEL_FOLDERS:
            (only / relative).parent.mkdir(parents=True, exist_ok=True)
            run('cp', '-Rc', app / relative, only / relative)
        run('ditto', '-c', '-k', only.parent, models)
        again = Path(temporary) / 'again'
        run('ditto', '-x', '-k', small, again)
        run('ditto', '-x', '-k', models, again)
        verify_signature(again / app.name)
    run('ditto', '-c', '-k', '--keepParent', app, whole)
    base = f'https://github.com/{repo}/releases/download/v{version}'
    changelog = app / 'Contents/Resources/Runtime/CHANGELOG.md'
    feed = {'version': version, 'sha256': sha(whole), 'notes': notes(version, changelog), 'zip': f'{base}/{whole.name}',
            'patch': {'zip': f'{base}/{small.name}', 'sha256': sha(small), 'models': models_id},
            'models': {'id': models_id, 'sha256': sha(models),
                       'zip': f'https://github.com/{repo}/releases/download/{models_tag(models_id)}/{models.name}'}}
    (dist / 'latest.json').write_text(json.dumps(feed, ensure_ascii=False, indent=1), encoding='utf-8')
    (dist / 'notes.md').write_text(feed['notes'], encoding='utf-8')
    return feed


RELAY = ROOT / '.local/upload-relay'  # optional: an ssh host with a faster line to GitHub than this Mac


def relay_upload(host, tag, file):
    """Copy the file over the local network to the relay and let it post the asset."""
    release = next(r for r in json.loads(run('gh', 'api', f'repos/{REPO}/releases?per_page=100')) if r['tag_name'] == tag)
    for asset in release['assets']:
        if asset['name'] == file.name: run('gh', 'api', '-X', 'DELETE', f'repos/{REPO}/releases/assets/{asset["id"]}')
    remote = f'/tmp/zaichang-release-{file.name}'
    run('scp', '-q', '-o', 'BatchMode=yes', file, f'{host}:{remote}')
    kind = 'application/json' if file.suffix == '.json' else 'application/zip'
    url = f'https://uploads.github.com/repos/{REPO}/releases/{release["id"]}/assets?name={file.name}'
    # The token reaches curl on stdin, never on a command line other processes can read.
    post = (f'curl -fsS -o /dev/null -H @- -H "Content-Type: {kind}" --data-binary @{remote} "{url}"; '
            f's=$?; rm -f {remote}; exit $s')
    run('ssh', '-o', 'BatchMode=yes', host, post, input=f"Authorization: Bearer {run('gh', 'auth', 'token').strip()}\n")


def upload_host():
    # A release machine can keep GitHub authentication local without changing the shared relay setting.
    if os.environ.get('ZAICHANG_DIRECT_UPLOAD') == '1': return ''
    return RELAY.read_text().strip() if RELAY.exists() else ''


def upload(tag, file):
    host = upload_host()
    for attempt in range(6):
        if host:
            try: return relay_upload(host, tag, Path(file))
            except (subprocess.CalledProcessError, StopIteration) as error:
                print(f'经 {host} 中转没传上去，改由本机上传：{error}', file=sys.stderr); host = ''
        if subprocess.run(['gh', 'release', 'upload', tag, file, '--clobber', '--repo', REPO], capture_output=True).returncode == 0: return
        time.sleep(20 * (attempt + 1))
    raise RuntimeError(f'{Path(file).name} 传不上去；草稿还在，重跑 release_public.py --publish-built 会接着传')


def uploaded(tag, names, dist):
    """GitHub's own digest of every asset must be the file that was checked here."""
    release = next(r for r in json.loads(run('gh', 'api', f'repos/{REPO}/releases?per_page=100')) if r['tag_name'] == tag)
    digests = {a['name']: a.get('digest') for a in release['assets']}
    wrong = [name for name in names if digests.get(name) != f'sha256:{sha(dist / name)}']
    if wrong: raise RuntimeError(f'传上去的文件和本地不一致：{", ".join(wrong)}；草稿还在，重跑 release_public.py --publish-built')


def publish_models(dist, feed):
    """The models live on their own release, uploaded the first time this models id ships."""
    tag = models_tag(feed['models']['id'])
    shown = subprocess.run(['gh', 'release', 'view', tag, '--repo', REPO, '--json', 'isDraft,assets'], capture_output=True, text=True)
    if shown.returncode == 0:
        state = json.loads(shown.stdout)
        if not state['isDraft'] and any(a['name'] == 'Zaichang-models.zip' for a in state['assets']):
            # Zipping the same models again gives other bytes (file times): the feed must name the file that is there.
            published = json.loads(run('gh', 'api', f'repos/{REPO}/releases/tags/{tag}'))
            digest = next(a['digest'] for a in published['assets'] if a['name'] == 'Zaichang-models.zip').removeprefix('sha256:')
            if feed['models']['sha256'] != digest:
                feed['models']['sha256'] = digest
                (dist / 'latest.json').write_text(json.dumps(feed, ensure_ascii=False, indent=1), encoding='utf-8')
            return
    else:
        run('gh', 'release', 'create', tag, '--draft', '--repo', REPO, '--title', f'在场语音模型 {tag[7:]}',
            '--notes', '在场的语音模型，新安装时和应用一起下载。只在模型变化时更新。')
    upload(tag, dist / 'Zaichang-models.zip')
    uploaded(tag, ['Zaichang-models.zip'], dist)
    run('gh', 'release', 'edit', tag, '--draft=false', '--latest=false', '--repo', REPO)


def check_archive_paths(dist, home=None):
    """Check the files people download, including Swift assertions and debug records."""
    marker = os.fsencode(home or Path.home()).rstrip(b'/') + b'/'
    for name in ('Zaichang.zip', 'Zaichang-update.zip', 'Zaichang-models.zip'):
        with zipfile.ZipFile(Path(dist) / name) as package:
            for entry in package.infolist():
                if marker in entry.filename.encode():
                    raise RuntimeError(f'{name} 的文件名包含本机目录')
                with package.open(entry) as stream:
                    tail = b''
                    while chunk := stream.read(1024 * 1024):
                        data = tail + chunk
                        if marker in data:
                            raise RuntimeError(f'{name} 包含本机用户目录，请在隔离目录重新构建')
                        tail = data[-len(marker):]


def stage_release_source(clone, target):
    """SwiftPM embeds its resource fallback and source locations even after signing."""
    clone, target = Path(clone), Path(target)
    run('git', '-C', clone, 'diff', '--quiet', 'HEAD', '--')
    run('git', '-C', clone, 'checkout-index', '--all', '--prefix', str(target) + '/')
    # Copy the SDKs as directories: SwiftPM resolves symlinks back to the developer's checkout.
    for name in ('local-speaker-install', 'local-embedding-install'):
        source = (clone / 'native' / name).resolve(strict=True)
        run('cp', '-Rc', source, target / 'native' / name)


def release_workspace():
    # Foundation may spell /private/tmp as /tmp. The meeting restore checks correctly
    # reject an unexpected alias. Build and run them in a single unaliased, private directory.
    parent = Path('/Library/Caches')
    if parent.resolve(strict=True) != parent or parent.is_relative_to(Path.home().resolve()):
        raise RuntimeError('发版缓存目录指向其他位置或位于个人目录中')
    return tempfile.TemporaryDirectory(prefix='zaichang-', dir=parent)


def check_listener_config(app):
    """Validate the packaged flags against the desktop CLI the app prefers. No turn or login."""
    cli = next((root / 'ChatGPT.app/Contents/Resources/codex-cli/bin/codex'
                for root in (Path('/Applications'), Path.home() / 'Applications')
                if os.access(root / 'ChatGPT.app/Contents/Resources/codex-cli/bin/codex', os.X_OK)), None)
    if cli is None:
        return  # The desktop integration is optional.
    import ast
    source = (app / 'Contents/Resources/Runtime/codex_runtime.py').read_text(encoding='utf-8')
    args = next(ast.literal_eval(node.value) for node in ast.parse(source).body
                if isinstance(node, ast.Assign) and getattr(node.targets[0], 'id', '') == 'NO_TOOLS_ARGS')
    result = subprocess.run([cli, 'app-server', *args, '--print-startup-config'], cwd=Path.home(),
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    if result.returncode:
        raise RuntimeError('Codex 无法加载在场的旁听启动参数，请检查 NO_TOOLS_ARGS')


def build(clone, version):
    sys.path.insert(0, str(clone))
    import app_version
    problem = app_version.first_run_review_problem()
    if problem: raise RuntimeError(problem)
    identity = signing_identity()
    days = certificate_days_left(identity)
    if days is not None and days < 1: raise RuntimeError('签名证书已过期：先在 Xcode 里续期，再发版')
    if days is not None and days < 30: print(f'提醒：签名证书还有 {days} 天到期，到期前要在 Xcode 里续期。', file=sys.stderr)
    # Use a private build directory outside the account's home. Keep local development builds incremental.
    relative = Path('.runtime/build/standalone')
    work = Path(clone) / relative
    work.mkdir(parents=True, exist_ok=True)
    app = work / '在场.app'
    with release_workspace() as temporary:
        stage = Path(temporary)
        stage_release_source(clone, stage)
        subprocess.run([sys.executable, 'scripts/install_standalone.py', '--build-only', '--sign', identity],
                       cwd=stage, check=True, stdout=subprocess.DEVNULL)
        built = stage / relative
        verify_signature(built / app.name)
        check_listener_config(built / app.name)
        for old in work.glob('在场.previous-*.app'):
            shutil.rmtree(old)
        if app.exists():
            app.rename(work / f'在场.previous-{time.time_ns()}.app')
        shutil.move(str(built / app.name), app)
        shutil.copy2(built / 'source-receipt.json', work / 'release-source-receipt.json')
    verify_signature(app)
    problems = problems_in(app, version)
    if problems: raise RuntimeError('这个包不能发：\n' + '\n'.join(problems))
    return app


def publish(clone, dist, version, wait=0):
    check_archive_paths(dist)
    commit = run('git', '-C', clone, 'rev-parse', 'HEAD').strip()
    for _ in range(wait // 5 + 1):
        remote = run('git', '-C', clone, 'ls-remote', 'origin', 'refs/heads/main').split()[0]
        if commit == remote: break
        time.sleep(5)
    if commit != remote: raise RuntimeError('这个提交还不在 GitHub 上，先推送再发版')
    # A draft first, every file uploaded and retried on its own, and only then made public: installed copies
    # read latest.json, so it must never go live before the packages it points to.
    tag = f'v{version}'
    if subprocess.run(['gh', 'release', 'view', tag, '--repo', REPO], capture_output=True).returncode != 0:
        run('gh', 'release', 'create', tag, '--draft', '--repo', REPO, '--target', commit, '--title', f'在场 {version}', '--notes-file', dist / 'notes.md')
    else:  # a draft left by an attempt that didn't finish: point it at what was built now
        run('gh', 'release', 'edit', tag, '--target', commit, '--notes-file', dist / 'notes.md', '--repo', REPO)
    publish_models(dist, json.loads((dist / 'latest.json').read_text(encoding='utf-8')))
    for name in ('Zaichang.zip', 'Zaichang-update.zip', 'latest.json'):
        if (dist / name).exists(): upload(tag, dist / name)
    uploaded(tag, ['Zaichang.zip', 'Zaichang-update.zip', 'latest.json'], dist)
    run('gh', 'release', 'edit', tag, '--draft=false', '--latest', '--repo', REPO)
    # What installed copies will actually read.
    url = f'https://github.com/{REPO}/releases/latest/download/latest.json'
    if json.loads(run('curl', '-fsSL', '--retry', '3', url))['version'] != version:
        raise RuntimeError('发布后读回的版本不对')


def release_if_new(clone, build_only=False):
    clone = Path(clone); version = clone_version(clone)
    if not build_only and released(version): return {'released': False, 'version': version, 'reason': '这个版本已经发布过'}
    problem = changelog_problem(version, clone / 'CHANGELOG.md')
    if problem: raise RuntimeError(problem)
    dist = ROOT / '.runtime/release' / version
    feed = package(build(clone, version), dist, version)
    if build_only:
        check_archive_paths(dist)
        return {'released': False, 'version': version, 'dist': str(dist), 'feed': feed}
    with publishing(): publish(clone, dist, version)
    return {'released': True, 'version': version, 'update_mb': (dist / 'Zaichang-update.zip').stat().st_size >> 20}


@contextlib.contextmanager
def publishing():
    """One publish at a time, in push order: a newer version pushed meanwhile waits here, so it never
    goes out before, or is overtaken by, the one still uploading."""
    lock = ROOT / '.local/release.lock'
    lock.parent.mkdir(exist_ok=True)
    with lock.open('w') as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        yield


def publish_built(clone):
    """After the push: publish exactly what the pre-push build checked."""
    clone = Path(clone); version = clone_version(clone)
    with publishing(): return publish_checked(clone, version)


def wait_published(clone):
    time.sleep(5)  # the hook starts the publisher just before the push returns
    with publishing(): pass
    version = clone_version(clone)
    return {'version': version, 'released': released(version)}


def publish_checked(clone, version):
    if released(version): return {'released': False, 'version': version, 'reason': '这个版本已经发布过'}
    dist = ROOT / '.runtime/release' / version
    feed = json.loads((dist / 'latest.json').read_text(encoding='utf-8'))
    if feed['version'] != version or sha(dist / feed['zip'].rsplit('/', 1)[1]) != feed['sha256']: raise RuntimeError('构建好的安装包和这个版本对不上，重新构建')
    publish(clone, dist, version, wait=300)
    return {'released': True, 'version': version}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--clone', type=Path, default=ROOT)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--build-only', action='store_true')
    mode.add_argument('--publish-built', action='store_true')
    mode.add_argument('--needs-release', action='store_true')
    mode.add_argument('--wait', action='store_true')
    args = parser.parse_args()
    try:
        if args.needs_release: return 1 if released(clone_version(args.clone)) else 0
        if args.wait: result = wait_published(args.clone)
        elif args.publish_built: result = publish_built(args.clone)
        else: result = release_if_new(args.clone, args.build_only)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        print(getattr(error, 'stderr', '') or str(error), file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
