"""Read recording chunks stored as raw PCM or as lossless FLAC.

Sealed 10-second chunks (``<track>-NNNNNN.pcm``) are compressed to FLAC by the
recorder once their bytes are final. Callers keep naming a chunk by its
``.pcm`` path; these helpers find whichever file exists and return the exact
original 16 kHz mono 16-bit little-endian PCM bytes. Manifest sizes and
SHA-256 digests always describe those PCM bytes.

FLAC is decoded with macOS's own ``afconvert`` (the same Apple codec that
wrote it), so no third-party package is needed.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import wave
from functools import lru_cache
from pathlib import Path

SAMPLE_RATE = 16000
SEALED_BYTES = 320_000
AFCONVERT = "/usr/bin/afconvert"


class AudioChunkError(Exception):
    def __init__(self, code: str):
        super().__init__(code)
        self.code = code


def logical_path(path: Path | str) -> Path:
    """The ``.pcm`` name a chunk is addressed by, whichever form is stored."""
    path = Path(path)
    return path.with_suffix(".pcm") if path.suffix == ".flac" else path


def stored_path(path: Path | str) -> Path | None:
    """The file holding a chunk: its PCM while present, else its FLAC."""
    pcm = logical_path(path)
    for candidate in (pcm, pcm.with_suffix(".flac")):
        if candidate.is_file() and not candidate.is_symlink():
            return candidate
    return None


def flac_pcm_bytes(path: Path | str) -> int:
    """Decoded PCM length from the FLAC STREAMINFO block, checked to be 16 kHz mono 16-bit."""
    with open(path, "rb") as handle:
        head = handle.read(42)
    if len(head) != 42 or head[:4] != b"fLaC" or head[4] & 0x7F != 0 or head[5:8] != b"\x00\x00\x22":
        raise AudioChunkError("audio_chunk_flac_invalid")
    info = head[8:]
    rate = (info[10] << 12) | (info[11] << 4) | (info[12] >> 4)
    channels = ((info[12] >> 1) & 0x07) + 1
    bits = (((info[12] & 0x01) << 4) | (info[13] >> 4)) + 1
    samples = ((info[13] & 0x0F) << 32) | int.from_bytes(info[14:18], "big")
    if rate != SAMPLE_RATE or channels != 1 or bits != 16 or samples <= 0:
        raise AudioChunkError("audio_chunk_flac_invalid")
    return samples * 2


def chunk_bytes(path: Path | str) -> int:
    """PCM length of a chunk without decoding it."""
    stored = stored_path(path)
    if stored is None:
        raise AudioChunkError("audio_chunk_missing")
    return stored.stat().st_size if stored.suffix == ".pcm" else flac_pcm_bytes(stored)


@lru_cache(maxsize=16)
def _decode_cached(path: str, size: int, mtime_ns: int, inode: int) -> bytes:
    return decode_flac(path)


def decode_flac(path: Path | str) -> bytes:
    expected = flac_pcm_bytes(path)
    with tempfile.TemporaryDirectory(prefix="zaichang-flac-") as folder:
        output = Path(folder) / "chunk.wav"
        try:
            subprocess.run([AFCONVERT, "-f", "WAVE", "-d", "LEI16", str(path), str(output)],
                           check=True, capture_output=True, timeout=60)
            with wave.open(str(output), "rb") as source:
                if source.getnchannels() != 1 or source.getsampwidth() != 2 or source.getframerate() != SAMPLE_RATE:
                    raise AudioChunkError("audio_chunk_flac_invalid")
                data = source.readframes(source.getnframes())
        except (OSError, subprocess.SubprocessError, wave.Error) as exc:
            raise AudioChunkError("audio_chunk_flac_decode") from exc
    if len(data) != expected:
        raise AudioChunkError("audio_chunk_flac_decode")
    return data


def read_chunk(path: Path | str) -> bytes:
    """The whole chunk as its original PCM bytes."""
    for _ in range(2):
        stored = stored_path(path)
        if stored is None:
            raise AudioChunkError("audio_chunk_missing")
        try:
            if stored.suffix == ".pcm":
                return stored.read_bytes()
            info = stored.stat()
            return _decode_cached(str(stored), info.st_size, info.st_mtime_ns, info.st_ino)
        except FileNotFoundError:
            # Compression replaced the PCM after it was located; look again.
            continue
    raise AudioChunkError("audio_chunk_missing")


def read_range(path: Path | str, offset: int, count: int) -> bytes:
    """``count`` PCM bytes from ``offset`` (fewer only at the end of the chunk)."""
    if offset < 0 or count < 0:
        raise AudioChunkError("audio_chunk_range_invalid")
    stored = stored_path(path)
    if stored is not None and stored.suffix == ".pcm":
        try:
            fd = os.open(stored, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        except FileNotFoundError:
            stored = None
        else:
            try:
                os.lseek(fd, offset, os.SEEK_SET)
                out = bytearray()
                while len(out) < count:
                    part = os.read(fd, count - len(out))
                    if not part:
                        break
                    out.extend(part)
                return bytes(out)
            finally:
                os.close(fd)
    return read_chunk(path)[offset:offset + count]
