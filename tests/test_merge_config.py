import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class MergeConfigTests(unittest.TestCase):
    def test_preserves_user_speech_dictionary(self):
        old = {
            "speech": {"denoise": False, "vad": True, "scene_id": "mine"},
            "speech_dictionary": {
                "enabled": True,
                "scenes": [{"id": "mine", "name": "我的场景", "enabled": True, "entries": []}],
            }
        }
        new = {
            "speech_dictionary": {
                "enabled": True,
                "scenes": [{"id": "default", "name": "新版默认", "enabled": True, "entries": []}],
            },
            "tools": {},
        }
        with tempfile.TemporaryDirectory() as tmp:
            old_path = Path(tmp) / "old.json"
            new_path = Path(tmp) / "new.json"
            old_path.write_text(json.dumps(old, ensure_ascii=False), encoding="utf-8")
            new_path.write_text(json.dumps(new, ensure_ascii=False), encoding="utf-8")
            subprocess.run(
                [sys.executable, str(ROOT / "core" / "merge_config.py"), str(old_path), str(new_path)],
                check=True,
                capture_output=True,
                text=True,
            )
            merged = json.loads(new_path.read_text(encoding="utf-8"))
        self.assertEqual(merged["speech_dictionary"], old["speech_dictionary"])
        self.assertEqual(merged["speech"], old["speech"])


class PublicConfigTests(unittest.TestCase):
    def test_public_default_drops_personal_settings(self):
        sys.path.insert(0, str(ROOT / "core"))
        from make_default_config import public_config
        config = {"speech": {"microphone": "张三的 AirPods", "scene_id": "custom", "vad": True},
                  "audio_device_index": "3", "developer": {"url_triggers": True},
                  "models": {"base_url": "http://192.168.1.5:11434", "text": "qwen3:14b", "speech": "whisper-turbo"},
                  "speech_dictionary": {"scenes": [{"id": "general", "entries": [{"term": "OpenAI"}]},
                                                   {"id": "custom", "entries": [{"term": "我的私人词"}]}]},
                  "update_repo": "owner/repo", "tools": {"polish": {"hotkey": "alt+p"}}}
        public = public_config(config)
        self.assertEqual(public["speech"]["microphone"], "")
        self.assertEqual(public["audio_device_index"], "0")
        self.assertEqual(public["developer"], {"url_triggers": False})
        self.assertEqual(public["models"]["base_url"], "http://localhost:11434")
        self.assertEqual(public["models"]["speech"], "sensevoice-small")
        self.assertEqual(public["speech_dictionary"]["scenes"][1]["entries"], [])
        self.assertEqual(public["speech_dictionary"]["scenes"][0]["entries"], [{"term": "OpenAI"}])
        self.assertEqual(public["update_repo"], "owner/repo")
        self.assertEqual(config["speech"]["microphone"], "张三的 AirPods", "source config must not be modified")

    def test_merge_keeps_user_tool_settings_and_custom_tools(self):
        sys.path.insert(0, str(ROOT / "core"))
        from merge_config import merge
        old = {"tools": {"gif": {"name": "旧名", "hotkey": "alt+x", "max_width": 800, "fps": 15},
                         "mine": {"name": "我的工具"}}, "presets": {"mine": "提示"}}
        new = {"tools": {"gif": {"name": "GIF录制", "hotkey": "alt+shift+g", "max_width": 480},
                         "record": {"name": "录屏"}}, "presets": {"polish": "润色"}}
        merged = merge(old, new)
        self.assertEqual(merged["tools"]["gif"], {"name": "GIF录制", "hotkey": "alt+x", "max_width": 800, "fps": 15})
        self.assertIn("mine", merged["tools"]); self.assertIn("record", merged["tools"])
        self.assertEqual(merged["presets"], {"polish": "润色", "mine": "提示"})

    def test_fill_creates_missing_config_and_leaves_unchanged_config_alone(self):
        sys.path.insert(0, str(ROOT / "core"))
        from merge_config import fill
        with tempfile.TemporaryDirectory() as tmp:
            default = Path(tmp) / "default.json"; config = Path(tmp) / "config.json"
            default.write_text(json.dumps({"tools": {"a": {"name": "A"}}, "speech_dictionary": {"scenes": [{"entries": []}]}}), encoding="utf-8")
            fill(str(config), str(default))
            self.assertEqual(json.loads(config.read_text(encoding="utf-8"))["tools"], {"a": {"name": "A"}})
            before = config.stat().st_mtime_ns
            fill(str(config), str(default))
            self.assertEqual(config.stat().st_mtime_ns, before)
            config.write_text("{broken", encoding="utf-8")
            fill(str(config), str(default))
            self.assertEqual(config.read_text(encoding="utf-8"), "{broken")


class FillKeepsUserEditsTests(unittest.TestCase):
    def test_fill_only_adds_missing_values(self):
        sys.path.insert(0, str(ROOT / "core"))
        from merge_config import add_missing
        current = {"tools": {"polish": {"name": "我的润色", "desc": "改过的说明", "hotkey": "alt+p"}},
                   "presets": {"polish": "我改过的提示词"}}
        defaults = {"tools": {"polish": {"name": "划词润色", "desc": "默认说明", "hotkey": "alt+p", "kind": "text"},
                              "gif": {"name": "GIF录制"}},
                    "presets": {"polish": "默认提示词", "summarize": "总结"}, "live_translate": {"speech_rate": 1}}
        merged = add_missing(current, defaults)
        self.assertEqual(merged["tools"]["polish"], {"name": "我的润色", "desc": "改过的说明", "hotkey": "alt+p", "kind": "text"})
        self.assertIn("gif", merged["tools"])
        self.assertEqual(merged["presets"], {"polish": "我改过的提示词", "summarize": "总结"})
        self.assertEqual(merged["live_translate"], {"speech_rate": 1})
        self.assertEqual(current["tools"]["polish"].get("kind"), None, "input must not be modified")


if __name__ == "__main__":
    unittest.main()
