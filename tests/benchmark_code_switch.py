"""Compare VAD cuts with context windows using local synthetic code-switching audio."""
import json
import os
from pathlib import Path
import re
import subprocess
from unittest.mock import patch

import numpy as np

from core import speech_audio
from core import transcribe as stt
from tests.benchmark_dictation import save_audio

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "recordings/code-switch-benchmark"
CASES = [
    ("obsidian", [("Tingting", "请帮我打开"), ("Samantha", "Obsidian"), ("Tingting", "把今天的笔记整理一下。")], ["obsidian"]),
    ("ollama", [("Tingting", "这个功能使用的是"), ("Samantha", "Ollama"), ("Tingting", "不是线上付费服务。")], ["Ollama"]),
    ("context", [("Tingting", "我说的这个词是"), ("Samantha", "context"), ("Tingting", "不要改成别的词。")], ["context"]),
    ("codex", [("Tingting", "请用"), ("Samantha", "Codex"), ("Tingting", "检查这段代码，不要直接修改。")], ["Codex"]),
    ("two-products", [("Tingting", "把"), ("Samantha", "GitHub"), ("Tingting", "里的项目放到"), ("Samantha", "Obsidian"), ("Tingting", "里。")], ["GitHub", "obsidian"]),
    ("fluent", [("Tingting", "我用 Obsidian 记录笔记，通过 Ollama 调用 Qwen 模型。")], ["obsidian", "Ollama", "Qwen"]),
    ("chinese-control", [("Tingting", "把这个文本放到上下文里，暂时不要修改。")], []),
]


def main():
    os.environ["HF_HUB_OFFLINE"] = "1"
    OUT.mkdir(parents=True, exist_ok=True)
    config = json.loads((ROOT / "config.json").read_text())
    config.setdefault("models", {})["speech"] = "whisper-turbo"
    config["speech_language"] = "auto"
    results = []
    for name, phrases, terms in CASES:
        samples = []
        for index, (voice, text) in enumerate(phrases):
            aiff = OUT / (name + "-" + str(index) + ".aiff")
            wav = aiff.with_suffix(".wav")
            if not wav.exists():
                subprocess.run(["/usr/bin/say", "-v", voice, "-r", "165", "-o", str(aiff), text], check=True)
                subprocess.run([str(ROOT / "bin/ffmpeg"), "-v", "error", "-y", "-i", str(aiff),
                                "-ar", "16000", "-ac", "1", str(wav)], check=True)
            samples.extend([speech_audio.load_audio(wav), np.zeros(int(1.3 * speech_audio.RATE), dtype=np.float32)])
        path = OUT / (name + ".wav")
        save_audio(path, np.concatenate(samples))
        audio, ranges, quality, warnings = speech_audio.prepare_audio(path, config.get("speech", {}))
        row = {"case": name, "expected": "".join(text for _, text in phrases), "terms": terms, "modes": {}}
        merge = stt.whisper_context_ranges
        for mode, transform in [("separate", lambda cuts, count: cuts), ("context", merge)]:
            windows = transform(ranges, len(audio))
            with patch.object(stt, "whisper_context_ranges", transform):
                with patch.object(speech_audio, "prepare_audio", return_value=(audio, ranges, quality, list(warnings))):
                    result = stt.transcribe(path, config)
            result["windows"] = windows
            result["term_hits"] = sum(bool(re.search(stt._alias_pattern(term), result["text"], re.I)) for term in terms)
            row["modes"][mode] = result
        print(json.dumps(row, ensure_ascii=False), flush=True)
        results.append(row)
        (OUT / "comparison.json").write_text(json.dumps(results, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
