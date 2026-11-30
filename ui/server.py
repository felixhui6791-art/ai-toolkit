#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
本地控制面板服务器。只用 Python 标准库。
启动后浏览器打开 http://127.0.0.1:7799 即可看到面板。
  python3 ui/server.py
"""
import http.server
import json
import os
import re
import socketserver
import subprocess
import tempfile
import threading
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
PROJ = os.path.dirname(HERE)
CONFIG = os.path.join(PROJ, "config.json")
BRAND_LOGO = os.path.join(PROJ, "assets", "product-logo.svg")
PORT = 7799
OLLAMA = "/Applications/Ollama.app/Contents/Resources/ollama"
LIB = os.path.expanduser("~/Pictures/截图收集")          # 截图收集库
REC_LIB = os.path.expanduser("~/Movies/录屏收集")        # 录屏收集库
os.makedirs(LIB, exist_ok=True)
os.makedirs(REC_LIB, exist_ok=True)
THUMB_DIR = "/tmp/aishot_thumbs"                          # 录屏封面缩略图缓存
AISHOT = os.path.join(PROJ, "screenshot", "AIShot.app", "Contents", "MacOS", "aishot")
IMG_EXT = (".png", ".jpg", ".jpeg", ".tiff")
VID_EXT = (".mov", ".mp4", ".m4v")
GIF_EXT = (".gif",)
CTYPE = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".tiff": "image/tiff",
         ".mov": "video/quicktime", ".mp4": "video/mp4", ".m4v": "video/x-m4v", ".gif": "image/gif"}

_dur_cache = {}


def write_json_atomic(path, data):
    """Write complete JSON before replacing the watched config file."""
    directory = os.path.dirname(path)
    fd, temp_path = tempfile.mkstemp(prefix=".config-", suffix=".tmp", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(temp_path, path)
    except Exception:
        try:
            os.unlink(temp_path)
        except FileNotFoundError:
            pass
        raise


def resolve(name):
    """把文件名解析到截图库或录屏库里的普通文件（防路径穿越、拒绝目录和符号链接）。"""
    if not isinstance(name, str):
        return None
    base = os.path.basename(name)
    if not base or base != name or base.startswith(".") or "\x00" in base:
        return None
    if os.path.splitext(base)[1].lower() not in CTYPE:
        return None
    for d in (LIB, REC_LIB):
        p = os.path.join(d, base)
        if os.path.isfile(p) and not os.path.islink(p) and os.path.dirname(os.path.realpath(p)) == os.path.realpath(d):
            return p
    return None


ALLOWED_HOSTS = {"127.0.0.1:%d" % PORT, "localhost:%d" % PORT}
ALLOWED_ORIGINS = {"http://127.0.0.1:%d" % PORT, "http://localhost:%d" % PORT}
MAX_BODY = 2 * 1024 * 1024
CONFIG_LOCK = threading.Lock()
PULL = {"proc": None}
# 这些配置只能由安装/更新流程或手动编辑修改，网页保存时一律沿用磁盘上的值。
PROTECTED_KEYS = ("update_repo", "developer", "speech_dictionary")


def read_config():
    with open(CONFIG, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    if not isinstance(cfg, dict):
        raise ValueError("config.json 格式不正确")
    return cfg


def video_dur(p):
    """读视频时长(秒)，按 (路径,修改时间) 缓存，避免每次轮询都起 mdls。"""
    key = (p, os.path.getmtime(p))
    if key in _dur_cache:
        return _dur_cache[key]
    sec = 0
    try:
        out = subprocess.run(["mdls", "-raw", "-name", "kMDItemDurationSeconds", p],
                             capture_output=True, text=True, timeout=4).stdout.strip()
        sec = int(float(out)) if out and out != "(null)" else 0
    except Exception:
        sec = 0
    if sec > 0:                  # 刚录好的文件 Spotlight 还没索引出时长会返回0，不缓存0以便稍后重试
        _dur_cache[key] = sec
    return sec


def thumb_path(name):
    """给录屏生成/取用 QuickLook 首帧封面(零依赖)；缓存到 THUMB_DIR。"""
    src = resolve(name)
    if not src:
        return None
    os.makedirs(THUMB_DIR, exist_ok=True)
    out = os.path.join(THUMB_DIR, os.path.basename(name) + ".png")
    if (not os.path.exists(out)) or os.path.getmtime(out) < os.path.getmtime(src):
        try:
            subprocess.run(["qlmanage", "-t", "-s", "600", "-o", THUMB_DIR, src],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        except Exception:
            pass
    return out if os.path.exists(out) else None


def list_shots():
    items = []
    for n in os.listdir(LIB):
        if n.lower().endswith(IMG_EXT):
            p = os.path.join(LIB, n)
            items.append({"name": n, "ts": os.path.getmtime(p), "kind": "image"})
    if os.path.isdir(REC_LIB):
        for n in os.listdir(REC_LIB):
            if n.lower().endswith(VID_EXT):
                p = os.path.join(REC_LIB, n)
                items.append({"name": n, "ts": os.path.getmtime(p), "kind": "video", "dur": video_dur(p)})
            elif n.lower().endswith(GIF_EXT):
                p = os.path.join(REC_LIB, n)
                items.append({"name": n, "ts": os.path.getmtime(p), "kind": "gif"})
    items.sort(key=lambda x: x["ts"], reverse=True)   # 新的在前
    return items


def machine_info():
    try:
        ram = round(os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE") / (1024 ** 3))
    except Exception:
        ram = 0
    if ram and ram < 12:
        rec = "qwen3:4b"
    elif ram and ram < 20:
        rec = "qwen3:8b"
    else:
        rec = "qwen3:14b"   # 24GB+ 默认；更大内存可在面板手动选更大
    return {"ram_gb": ram, "recommended": rec}


def ollama_models(base):
    try:
        with urllib.request.urlopen(base.rstrip("/") + "/api/tags", timeout=2) as r:
            d = json.loads(r.read())
            return True, [m["name"] for m in d.get("models", [])]
    except Exception:
        return False, []


def clean_dictionary_aliases(term, aliases, limit=10):
    term_key = re.sub(r"\s+", " ", term.strip()).casefold()
    cleaned = []
    seen = {term_key}
    for value in aliases or []:
        if not isinstance(value, str):
            continue
        alias = re.sub(r"\s+", " ", value.replace("\n", " ").replace("\r", " ")).strip(" ,，;；=＝\"'")
        key = alias.casefold()
        if not alias or len(alias) > 80 or key in seen:
            continue
        seen.add(key)
        cleaned.append(alias)
        if len(cleaned) >= limit:
            break
    return cleaned


def dictionary_scene(cfg, scene_id=""):
    dictionary = cfg.setdefault("speech_dictionary", {"enabled": True, "scenes": []})
    scenes = dictionary.setdefault("scenes", [])
    scene_id = str(scene_id or "").strip()
    for scene in scenes:
        if isinstance(scene, dict) and str(scene.get("id") or "") == scene_id:
            scene.setdefault("entries", [])
            return scene
    for preferred in ("custom", "general"):
        for scene in scenes:
            if isinstance(scene, dict) and str(scene.get("id") or "") == preferred:
                scene.setdefault("entries", [])
                return scene
    for scene in scenes:
        if isinstance(scene, dict):
            scene.setdefault("entries", [])
            return scene
    scene = {"id": "custom", "name": "自定义", "enabled": True, "entries": []}
    scenes.append(scene)
    return scene


def find_dictionary_entry(scene, term):
    term_key = re.sub(r"\s+", " ", str(term or "").strip()).casefold()
    for index, value in enumerate(scene.get("entries") or []):
        item_term = value if isinstance(value, str) else (value or {}).get("term")
        key = re.sub(r"\s+", " ", str(item_term or "").strip()).casefold()
        if key == term_key:
            return index, value
    return None, None


def merge_dictionary_term(scene, term, aliases):
    entries = scene.setdefault("entries", [])
    index, current = find_dictionary_entry(scene, term)
    created = index is None
    if isinstance(current, dict):
        entry = dict(current)
        existing_aliases = current.get("aliases") or []
    else:
        entry = {"term": str(current or term).strip() or term}
        existing_aliases = []
    before = clean_dictionary_aliases(term, existing_aliases)
    entry["term"] = entry.get("term") or term
    entry["aliases"] = clean_dictionary_aliases(term, list(before) + list(aliases or []))
    if created:
        entries.append(entry)
    else:
        entries[index] = entry
    return entry, created, created or entry["aliases"] != before


def dictionary_fallback_aliases(term):
    values = []
    if re.fullmatch(r"[A-Z0-9]{2,8}", term):
        values.append(" ".join(term))
    tokens = re.findall(r"[A-Z]+(?=[A-Z][a-z]|\d|$)|[A-Z]?[a-z]+|\d+", term)
    if len(tokens) > 1:
        spaced = " ".join(tokens)
        values.extend([spaced, spaced.lower()])
    if re.search(r"[-_]", term):
        values.append(re.sub(r"[-_]+", " ", term))
    return clean_dictionary_aliases(term, values)


def expand_dictionary_aliases(term, scene, cfg, timeout=60):
    fallback = dictionary_fallback_aliases(term)
    models = cfg.get("models") or {}
    base = (models.get("base_url") or "http://localhost:11434").rstrip("/")
    model = models.get("text") or "qwen3:14b"
    schema = {
        "type": "object",
        "properties": {
            "aliases": {
                "type": "array",
                "maxItems": 8,
                "items": {"type": "string"},
            }
        },
        "required": ["aliases"],
        "additionalProperties": False,
    }
    system = (
        "你在为中文语音识别建立术语纠错词典。任务不是猜键盘打字错误，而是预测说话人念出标准词后，"
        "SenseVoice 可能输出的文本。只生成发音相近的中文音译、英文错误分词、字母间空格或 ASR 同音错字。"
        "禁止生成漏字、多字、字母调换、末尾加 s/x、用 0/3 替换字母等键盘拼写错误；"
        "不要生成释义、同义词、上位词、完整句子或无关词。没有可靠变体时可以返回空数组。"
        "示例：Codex → code x、扣戴克斯、扣袋克斯、考戴克斯；"
        "GitHub → git hub、鸡特哈布、基特哈布；PRD → P R D、屁阿迪；"
        "ChatGPT → chat gpt、Chat G P T、查特GPT、查特GPG。标准词本身不要放进 aliases。"
    )
    payload = json.dumps({
        "model": model,
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": json.dumps({"term": term, "scene": scene}, ensure_ascii=False)},
        ],
        "stream": False,
        "think": False,
        "format": schema,
        "options": {"temperature": 0.25},
    }, ensure_ascii=False).encode("utf-8")
    try:
        request = urllib.request.Request(
            base + "/api/chat",
            data=payload,
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(request, timeout=timeout) as response:
            data = json.loads(response.read().decode("utf-8", errors="replace"))
        content = data.get("message", {}).get("content", "")
        generated = json.loads(content).get("aliases") or []
        aliases = clean_dictionary_aliases(term, list(generated) + fallback)
        if aliases:
            return aliases, "model"
    except Exception:
        pass
    return fallback, "fallback"


def deps_status():
    return {
        "ollama_app": os.path.exists("/Applications/Ollama.app"),
        "ffmpeg": os.path.exists(os.path.join(PROJ, "bin", "ffmpeg")),
        "whisper": os.path.exists(os.path.join(PROJ, ".venv", "bin", "python")),
        "hammerspoon": os.path.exists("/Applications/Hammerspoon.app"),
    }


def speech_status():
    devices = []
    try:
        result = subprocess.run(["/usr/sbin/system_profiler", "SPAudioDataType", "-json"],
                                capture_output=True, text=True, timeout=5, check=True)
        def collect(items):
            for item in items:
                if item.get("coreaudio_device_input", 0) and item.get("_name"):
                    devices.append(item["_name"])
                collect(item.get("_items", []))
        collect(json.loads(result.stdout).get("SPAudioDataType", []))
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    whisper_dir = os.path.join(PROJ, "models", "whisper-turbo")
    return {"devices": sorted(set(devices)), "engines": {
        "sensevoice-small": os.path.isfile(os.path.join(PROJ, "models/sensevoice/model.int8.onnx")),
        "whisper-turbo": os.path.isfile(os.path.join(whisper_dir, "config.json")) and any(
            os.path.isfile(os.path.join(whisper_dir, f)) for f in ("weights.npz", "weights.safetensors")),
    }}


class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 30

    def _send(self, code, body, ctype="application/json"):
        b = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(b)

    def _host_ok(self):
        # 只认本机地址，挡住 DNS 重绑定（恶意域名解析到 127.0.0.1 后读取截图和配置）。
        if (self.headers.get("Host") or "").lower() in ALLOWED_HOSTS:
            return True
        self._send(403, '{"error":"forbidden"}')
        return False

    def _body(self):
        """只接受嗷嗷小盒自己页面发来的 JSON 请求；其他网页伪造的请求一律拒绝。"""
        origin = self.headers.get("Origin")
        if self.headers.get("X-AIToolkit") != "1" or (origin is not None and origin not in ALLOWED_ORIGINS):
            self._send(403, '{"error":"forbidden"}')
            return None
        if (self.headers.get("Content-Type") or "").split(";")[0].strip().lower() != "application/json":
            self._send(415, '{"error":"json required"}')
            return None
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = -1
        if n < 0 or n > MAX_BODY:
            self._send(413, '{"error":"bad length"}')
            return None
        try:
            data = json.loads(self.rfile.read(n) or b"{}")
        except (ValueError, OSError):
            self._send(400, '{"error":"bad json"}')
            return None
        if not isinstance(data, dict):
            self._send(400, '{"error":"bad json"}')
            return None
        return data

    def do_GET(self):
        if not self._host_ok():
            return
        if self.path == "/api/speech":
            self._send(200, json.dumps(speech_status(), ensure_ascii=False))
        elif self.path == "/product-logo.svg":
            try:
                with open(BRAND_LOGO, "rb") as f:
                    logo = f.read()
            except OSError:
                self.send_error(404)
                return
            self._send(200, logo, "image/svg+xml; charset=utf-8")
        elif self.path in ("/settings_appearance.css", "/settings_appearance.js"):
            content_type = "text/css" if self.path.endswith(".css") else "text/javascript"
            with open(os.path.join(HERE, self.path[1:]), "rb") as f:
                self._send(200, f.read(), content_type + "; charset=utf-8")
        elif self.path == "/" or self.path.startswith("/index"):
            with open(os.path.join(HERE, "dashboard.html"), "rb") as f:
                self._send(200, f.read(), "text/html; charset=utf-8")
        elif self.path == "/dictionary" or self.path.startswith("/dictionary?"):
            with open(os.path.join(HERE, "dictionary.html"), "rb") as f:
                self._send(200, f.read(), "text/html; charset=utf-8")
        elif self.path == "/tray" or self.path.startswith("/tray"):
            with open(os.path.join(HERE, "tray.html"), "rb") as f:
                self._send(200, f.read(), "text/html; charset=utf-8")
        elif self.path == "/api/shots":
            self._send(200, json.dumps(list_shots(), ensure_ascii=False))
        elif self.path.startswith("/shot?"):
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            name = (q.get("name") or [""])[0]
            p = resolve(name)                                     # 截图库 / 录屏库都找
            if p:
                self._send_file(p, CTYPE.get(os.path.splitext(p)[1].lower(), "application/octet-stream"))
            else:
                self._send(404, "not found", "text/plain")
        elif self.path.startswith("/thumb?"):
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            name = (q.get("name") or [""])[0]
            tp = thumb_path(name) if resolve(name) else None                                 # 录屏首帧封面
            if tp:
                with open(tp, "rb") as f:
                    self._send(200, f.read(), "image/png")
            else:
                self._send(404, "not found", "text/plain")
        elif self.path == "/api/state":
            with open(CONFIG, "r", encoding="utf-8") as f:
                cfg = json.load(f)
            base = cfg.get("models", {}).get("base_url", "http://localhost:11434")
            ok, models = ollama_models(base)
            self._send(200, json.dumps({
                "config": cfg,
                "ollama": {"running": ok, "models": models},
                "deps": deps_status(),
                "machine": machine_info(),
            }, ensure_ascii=False))
        elif self.path == "/api/dictionary":
            with open(CONFIG, "r", encoding="utf-8") as f:
                cfg = json.load(f)
            dictionary = cfg.get("speech_dictionary") or {"enabled": True, "scenes": []}
            self._send(200, json.dumps(dictionary, ensure_ascii=False))
        else:
            self._send(404, '{"error":"not found"}')

    def do_POST(self):
        if not self._host_ok():
            return
        data = self._body()
        if data is None:
            return
        try:
            self._post(data)
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
            self._send(500, json.dumps({"error": str(error) or "操作未完成"}, ensure_ascii=False))

    def _send_file(self, path, ctype):
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as f:
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(size))
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                while True:
                    chunk = f.read(1024 * 1024)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
        except OSError:
            pass

    def _post(self, data):
        if self.path == "/api/config":
            if not isinstance(data.get("tools"), dict) or not isinstance(data.get("models"), dict):
                self._send(400, '{"error":"配置不完整"}')
                return
            with CONFIG_LOCK:
                current = read_config()
                for key in PROTECTED_KEYS:
                    if key in current:
                        data[key] = current[key]
                    else:
                        data.pop(key, None)
                write_json_atomic(CONFIG, data)
            self._send(200, '{"ok":true}')
        elif self.path == "/api/dictionary":
            with CONFIG_LOCK:
                cfg = read_config()
                cfg["speech_dictionary"] = data
                write_json_atomic(CONFIG, cfg)
            self._send(200, '{"ok":true}')
        elif self.path == "/api/dictionary/add":
            term = re.sub(r"\s+", " ", str(data.get("term") or "")).strip(
                " ,，;；。.!！?？:\"'“”‘’()[]{}"
            )
            scene_id = str(data.get("scene_id") or "").strip()[:80]
            if not term or len(term) > 80:
                self._send(400, json.dumps({"error": "请先选中一个不超过 80 个字符的单词或术语"}, ensure_ascii=False))
                return
            cfg = read_config()
            scene = dictionary_scene(cfg, scene_id)
            _, existing = find_dictionary_entry(scene, term)
            existing_aliases = existing.get("aliases") if isinstance(existing, dict) else []
            if existing_aliases:
                aliases, source = existing_aliases, "existing"
            else:
                # 调用大模型可能要几十秒，不占着配置锁；生成完再重新读取最新配置合并写回。
                aliases, source = expand_dictionary_aliases(term, scene.get("name") or "通用", cfg)
            with CONFIG_LOCK:
                cfg = read_config()
                scene = dictionary_scene(cfg, scene_id)
                entry, created, changed = merge_dictionary_term(scene, term, aliases)
                write_json_atomic(CONFIG, cfg)
            self._send(200, json.dumps({
                "term": entry["term"],
                "aliases": entry["aliases"],
                "scene_id": scene.get("id") or "",
                "scene_name": scene.get("name") or "未命名场景",
                "created": created,
                "changed": changed,
                "source": source,
            }, ensure_ascii=False))
        elif self.path == "/api/dictionary/expand":
            term = re.sub(r"\s+", " ", str(data.get("term") or "")).strip()
            scene = re.sub(r"\s+", " ", str(data.get("scene") or "通用")).strip()[:60]
            if not term or len(term) > 80:
                self._send(400, json.dumps({"error": "请输入 1 到 80 个字符的标准词"}, ensure_ascii=False))
                return
            cfg = read_config()
            aliases, source = expand_dictionary_aliases(term, scene, cfg)
            self._send(200, json.dumps({"term": term, "aliases": aliases, "source": source}, ensure_ascii=False))
        elif self.path == "/api/pull":
            model = str(data.get("model") or "").strip()
            if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,80}(:[A-Za-z0-9._-]{1,40})?", model):
                self._send(400, json.dumps({"error": "模型名称无效"}, ensure_ascii=False))
                return
            running = PULL["proc"]
            if running is not None and running.poll() is None:
                self._send(409, json.dumps({"error": "已有模型正在下载"}, ensure_ascii=False))
                return
            # 后台下载，不阻塞；面板轮询已安装列表判断是否完成
            PULL["proc"] = subprocess.Popen([OLLAMA, "pull", model],
                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self._send(200, '{"ok":true}')
        elif self.path == "/api/shots/copy":
            p = resolve(data.get("name"))
            kind = {".png": "«class PNGf»", ".jpg": "JPEG picture", ".jpeg": "JPEG picture",
                    ".tiff": "TIFF picture", ".gif": "GIF picture"}.get(os.path.splitext(p or "")[1].lower())
            ok = False
            if p and kind:
                # 路径作为参数传入，不拼进脚本，避免文件名里的引号变成命令。
                script = "on run argv\nset the clipboard to (read (POSIX file (item 1 of argv)) as %s)\nend run" % kind
                ok = subprocess.run(["osascript", "-e", script, p], capture_output=True, timeout=20).returncode == 0
            self._send(200 if ok else 400, json.dumps({"ok": ok}))
        elif self.path == "/api/shots/open":          # 用默认程序打开(录屏→QuickTime 播放)
            p = resolve(data.get("name"))
            if p:
                subprocess.run(["open", p])
            self._send(200, '{"ok":true}')
        elif self.path == "/api/shots/reveal":        # 在访达里高亮这个文件
            p = resolve(data.get("name"))
            if p:
                subprocess.run(["open", "-R", p])
            self._send(200, '{"ok":true}')
        elif self.path == "/api/shots/delete":
            names = data.get("names") if isinstance(data.get("names"), list) else []
            if len(names) > 5000:
                self._send(400, json.dumps({"error": "一次最多删除 5000 项"}, ensure_ascii=False))
                return
            paths = [resolve(x) for x in names]
            paths = [p for p in paths if p]                # 截图库/录屏库都解析
            if paths:
                subprocess.run([AISHOT, "--trash"] + paths)   # 移到废纸篓(可还原)
            self._send(200, '{"ok":true}')
        else:
            self._send(404, '{"error":"not found"}')

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    http.server.ThreadingHTTPServer.allow_reuse_address = True
    http.server.ThreadingHTTPServer.daemon_threads = True
    with http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler) as httpd:
        print("控制面板已启动: http://127.0.0.1:%d" % PORT)
        httpd.serve_forever()
