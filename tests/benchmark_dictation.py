"""Opt-in local ASR comparison using macOS synthetic voices, not human accuracy claims.

Run: .venv/bin/python -m tests.benchmark_dictation
Generated audio/results stay in recordings/speech-benchmark (gitignored).
"""
import copy
import json
from pathlib import Path
import re
import subprocess
import time
import wave

import numpy as np

from core.speech_audio import load_audio, audio_quality, RATE
from core.transcribe import transcribe, sensevoice_text, apply_speech_dictionary, _alias_pattern

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "recordings/speech-benchmark"
CASES = [
    ("english", "Samantha", "Please use Codex and GitHub to review this TypeScript API.", ["Codex", "GitHub", "TypeScript", "API"]),
    ("mixed", "Tingting", "请用 Codex 修改 GitHub 上的 TypeScript 项目，不要删除文件。", ["Codex", "GitHub", "TypeScript"]),
    ("chinese", "Tingting", "明天下午3点开会，请保留12个文件，不要删除备份。", []),
    ("numbers", "Samantha", "Do not delete the backup. Keep 12 files and restart the app.", []),
]


def save_audio(path, samples):
    with wave.open(str(path), "wb") as out:
        out.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        out.writeframes((np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes())


def normalized(text):
    return "".join(re.findall(r"[a-z0-9\u4e00-\u9fff]", text.lower()))


def edit_distance(a, b):
    row = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        new = [i]
        for j, cb in enumerate(b, 1):
            new.append(min(new[-1]+1, row[j]+1, row[j-1]+(ca != cb)))
        row = new
    return row[-1]


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    cfg = json.loads((ROOT / "config.json").read_text())
    cfg["speech_dictionary"] = {"enabled": True, "scenes": [{"id": "test", "entries": [
        {"term": term, "aliases": []} for term in ("Codex", "GitHub", "TypeScript", "API")]}]}
    fixtures = []
    rng = np.random.default_rng(42)
    for name, voice, text, terms in CASES:
        aiff, wav = OUT / (name + ".aiff"), OUT / (name + ".wav")
        subprocess.run(["/usr/bin/say", "-v", voice, "-r", "170", "-o", str(aiff), text], check=True)
        subprocess.run([str(ROOT / "bin/ffmpeg"), "-y", "-v", "error", "-i", str(aiff),
                        "-ar", str(RATE), "-ac", "1", "-c:a", "pcm_s16le", str(wav)], check=True)
        samples = load_audio(wav)
        noise = rng.standard_normal(len(samples)).astype(np.float32)
        noise *= np.sqrt(np.mean(samples**2)) / (10**(5/20))
        noisy = OUT / (name + "-noise.wav")
        save_audio(noisy, samples + noise)
        fixtures.extend([(name, wav, text, terms), (name + "-noise-5dB", noisy, text, terms)])
    for name, samples in [("silence", np.zeros(3*RATE)), ("noise-only", rng.normal(0, .03, 3*RATE))]:
        path = OUT / (name + ".wav")
        save_audio(path, samples)
        fixtures.append((name, path, "", []))
    modes = [
        ("previous", "sensevoice-small", "zh", False, False),
        ("sensevoice-enhanced", "sensevoice-small", "auto", True, True),
        ("whisper", "whisper-turbo", "auto", True, False),
        ("whisper-denoise", "whisper-turbo", "auto", True, True),
    ]
    results = []
    for mode, engine, language, vad, denoise in modes:
        settings = copy.deepcopy(cfg)
        settings["models"]["speech"] = engine
        settings["speech_language"] = language
        settings["speech"] = {"vad": vad, "denoise": denoise}
        for name, path, expected, terms in fixtures:
            if mode == "previous":
                started = time.monotonic()
                samples = load_audio(path)
                raw = sensevoice_text(samples, [(0, len(samples))], "zh")
                result = {"text": apply_speech_dictionary(raw, settings), "raw_text": raw,
                          "engine": engine, "segments": 1, "quality": audio_quality(samples),
                          "warnings": [], "elapsed_seconds": round(time.monotonic()-started, 3)}
            else:
                result = transcribe(path, settings)
            reference, actual = normalized(expected), normalized(result["text"])
            result.update(mode=mode, case=name, expected=expected,
                          character_errors=edit_distance(reference, actual), reference_characters=len(reference),
                          term_hits=sum(bool(re.search(_alias_pattern(t), result["text"], re.IGNORECASE)) for t in terms), term_count=len(terms))
            results.append(result)
            print(json.dumps(result, ensure_ascii=False), flush=True)
            (OUT / "report.json").write_text(json.dumps(results, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
