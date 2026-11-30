"""Local synthetic English regression fixtures; not a human accuracy benchmark."""
import argparse
import json
from pathlib import Path
import subprocess

from core.speech_audio import prepare_audio, RATE
from core.transcribe import apply_speech_dictionary, dictionary_prompt, join_segments, transcribe

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "recordings/english-regression"
CASES = [
    ("context", "Samantha", "Context."),
    ("codex", "Samantha", "Codex."),
    ("claude", "Daniel", "Claude."),
    ("cursor", "Samantha", "Cursor."),
    ("docker", "Daniel", "Docker."),
    ("react", "Samantha", "React."),
    ("thread", "Samantha", "Thread."),
    ("app", "Daniel", "App."),
    ("api-spelled", "Samantha", "API."),
    ("authentication", "Rishi", "Authentication."),
    ("english-us", "Samantha", "Please check the context window and do not change the authentication settings."),
    ("english-gb", "Daniel", "The browser extension cannot access the clipboard. Keep the original filename."),
    ("english-in", "Rishi", "Create a new branch, install the dependencies, and restart the development server."),
    ("mixed", "Tingting", "这个 context window 太小了，帮我检查一下 API 和 authentication 设置。"),
    ("chinese", "Tingting", "请保留这十二个文件，不要删除备份。"),
]
SPOKEN_TEXT = {"api-spelled": "A P I."}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pipeline", action="store_true")
    args = parser.parse_args()
    import os
    os.environ["HF_HUB_OFFLINE"] = "1"
    import mlx_whisper
    from mlx_whisper.tokenizer import get_tokenizer
    OUT.mkdir(parents=True, exist_ok=True)
    config = json.loads((ROOT / "config.json").read_text())
    tokenizer = get_tokenizer(True, num_languages=100, language="en", task="transcribe")
    prompt = dictionary_prompt(config, tokenizer)
    results = []
    for name, voice, expected in CASES:
        aiff, wav = OUT / (name + ".aiff"), OUT / (name + ".wav")
        if not wav.exists():
            spoken = SPOKEN_TEXT.get(name, expected)
            subprocess.run(["/usr/bin/say", "-v", voice, "-r", "165", "-o", str(aiff), spoken], check=True)
            subprocess.run([str(ROOT / "bin/ffmpeg"), "-v", "error", "-y", "-i", str(aiff),
                            "-ar", str(RATE), "-ac", "1", str(wav)], check=True)
        samples, ranges, quality, warnings = prepare_audio(wav, config.get("speech", {}))
        row = {"case": name, "expected": expected, "quality": quality, "ranges": ranges, "modes": {}}
        if args.pipeline:
            row["result"] = transcribe(wav, config)
            results.append(row)
            print(json.dumps(row, ensure_ascii=False), flush=True)
            (OUT / "pipeline.json").write_text(json.dumps(results, ensure_ascii=False, indent=2))
            continue
        for mode, language, hint in [("auto-prompt", None, prompt), ("en-prompt", "en", prompt), ("auto-no-prompt", None, None)]:
            parts, langs, scores = [], [], []
            for start, end in ranges:
                result = mlx_whisper.transcribe(samples[start:end], path_or_hf_repo=str(ROOT / "models/whisper-turbo"),
                                                language=language, initial_prompt=hint, condition_on_previous_text=False,
                                                temperature=0.0, task="transcribe", verbose=None)
                parts.append(result["text"].strip())
                langs.append(result["language"])
                scores.extend(s["avg_logprob"] for s in result.get("segments", []))
            raw = join_segments(parts)
            row["modes"][mode] = {"raw": raw, "text": apply_speech_dictionary(raw, config), "languages": langs, "scores": scores}
        results.append(row)
        print(json.dumps(row, ensure_ascii=False), flush=True)
        (OUT / "baseline.json").write_text(json.dumps(results, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
