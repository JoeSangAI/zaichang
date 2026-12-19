"""Move saved meetings from raw PCM chunks to lossless FLAC, one meeting at a time.

Each meeting is compressed by 在场's own recording helper
(``MeetingCapture --compress-session-audio <id>``): it takes the meeting's
writer lock, so a meeting that is recording is never touched, and it replaces
a chunk only after its FLAC decodes back to the exact PCM bytes and manifest
SHA-256. This script then checks every FLAC a second time with an independent
decoder (macOS ``afconvert``) against the manifest digest, and writes a receipt.

Nothing runs while 在场 or its recorder is open: the script stops and can be
run again later; finished chunks are skipped.

    python3 scripts/compress_session_audio.py --only <cache-id>     # one meeting
    python3 scripts/compress_session_audio.py --all --receipt out.json
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import audio_chunks  # noqa: E402

DATA_ROOT = Path.home() / "Library/Application Support/ZaichangStandalone"
DEFAULT_HELPER = Path("/Applications/在场.app/Contents/Resources/Runtime/native/nightly-build/"
                      "会议采集候选.app/Contents/MacOS/MeetingCapture")
BUSY_PROCESSES = {"MeetingAssistant", "MeetingCapture", "IntegratedCapture"}


def busy() -> list[str]:
    names = subprocess.run(["ps", "-axo", "comm="], capture_output=True, text=True, check=True).stdout.splitlines()
    return sorted({Path(name.strip()).name for name in names} & BUSY_PROCESSES)


def stored_bytes(folder: Path) -> int:
    return sum(p.stat().st_size for p in folder.iterdir()
               if p.is_file() and not p.is_symlink() and p.suffix in {".pcm", ".flac"})


def audit(folder: Path) -> dict:
    """Independently decode every FLAC chunk and compare it with its manifest entry."""
    checked, pcm_left, problems = 0, 0, []
    for manifest_path in sorted(folder.glob("*-manifest.json")):
        manifest = json.loads(manifest_path.read_text())
        track = manifest.get("track")
        if manifest.get("audio_cleaned") or not isinstance(manifest.get("chunks"), list):
            continue
        for chunk in manifest["chunks"]:
            logical = folder / f"{track}-{chunk['index']:06d}.pcm"
            stored = audio_chunks.stored_path(logical)
            if stored is None:
                if chunk.get("bytes"):
                    problems.append({"track": track, "index": chunk["index"], "code": "chunk_missing"})
                continue
            if stored.suffix == ".pcm":
                pcm_left += 1
                continue
            checked += 1
            try:
                data = audio_chunks.decode_flac(stored)
            except audio_chunks.AudioChunkError as exc:
                problems.append({"track": track, "index": chunk["index"], "code": exc.code})
                continue
            if len(data) != chunk.get("bytes") or hashlib.sha256(data).hexdigest() != chunk.get("sha256"):
                problems.append({"track": track, "index": chunk["index"], "code": "flac_digest_mismatch"})
            if logical.exists():
                problems.append({"track": track, "index": chunk["index"], "code": "pcm_and_flac_both_present"})
    return {"flac_checked": checked, "pcm_chunks_left": pcm_left, "problems": problems}


def tidy_running(folder: Path) -> bool:
    """A tidy-up the app will resume on its next launch: leave its audio as it is."""
    try:
        return json.loads((folder / "coarse-refinement-status.json").read_text()).get("state") == "running"
    except (OSError, ValueError):
        return False


def eligible_pcm(folder: Path) -> int:
    count = 0
    for manifest_path in folder.glob("*-manifest.json"):
        try:
            manifest = json.loads(manifest_path.read_text())
        except (OSError, ValueError):
            continue
        if manifest.get("audio_cleaned") or manifest.get("ended") is not True:
            continue
        chunks = manifest.get("chunks") or []
        for position, chunk in enumerate(chunks):
            full = chunk.get("bytes") == audio_chunks.SEALED_BYTES or (position < len(chunks) - 1 and chunk.get("bytes"))
            if full and chunk.get("sha256") and (folder / f"{manifest['track']}-{chunk['index']:06d}.pcm").is_file():
                count += 1
    return count


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    scope = parser.add_mutually_exclusive_group(required=True)
    scope.add_argument("--only", action="append", help="cache ID (repeatable)")
    scope.add_argument("--all", action="store_true")
    parser.add_argument("--helper", type=Path, default=DEFAULT_HELPER)
    parser.add_argument("--cache-root", type=Path, default=DATA_ROOT / "SessionCache")
    parser.add_argument("--receipt", type=Path)
    parser.add_argument("--dry-run", action="store_true", help="count what would be compressed")
    args = parser.parse_args()

    if not args.dry_run and not args.helper.is_file():
        raise SystemExit(f"helper not found: {args.helper}")
    folders = sorted(p for p in args.cache_root.iterdir()
                     if p.is_dir() and not p.is_symlink() and _is_uuid(p.name) and any(p.glob("*-manifest.json")))
    if args.only:
        wanted = {name.upper() for name in args.only}
        folders = [p for p in folders if p.name.upper() in wanted]
        if len(folders) != len(wanted):
            raise SystemExit("unknown cache id")
    started = time.time()
    disk_before = shutil.disk_usage(args.cache_root).free
    rows, stopped = [], None
    for folder in folders:
        expected = eligible_pcm(folder)
        if args.dry_run:
            rows.append({"cache_id": folder.name, "expected": expected, "stored_bytes": stored_bytes(folder)})
            continue
        running = busy()
        if running:
            stopped = "在场正在运行（" + "、".join(running) + "），迁移暂停；退出在场后再运行即可续上"
            break
        before = stored_bytes(folder)
        row = {"cache_id": folder.name, "expected": expected, "stored_bytes_before": before}
        if expected and tidy_running(folder):
            row["deferred"] = "tidy_running"
            expected = 0
        if expected:
            result = subprocess.run([str(args.helper), "--compress-session-audio", folder.name],
                                    capture_output=True, text=True, timeout=3600)
            lines = [line for line in result.stdout.splitlines() if line.startswith("{")]
            try:
                helper = json.loads(lines[-1]) if lines else {}
            except ValueError:
                helper = {}
            row["helper"] = {k: helper.get(k) for k in
                             ("type", "code", "compressed", "already_compressed", "skipped", "failures", "open_tracks")}
            if result.returncode != 0 or helper.get("type") != "session_audio_compression":
                row["error"] = helper.get("code") or f"helper_exit_{result.returncode}"
        row["audit"] = audit(folder)
        row["stored_bytes_after"] = stored_bytes(folder)
        rows.append(row)
        print(json.dumps({"cache_id": folder.name, "expected": expected,
                          "compressed": row.get("helper", {}).get("compressed", 0),
                          "failures": len(row.get("helper", {}).get("failures") or []) + len(row["audit"]["problems"]),
                          "error": row.get("error"),
                          "saved_mb": round((before - row["stored_bytes_after"]) / 1e6, 1)}, ensure_ascii=False), flush=True)

    if args.dry_run:
        summary = {"meetings": len(rows), "expected": sum(r["expected"] for r in rows),
                   "stored_bytes": sum(r["stored_bytes"] for r in rows)}
    else:
        failures = [dict(f, cache_id=r["cache_id"]) for r in rows for f in (r.get("helper", {}).get("failures") or [])]
        problems = [dict(p, cache_id=r["cache_id"]) for r in rows for p in r["audit"]["problems"]]
        summary = {
            "meetings": len(rows), "meetings_total": len(folders), "stopped": stopped,
            "expected": sum(r["expected"] for r in rows),
            "compressed": sum(r.get("helper", {}).get("compressed") or 0 for r in rows),
            "already_compressed": sum(r.get("helper", {}).get("already_compressed") or 0 for r in rows),
            "deferred": [{"cache_id": r["cache_id"], "reason": r["deferred"]} for r in rows if r.get("deferred")],
            "failed": len(failures), "failures": failures,
            "audit_flac_checked": sum(r["audit"]["flac_checked"] for r in rows),
            "audit_problems": problems,
            "meeting_errors": [{"cache_id": r["cache_id"], "error": r["error"]} for r in rows if r.get("error")],
            "stored_bytes_before": sum(r["stored_bytes_before"] for r in rows),
            "stored_bytes_after": sum(r["stored_bytes_after"] for r in rows),
            "disk_free_before": disk_before, "disk_free_after": shutil.disk_usage(args.cache_root).free,
            "seconds": round(time.time() - started, 1),
        }
    report = {"type": "session_audio_compression_batch", "created_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
              "summary": summary, "meetings": rows}
    if args.receipt:
        args.receipt.parent.mkdir(parents=True, exist_ok=True)
        temporary = args.receipt.with_name(args.receipt.name + f".{os.getpid()}.tmp")
        temporary.write_text(json.dumps(report, ensure_ascii=False, indent=1))
        temporary.replace(args.receipt)
    print(json.dumps(summary, ensure_ascii=False, indent=1))
    bad = summary.get("failed") or summary.get("audit_problems") or summary.get("meeting_errors")
    return 1 if bad else 0


def _is_uuid(name: str) -> bool:
    try:
        uuid.UUID(name)
        return True
    except ValueError:
        return False


if __name__ == "__main__":
    raise SystemExit(main())
