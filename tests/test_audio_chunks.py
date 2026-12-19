"""Recording chunks stored as lossless FLAC read back as the exact original PCM."""
import hashlib
import json
import math
import shutil
import struct
import subprocess
import tempfile
import unittest
import wave
from pathlib import Path

import audio_chunks
import coarse_audio as coarse

AFCONVERT = Path(audio_chunks.AFCONVERT)


def voice_like(samples, seed=5):
    state, out = seed, bytearray()
    for n in range(samples):
        state = (state * 1664525 + 1013904223) & 0xFFFFFFFF
        t = n / 16000
        value = (0.5 + 0.5 * math.sin(2 * math.pi * 1.3 * t)) * (
            6000 * math.sin(2 * math.pi * 210 * t) + 2000 * math.sin(2 * math.pi * 870 * t)) + ((state >> 20) - 2048)
        out += struct.pack("<h", max(-32768, min(32767, round(value))))
    return bytes(out)


def write_flac(pcm, destination):
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / "chunk.wav"
        with wave.open(str(source), "wb") as out:
            out.setnchannels(1)
            out.setsampwidth(2)
            out.setframerate(16000)
            out.writeframes(pcm)
        subprocess.run([str(AFCONVERT), "-f", "flac", "-d", "flac", str(source), str(destination)],
                       check=True, capture_output=True)


@unittest.skipUnless(AFCONVERT.is_file(), "macOS afconvert is required")
class AudioChunkTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.folder = Path(self.temp.name)
        self.pcm = voice_like(160_000)

    def tearDown(self):
        self.temp.cleanup()

    def test_flac_round_trip_is_byte_exact_and_size_comes_from_streaminfo(self):
        write_flac(self.pcm, self.folder / "mic-000000.flac")
        logical = self.folder / "mic-000000.pcm"
        self.assertEqual(audio_chunks.stored_path(logical).suffix, ".flac")
        self.assertEqual(audio_chunks.chunk_bytes(logical), len(self.pcm))
        self.assertEqual(audio_chunks.read_chunk(logical), self.pcm)
        self.assertEqual(audio_chunks.read_range(logical, 1000, 3200), self.pcm[1000:4200])
        self.assertLess((self.folder / "mic-000000.flac").stat().st_size, len(self.pcm))

    def test_pcm_wins_while_both_files_exist(self):
        (self.folder / "mic-000000.pcm").write_bytes(self.pcm)
        write_flac(self.pcm, self.folder / "mic-000000.flac")
        self.assertEqual(audio_chunks.stored_path(self.folder / "mic-000000.flac").suffix, ".pcm")

    def test_flac_with_other_format_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "chunk.wav"
            with wave.open(str(source), "wb") as out:
                out.setnchannels(1)
                out.setsampwidth(2)
                out.setframerate(48000)
                out.writeframes(self.pcm)
            subprocess.run([str(AFCONVERT), "-f", "flac", "-d", "flac", str(source), str(self.folder / "mic-000000.flac")],
                           check=True, capture_output=True)
        with self.assertRaises(audio_chunks.AudioChunkError):
            audio_chunks.chunk_bytes(self.folder / "mic-000000.pcm")

    def test_coarse_audio_reads_mixed_pcm_and_flac_chunks(self):
        second = voice_like(80_000, seed=9)
        write_flac(self.pcm, self.folder / "mic-000000.flac")
        (self.folder / "mic-000001.pcm").write_bytes(second)
        chunks, total = coarse._parse_chunks(
            [{"path": str(self.folder / "mic-000000.flac"), "written_bytes": len(self.pcm)},
             {"path": str(self.folder / "mic-000001.pcm"), "written_bytes": len(second)}], None, self.folder)
        self.assertEqual(total, len(self.pcm) + len(second))
        joined = self.pcm + second
        self.assertEqual(coarse._read_pcm(chunks, 300_000, 60_000), joined[300_000:360_000])

    def test_coarse_audio_follows_a_chunk_compressed_after_the_request(self):
        write_flac(self.pcm, self.folder / "mic-000000.flac")
        chunks, total = coarse._parse_chunks([str(self.folder / "mic-000000.pcm")], len(self.pcm), self.folder)
        self.assertEqual(total, len(self.pcm))
        self.assertEqual(coarse._read_pcm(chunks, 0, len(self.pcm)), self.pcm)

    def test_migration_audit_checks_flac_against_manifest_digest(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("compress_session_audio",
                                                      Path(__file__).resolve().parents[1] / "scripts/compress_session_audio.py")
        tool = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(tool)
        tail = voice_like(1_000, seed=3)
        write_flac(self.pcm, self.folder / "mic-000000.flac")
        (self.folder / "mic-000001.pcm").write_bytes(tail)
        chunks = [{"index": 0, "start_sample": 0, "bytes": len(self.pcm), "sha256": hashlib.sha256(self.pcm).hexdigest()},
                  {"index": 1, "start_sample": len(self.pcm) // 2, "bytes": len(tail), "sha256": hashlib.sha256(tail).hexdigest()}]
        manifest = {"schema": 1, "track": "mic", "format": "pcm_s16le", "sample_rate": 16000, "channels": 1,
                    "ended": True, "chunks": chunks, "written_bytes": len(self.pcm) + len(tail)}
        (self.folder / "mic-manifest.json").write_text(json.dumps(manifest))
        self.assertEqual(tool.audit(self.folder), {"flac_checked": 1, "pcm_chunks_left": 1, "problems": []})
        chunks[0]["sha256"] = "0" * 64
        (self.folder / "mic-manifest.json").write_text(json.dumps(manifest))
        self.assertEqual(tool.audit(self.folder)["problems"][0]["code"], "flac_digest_mismatch")


if __name__ == "__main__":
    unittest.main()
