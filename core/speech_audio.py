"""Local audio preparation shared by the dictation engines."""
from pathlib import Path
import subprocess
import wave

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
RATE = 16000


def load_audio(path):
    with wave.open(str(path), "rb") as audio:
        if audio.getcomptype() != "NONE":
            raise ValueError("录音格式不受支持")
        channels, width, rate = audio.getnchannels(), audio.getsampwidth(), audio.getframerate()
        frames = audio.getnframes()
        raw = audio.readframes(frames)
    if not frames or len(raw) != frames * channels * width:
        raise ValueError("录音为空或尚未完整写入")
    if width == 2 and rate == RATE:
        samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768
        samples = samples.reshape(-1, channels).mean(axis=1)
    else:
        result = subprocess.run([
            str(ROOT / "bin/ffmpeg"), "-nostdin", "-v", "error", "-i", str(path),
            "-f", "f32le", "-ar", str(RATE), "-ac", "1", "pipe:1",
        ], capture_output=True, timeout=120, check=True)
        samples = np.frombuffer(result.stdout, dtype="<f4").copy()
    if not len(samples) or not np.isfinite(samples).all():
        raise ValueError("录音数据无效")
    return np.ascontiguousarray(samples, dtype=np.float32)


def audio_quality(samples):
    rms = float(np.sqrt(np.mean(samples.astype(np.float64) ** 2)))
    return {
        "seconds": round(len(samples) / RATE, 3),
        "rms_db": round(20 * np.log10(max(rms, 1e-10)), 1),
        "clipped_fraction": float(np.mean(np.abs(samples) >= 0.999)),
    }


def denoise(samples, warnings):
    model = ROOT / "models/speech/gtcrn_simple.onnx"
    if not model.is_file():
        warnings.append("降噪模型未安装，使用原始录音")
        return samples
    try:
        import sherpa_onnx as so
        config = so.OfflineSpeechDenoiserConfig()
        config.model.gtcrn.model = str(model)
        config.model.num_threads = 1
        config.model.provider = "cpu"
        processor = so.OfflineSpeechDenoiser(config)
        result = processor(samples, RATE)
        cleaned = np.asarray(result.samples, dtype=np.float32)
        if result.sample_rate != RATE or not len(cleaned) or not np.isfinite(cleaned).all():
            raise ValueError("invalid denoiser output")
        return np.ascontiguousarray(cleaned)
    except Exception:
        warnings.append("降噪不可用，使用原始录音")
        return samples


def padded_ranges(ranges, length, padding=3840, max_length=416000):
    """Preserve word edges without decoding the same padded samples twice."""
    result = []
    for start, end in ranges:
        start, end = max(0, start - padding), min(length, end + padding)
        if end <= start:
            continue
        if result and start <= result[-1][1] + RATE // 2:
            previous_start, previous_end = result[-1]
            if end - previous_start <= max_length:
                result[-1] = (previous_start, max(previous_end, end))
                continue
            if start < previous_end:
                boundary = (start + previous_end) // 2
                result[-1] = (previous_start, boundary)
                start = boundary
        result.append((start, end))
    return result


def speech_ranges(samples, warnings):
    model = ROOT / "models/speech/silero_vad.onnx"
    if not model.is_file():
        warnings.append("人声检测模型未安装，保留完整录音")
        return [(0, len(samples))]
    try:
        import sherpa_onnx as so
        config = so.VadModelConfig()
        config.sample_rate = RATE
        config.num_threads = 1
        config.silero_vad.model = str(model)
        config.silero_vad.threshold = 0.45
        config.silero_vad.min_speech_duration = 0.12
        config.silero_vad.min_silence_duration = 0.65
        config.silero_vad.max_speech_duration = 24
        def detect(data, offset=0, source_length=None):
            if source_length is None:
                source_length = len(samples)
            detector = so.VoiceActivityDetector(config, buffer_size_in_seconds=30)
            ranges = []

            def drain():
                while not detector.empty():
                    segment = detector.front
                    start = max(0, segment.start - offset)
                    end = min(source_length, segment.start + len(segment.samples) - offset)
                    if end > start:
                        ranges.append((start, end))
                    detector.pop()

            window = config.silero_vad.window_size
            for start in range(0, len(data), window):
                chunk = data[start:start + window]
                if len(chunk) < window:
                    chunk = np.pad(chunk, (0, window - len(chunk)))
                detector.accept_waveform(chunk)
                drain()
            detector.flush()
            drain()
            return ranges

        ranges = detect(samples)
        retry_length = 0
        if not ranges and len(samples) <= 3 * RATE:
            retry_length = len(samples)
        elif ranges and ranges[0][0] > RATE // 2:
            # A detected second phrase does not rule out a missed first word.
            retry_length = min(2 * RATE, ranges[0][0])
        if retry_length and np.max(np.abs(samples[:retry_length])) >= 1e-5:
            config.silero_vad.threshold = 0.9
            prefix = 2048
            retry = np.pad(samples[:retry_length], (prefix, RATE // 2))
            ranges = detect(retry, offset=prefix, source_length=retry_length) + ranges
        return padded_ranges(ranges, len(samples))
    except Exception:
        warnings.append("人声检测不可用，保留完整录音")
        return [(0, len(samples))]


def prepare_audio(path, settings):
    samples = load_audio(path)
    quality, warnings = audio_quality(samples), []
    if quality["clipped_fraction"] > 0.01:
        warnings.append("麦克风音量过高，录音有削波")
    if quality["rms_db"] < -45:
        warnings.append("录音音量偏低")
    # Digital silence needs no inference and must never become invented text.
    if np.max(np.abs(samples)) < 1e-5:
        return samples, [], quality, warnings
    if settings.get("denoise", False):
        samples = denoise(samples, warnings)
    ranges = speech_ranges(samples, warnings) if settings.get("vad", True) else [(0, len(samples))]
    return samples, ranges, quality, warnings
