#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
本地语音转文字：SenseVoice Small / MLX Whisper，支持人声分段和可选降噪。
模型需提前安装；听写期间不访问远程服务。用项目自带 .venv 运行。

用法：
  .venv/bin/python core/transcribe.py recordings/clip.wav
结果（纯文本）打印到 stdout。
"""
import json
import os
import re
import sys
import argparse
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PROJ = os.path.dirname(HERE)
CONFIG = os.path.join(PROJ, "config.json")
MODEL_DIR = os.path.join(PROJ, "models", "sensevoice")


def _entry_parts(entry):
    if isinstance(entry, dict):
        term = str(entry.get("term") or "").strip()
        aliases = entry.get("aliases") or []
        if isinstance(aliases, str):
            aliases = re.split(r"[,，|｜]", aliases)
        return term, [str(alias).strip() for alias in aliases if str(alias).strip()]
    if isinstance(entry, str):
        parts = re.split(r"[=＝]", entry, maxsplit=1)
        term = parts[0].strip()
        aliases = re.split(r"[,，|｜]", parts[1]) if len(parts) > 1 else []
        return term, [alias.strip() for alias in aliases if alias.strip()]
    return "", []


def _match_key(value):
    return re.sub(r"\s+", " ", value.strip()).casefold()


def _alias_pattern(alias):
    parts = re.split(r"\s+", alias.strip())
    body = r"\s+".join(re.escape(part) for part in parts)
    left = r"(?<![A-Za-z0-9_])" if alias[0].isascii() and (alias[0].isalnum() or alias[0] == "_") else ""
    right = r"(?![A-Za-z0-9_])" if alias[-1].isascii() and (alias[-1].isalnum() or alias[-1] == "_") else ""
    return left + body + right


def active_scenes(config):
    dictionary = config.get("speech_dictionary") or {}
    if not dictionary.get("enabled", False):
        return []
    selected = (config.get("speech") or {}).get("scene_id", "")
    scenes = [s for s in dictionary.get("scenes", [])
              if isinstance(s, dict) and s.get("enabled", True) is not False]
    if selected:
        scenes = [s for s in scenes if s.get("id") in (selected, "general")]
        scenes.sort(key=lambda s: s.get("id") != selected)
    return scenes


def dictionary_terms(config):
    terms, seen = [], set()
    for scene in active_scenes(config):
        for entry in scene.get("entries") or []:
            term, _ = _entry_parts(entry)
            key = _match_key(term)
            if key and key not in seen:
                terms.append(term)
                seen.add(key)
    return terms


def dictionary_prompt(config, tokenizer, token_budget=200):
    terms = []
    for term in dictionary_terms(config):
        candidate = ", ".join(terms + [term])
        if len(tokenizer.encode(candidate)) <= token_budget:
            terms.append(term)
    return ", ".join(terms) or None


def apply_speech_dictionary(text, config):
    """Apply enabled scene entries once, without cascading replacements."""
    dictionary = config.get("speech_dictionary") or {}
    if not dictionary.get("enabled", False) or not text:
        return text

    replacements = {}
    aliases = []
    for scene in active_scenes(config):
        for entry in scene.get("entries") or []:
            term, variants = _entry_parts(entry)
            if not term:
                continue
            for alias in [term] + variants:
                key = _match_key(alias)
                if key and key not in replacements:
                    replacements[key] = term
                    aliases.append(alias)

    if not aliases:
        return text
    aliases.sort(key=len, reverse=True)
    pattern = re.compile("|".join(_alias_pattern(alias) for alias in aliases), re.IGNORECASE)
    return pattern.sub(lambda match: replacements[_match_key(match.group(0))], text)


def sensevoice_text(samples, ranges, language, segments=None):
    import sherpa_onnx
    model = os.path.join(MODEL_DIR, "model.int8.onnx")
    tokens = os.path.join(MODEL_DIR, "tokens.txt")
    if not os.path.exists(model):
        raise ValueError("语音模型未安装，请先运行 setup/install_deps.sh")
    recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
        model=model, tokens=tokens, num_threads=2, use_itn=True,
        language=language,
    )
    parts = []
    for start, end in ranges:
        # This is a per-decode window, not a limit on total recording length.
        for offset in range(start, end, 26 * 16000):
            stream = recognizer.create_stream()
            stream.accept_waveform(16000, samples[offset:min(end, offset + 26 * 16000)])
            recognizer.decode_stream(stream)
            text = stream.result.text.strip()
            parts.append(text)
            if segments is not None:
                segments.append((text, stream.result.lang or language))
    return join_segments(parts)


def join_segments(parts):
    result = ""
    for part in parts:
        if not part:
            continue
        if result and result[-1].isascii() and part[0].isascii():
            result += " "
        result += part
    return result


def normalize_chinese(text, config, warnings, language=None):
    mode = (config.get("speech") or {}).get("chinese_script", "simplified")
    if not text or mode == "original" or not re.search(r"[\u4e00-\u9fff]", text):
        return text
    language = (language or config.get("speech_language", "auto")).strip("<|>")
    if language not in ("auto", "zh", "yue"):
        return text
    try:
        from opencc import OpenCC
        return OpenCC("s2t" if mode == "traditional" else "t2s").convert(text)
    except ImportError:
        warnings.append("中文字形转换组件未安装，保留原文")
        return text


def whisper_context_ranges(ranges, sample_count, sample_rate=16000):
    """Keep short code-switching pauses in one decode without removing any speech."""
    if not ranges:
        return []
    windows = list(ranges)
    max_length = 26 * sample_rate
    start, end = windows[0]
    if start <= 2 * sample_rate:
        windows[0] = (min(start, max(0, end - max_length)), end)
    start, end = windows[-1]
    if sample_count - end <= 2 * sample_rate:
        windows[-1] = (start, max(end, min(sample_count, start + max_length)))
    merged = []
    for start, end in windows:
        if merged and start - merged[-1][1] <= 3 * sample_rate and end - merged[-1][0] <= max_length:
            merged[-1] = (merged[-1][0], end)
        else:
            merged.append((start, end))
    return merged


def whisper_text(samples, ranges, language, config, segments=None, speech_ranges=None, warnings=None):
    model = os.path.join(PROJ, "models", "whisper-turbo")
    if not os.path.isfile(os.path.join(model, "config.json")) or not any(
        os.path.isfile(os.path.join(model, name)) for name in ("weights.npz", "weights.safetensors")
    ):
        raise ValueError("Whisper 未安装，请运行 bash setup/install_speech_enhancements.sh --whisper")
    # A local path and offline flags prevent dictation from downloading or uploading.
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    try:
        import mlx_whisper
        from mlx_whisper.tokenizer import get_tokenizer
    except ImportError as exc:
        raise ValueError("Whisper 运行库未安装，请运行语音增强安装脚本") from exc
    tokenizer = get_tokenizer(True, num_languages=100, language="zh", task="transcribe")
    prompt = dictionary_prompt(config, tokenizer)
    parts = []
    for start, end in ranges:
        # A vocabulary list can overpower an isolated word or short command.
        voiced = end - start if speech_ranges is None else sum(
            max(0, min(end, right) - max(start, left)) for left, right in speech_ranges
        )
        hint = prompt if voiced >= 2 * 16000 else None
        result = mlx_whisper.transcribe(
            samples[start:end], path_or_hf_repo=model, language=None if language == "auto" else language,
            task="transcribe", initial_prompt=hint, condition_on_previous_text=False,
            temperature=0.0, verbose=None,
        )
        if hint and any(part.get("compression_ratio", 0) > 2.4 for part in result.get("segments", [])):
            # Whisper's repetition signal can also fire on intentional repetition.
            # Re-decode the same audio without vocabulary bias; never trim the text.
            result = mlx_whisper.transcribe(
                samples[start:end], path_or_hf_repo=model, language=None if language == "auto" else language,
                task="transcribe", initial_prompt=None, condition_on_previous_text=False,
                temperature=0.0, verbose=None,
            )
            if warnings is not None:
                warnings.append("检测到重复内容，已移除术语提示重新识别")
        text = result["text"].strip()
        parts.append(text)
        if segments is not None:
            segments.append((text, result.get("language", language)))
    return join_segments(parts)


def transcribe(path, config):
    try:
        from .speech_audio import prepare_audio
    except ImportError:
        from speech_audio import prepare_audio
    started = time.monotonic()
    samples, ranges, quality, warnings = prepare_audio(path, config.get("speech") or {})
    engine = (config.get("models") or {}).get("speech", "sensevoice-small")
    language = config.get("speech_language", "auto")
    if language not in ("auto", "zh", "en", "ja", "ko", "yue"):
        raise ValueError("不支持的识别语言")
    raw, segments = "", []
    decode_ranges = ranges
    if ranges:
        if engine == "sensevoice-small":
            raw = sensevoice_text(samples, ranges, language, segments)
        elif engine == "whisper-turbo":
            decode_ranges = whisper_context_ranges(ranges, len(samples))
            raw = whisper_text(samples, decode_ranges, language, config, segments, speech_ranges=ranges, warnings=warnings)
        else:
            raise ValueError("不支持的语音模型")
    text = join_segments([normalize_chinese(part, config, warnings, lang) for part, lang in segments]) if segments else normalize_chinese(raw, config, warnings)
    return {"text": apply_speech_dictionary(text, config), "raw_text": raw,
            "engine": engine, "segments": len(decode_ranges), "speech_segments": len(ranges), "quality": quality,
            "warnings": warnings, "elapsed_seconds": round(time.monotonic() - started, 3)}


def main():
    parser = argparse.ArgumentParser(description="Local dictation")
    parser.add_argument("audio")
    parser.add_argument("--config", default=CONFIG)
    parser.add_argument("--engine", choices=("sensevoice-small", "whisper-turbo"))
    parser.add_argument("--language", choices=("auto", "zh", "en", "ja", "ko", "yue"))
    parser.add_argument("--no-vad", action="store_true")
    parser.add_argument("--no-denoise", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    try:
        with open(args.config, encoding="utf-8") as file:
            config = json.load(file)
        if args.engine:
            config.setdefault("models", {})["speech"] = args.engine
        if args.language:
            config["speech_language"] = args.language
        if args.no_vad:
            config.setdefault("speech", {})["vad"] = False
        if args.no_denoise:
            config.setdefault("speech", {})["denoise"] = False
        result = transcribe(args.audio, config)
        for warning in result["warnings"]:
            print(warning, file=sys.stderr)
        sys.stdout.write(json.dumps(result, ensure_ascii=False) if args.json else result["text"])
    except Exception as exc:
        print("语音识别失败：" + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
