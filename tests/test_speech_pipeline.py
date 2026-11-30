import copy
from pathlib import Path
import tempfile
import types
import unittest
from unittest.mock import Mock, patch
import wave

import numpy as np

from core import speech_audio as audio
from core import transcribe as stt


class SpeechPipelineTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "sample.wav"

    def wav(self, samples, channels=1, rate=16000):
        with wave.open(str(self.path), "wb") as out:
            out.setparams((channels, 2, rate, 0, "NONE", "not compressed"))
            out.writeframes(np.asarray(samples, dtype="<i2").tobytes())
        return self.path

    def config(self):
        return {"speech": {"scene_id": "dev", "vad": False}, "speech_dictionary": {
            "enabled": True, "scenes": [
                {"id": "general", "entries": [{"term": "Common", "aliases": ["same"]}]},
                {"id": "dev", "entries": [{"term": "Codex", "aliases": ["code x", "same"]}]},
                {"id": "business", "entries": [{"term": "PRD", "aliases": ["屁阿迪"]}]},
                {"id": "disabled", "enabled": False, "entries": ["Secret"]},
            ]}}

    def test_scene_filters_terms_and_replacements(self):
        cfg = self.config()
        self.assertEqual(stt.dictionary_terms(cfg), ["Codex", "Common"])
        self.assertEqual(stt.apply_speech_dictionary("same code x 屁阿迪", cfg), "Codex Codex 屁阿迪")
        cfg["speech_dictionary"]["enabled"] = False
        self.assertEqual(stt.dictionary_terms(cfg), [])

    def test_reads_mono_and_stereo_without_swapping_samples(self):
        self.wav([[1000, 3000], [-1000, -3000]], channels=2)
        np.testing.assert_allclose(audio.load_audio(self.path), [2000/32768, -2000/32768])

    def test_prompt_keeps_whole_terms_and_scene_priority(self):
        class CharacterTokenizer:
            def encode(self, text):
                return list(text)
        tokenizer = CharacterTokenizer()
        cfg = self.config()
        self.assertEqual(stt.dictionary_prompt(cfg, tokenizer, 8), "Codex")
        self.assertEqual(stt.dictionary_prompt(cfg, tokenizer, 13), "Codex, Common")
        self.assertIsNone(stt.dictionary_prompt(cfg, tokenizer, 2))

    def test_empty_and_truncated_audio_fail(self):
        self.wav([])
        with self.assertRaises(ValueError):
            audio.load_audio(self.path)
        self.wav([1000] * 100)
        self.path.write_bytes(self.path.read_bytes()[:-20])
        with self.assertRaises(ValueError):
            audio.load_audio(self.path)

    def test_silence_never_calls_recognizer(self):
        self.wav([0] * 16000)
        with patch.object(stt, "sensevoice_text", side_effect=AssertionError("must not decode silence")):
            result = stt.transcribe(self.path, self.config())
        self.assertEqual(result["text"], "")
        self.assertEqual(result["segments"], 0)

    def test_padding_merges_short_gaps_and_preserves_edges(self):
        ranges = audio.padded_ranges([(100, 1000), (1100, 1800), (9000, 9500)], 10000, padding=200, max_length=3000)
        self.assertEqual(ranges, [(0, 2000), (8800, 9700)])

    def test_forced_long_segments_do_not_duplicate_overlap(self):
        ranges = audio.padded_ranges([(0, 24000), (24000, 48000)], 48000, padding=200, max_length=26000)
        self.assertEqual(ranges, [(0, 24000), (24000, 48000)])

    def test_missing_optional_models_keep_audio(self):
        samples = np.ones(1000, dtype=np.float32) * 0.01
        warnings = []
        with patch.object(audio, "ROOT", Path(self.temp.name)):
            self.assertIs(audio.denoise(samples, warnings), samples)
            self.assertEqual(audio.speech_ranges(samples, warnings), [(0, 1000)])
        self.assertEqual(len(warnings), 2)

    def test_quality_detects_clipping(self):
        self.assertEqual(audio.audio_quality(np.ones(16000))["clipped_fraction"], 1)

    def test_no_llm_rewrite_and_config_unchanged(self):
        self.wav([1000] * 16000)
        cfg = self.config()
        previous = copy.deepcopy(cfg)
        with patch.object(stt, "sensevoice_text", return_value="不要删除 code x 的 12 个文件"):
            result = stt.transcribe(self.path, cfg)
        self.assertEqual(result["text"], "不要删除 Codex 的 12 个文件")
        self.assertEqual(cfg, previous)

    def test_english_segment_boundary_has_space(self):
        self.assertEqual(stt.join_segments(["Hello.", "World", "", "你好", "世界"]), "Hello. World你好世界")

    def test_context_windows_preserve_short_code_switch_pauses_and_edges(self):
        ranges = [(15, 35), (50, 65), (80, 95)]
        self.assertEqual(stt.whisper_context_ranges(ranges, 110, sample_rate=10), [(0, 110)])
        self.assertEqual(ranges, [(15, 35), (50, 65), (80, 95)])

    def test_context_windows_keep_long_gaps_and_all_long_recordings(self):
        self.assertEqual(stt.whisper_context_ranges([(0, 100), (140, 240)], 240, sample_rate=10),
                         [(0, 100), (140, 240)])
        self.assertEqual(stt.whisper_context_ranges([(0, 240), (245, 485)], 485, sample_rate=10),
                         [(0, 240), (245, 485)])
        self.assertEqual(stt.whisper_context_ranges([(0, 900)], 900, sample_rate=10), [(0, 900)])
        self.assertEqual(stt.whisper_context_ranges([], 100), [])

    def test_whisper_receives_context_windows_without_forcing_english(self):
        samples = np.ones(160000, dtype=np.float32) * .1
        cfg = {"models": {"speech": "whisper-turbo"}, "speech_language": "auto"}
        with patch.object(audio, "prepare_audio", return_value=(samples, [(10000, 30000), (60000, 140000)], {}, [])):
            with patch.object(stt, "whisper_text", return_value="请用 Codex，不要修改") as decode:
                result = stt.transcribe("unused.wav", cfg)
        self.assertEqual(decode.call_args.args[1], [(0, 160000)])
        self.assertEqual(decode.call_args.args[2], "auto")
        self.assertEqual(result["speech_segments"], 2)
        self.assertEqual(result["segments"], 1)
        self.assertEqual(result["text"], "请用 Codex，不要修改")

    def test_script_conversion_preserves_english_and_numbers(self):
        self.assertEqual(stt.normalize_chinese("請用 Codex 保留12個文件", {}, []), "请用 Codex 保留12个文件")
        self.assertEqual(stt.normalize_chinese("請保留", {"speech": {"chinese_script": "original"}}, []), "請保留")
        self.assertEqual(stt.normalize_chinese("保存設定", {"speech_language": "ja"}, []), "保存設定")
        self.assertEqual(stt.normalize_chinese("保存設定", {"speech_language": "auto"}, [], "ja"), "保存設定")

    def test_whisper_missing_model_cannot_start_network_download(self):
        with patch.object(stt, "PROJ", self.temp.name):
            with self.assertRaisesRegex(ValueError, "Whisper"):
                stt.whisper_text(np.zeros(1000), [(0, 1000)], "auto", {})

    def test_short_whisper_segments_do_not_receive_vocabulary_prompt(self):
        decoder = Mock(return_value={"text": "code x", "language": "en"})
        tokenizer = types.SimpleNamespace(encode=lambda text: list(text))
        modules = {
            "mlx_whisper": types.SimpleNamespace(transcribe=decoder),
            "mlx_whisper.tokenizer": types.SimpleNamespace(get_tokenizer=lambda *args, **kwargs: tokenizer),
        }
        with patch.dict("sys.modules", modules), patch.object(stt.os.path, "isfile", return_value=True):
            text = stt.whisper_text(np.zeros(64000), [(0, 16000), (16000, 64000)], "en", self.config())
        short, long = decoder.call_args_list
        self.assertIsNone(short.kwargs["initial_prompt"])
        self.assertEqual(long.kwargs["initial_prompt"], "Codex, Common")
        self.assertEqual(short.kwargs["language"], "en")
        self.assertEqual(stt.apply_speech_dictionary(text, self.config()), "Codex Codex")
        decoder.reset_mock()
        with patch.dict("sys.modules", modules), patch.object(stt.os.path, "isfile", return_value=True):
            stt.whisper_text(np.zeros(64000), [(0, 64000)], "auto", self.config(),
                             speech_ranges=[(20000, 30000)])
        self.assertIsNone(decoder.call_args.kwargs["initial_prompt"])

    def test_short_vad_retry_uses_stricter_threshold_and_removes_padding(self):
        thresholds = []
        class Detector:
            def __init__(self, config, **kwargs):
                self.threshold = config.silero_vad.threshold
                thresholds.append(self.threshold)
                self.queue = []
            def accept_waveform(self, samples):
                pass
            def empty(self):
                return not self.queue
            def flush(self):
                if self.threshold > .8:
                    self.queue.append(types.SimpleNamespace(start=2148, samples=np.ones(1500)))
            @property
            def front(self):
                return self.queue[0]
            def pop(self):
                self.queue.pop(0)
        with patch("sherpa_onnx.VoiceActivityDetector", Detector), patch.object(Path, "is_file", return_value=True):
            self.assertEqual(audio.speech_ranges(np.ones(8000, dtype=np.float32), []), [(0, 5440)])
            self.assertEqual(len(thresholds), 2)
            self.assertGreater(thresholds[1], thresholds[0])
            thresholds.clear()
            self.assertEqual(audio.speech_ranges(np.ones(64000, dtype=np.float32), []), [])
            self.assertEqual(len(thresholds), 1)

    def test_prompt_repetition_retries_same_audio_without_rewriting(self):
        decoder = Mock(side_effect=[
            {"text": "Codex, " * 30, "language": "zh", "segments": [{"compression_ratio": 5.0}]},
            {"text": "请用 Codex，不要修改这12个文件", "language": "zh", "segments": [{"compression_ratio": 1.2}]},
        ])
        modules = {
            "mlx_whisper": types.SimpleNamespace(transcribe=decoder),
            "mlx_whisper.tokenizer": types.SimpleNamespace(get_tokenizer=lambda *args, **kwargs:
                types.SimpleNamespace(encode=lambda text: list(text))),
        }
        samples, warnings = np.arange(64000, dtype=np.float32), []
        with patch.dict("sys.modules", modules), patch.object(stt.os.path, "isfile", return_value=True):
            text = stt.whisper_text(samples, [(0, 64000)], "auto", self.config(), warnings=warnings)
        first, retry = decoder.call_args_list
        self.assertIsNotNone(first.kwargs["initial_prompt"])
        self.assertIsNone(retry.kwargs["initial_prompt"])
        self.assertIsNone(retry.kwargs["language"])
        np.testing.assert_array_equal(first.args[0], retry.args[0])
        self.assertEqual(text, "请用 Codex，不要修改这12个文件")
        self.assertEqual(len(warnings), 1)
        decoder.reset_mock()
        decoder.side_effect = None
        repeated = "请再试一次。" * 6
        decoder.return_value = {"text": repeated, "language": "zh", "segments": [{"compression_ratio": 3.0}]}
        with patch.dict("sys.modules", modules), patch.object(stt.os.path, "isfile", return_value=True):
            text = stt.whisper_text(samples, [(0, 64000)], "auto", self.config())
        self.assertEqual(text, repeated)
        self.assertEqual(decoder.call_count, 2)

    def test_later_speech_does_not_hide_a_quiet_first_word(self):
        calls = []
        class Detector:
            def __init__(self, cfg, **kwargs):
                self.threshold = cfg.silero_vad.threshold
                self.offset = 0
                self.queue = []
            def accept_waveform(self, data):
                self.offset += len(data)
            def flush(self):
                calls.append((self.threshold, self.offset))
                start, size = (64000, 4000) if self.threshold < .8 else (2048, 2000)
                self.queue.append(types.SimpleNamespace(start=start, samples=np.zeros(size)))
            def empty(self):
                return not self.queue
            @property
            def front(self):
                return self.queue[0]
            def pop(self):
                self.queue.pop(0)
        samples = np.zeros(80000, dtype=np.float32)
        samples[64000:68000] = .2
        with patch("sherpa_onnx.VoiceActivityDetector", Detector), patch.object(Path, "is_file", return_value=True):
            self.assertEqual(audio.speech_ranges(samples, []), [(60160, 71840)])
            self.assertEqual(len(calls), 1)  # Silent lead: no speculative decode.
            calls.clear()
            samples[:2000] = .012
            self.assertEqual(audio.speech_ranges(samples, []), [(0, 5840), (60160, 71840)])
            self.assertEqual(len(calls), 2)
            self.assertGreater(calls[1][0], calls[0][0])
            self.assertLess(calls[1][1], 3 * audio.RATE)

    def test_vad_flush_retains_last_short_chunk(self):
        class Detector:
            def __init__(self, config, **kwargs):
                self.queue, self.count = [], 0
            def accept_waveform(self, samples):
                self.count += len(samples)
            def empty(self):
                return not self.queue
            def flush(self):
                self.queue.append(types.SimpleNamespace(start=10, samples=np.ones(self.count-10)))
            @property
            def front(self):
                return self.queue[0]
            def pop(self):
                self.queue.pop(0)
        with patch("sherpa_onnx.VoiceActivityDetector", Detector), patch.object(Path, "is_file", return_value=True):
            self.assertEqual(audio.speech_ranges(np.ones(1500, dtype=np.float32), []), [(0, 1500)])


if __name__ == "__main__":
    unittest.main()
