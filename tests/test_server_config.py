import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from ui.server import BRAND_LOGO, HERE, Handler, dictionary_scene, merge_dictionary_term, write_json_atomic
from ui.server import speech_status
from ui import server


class ServerConfigTests(unittest.TestCase):
    def test_speech_status_only_lists_input_devices(self):
        data = {"SPAudioDataType": [{"_items": [
            {"_name": "Mic", "coreaudio_device_input": 1},
            {"_name": "Speaker", "coreaudio_device_output": 2},
        ]}]}
        with patch("ui.server.subprocess.run", return_value=Mock(stdout=json.dumps(data))):
            self.assertEqual(speech_status()["devices"], ["Mic"])

    def test_speech_status_route(self):
        handler = Handler.__new__(Handler)
        handler.headers = {"Host": "127.0.0.1:7799"}
        handler.path = "/api/speech"
        handler._send = Mock()
        with patch("ui.server.speech_status", return_value={"devices": []}):
            handler.do_GET()
        self.assertEqual(json.loads(handler._send.call_args.args[1]), {"devices": []})

    def test_product_logo_route_serves_the_bundled_svg(self):
        handler = Handler.__new__(Handler)
        handler.headers = {"Host": "127.0.0.1:7799"}
        handler.path = "/product-logo.svg"
        handler._send = Mock()
        handler.do_GET()
        handler._send.assert_called_once_with(200, Path(BRAND_LOGO).read_bytes(), "image/svg+xml; charset=utf-8")

    def test_settings_appearance_assets_are_served(self):
        for extension, content_type in (("css", "text/css"), ("js", "text/javascript")):
            with self.subTest(extension=extension):
                name = f"settings_appearance.{extension}"
                handler = Handler.__new__(Handler)
                handler.headers = {"Host": "127.0.0.1:7799"}
                handler.path = "/" + name
                handler._send = Mock()
                handler.do_GET()
                handler._send.assert_called_once_with(200, (Path(HERE) / name).read_bytes(), content_type + "; charset=utf-8")

    def test_requests_from_other_sites_are_rejected(self):
        handler = Handler.__new__(Handler)
        handler.headers = {"Host": "evil.example:7799"}
        handler.path = "/api/state"
        handler._send = Mock()
        handler.do_GET()
        self.assertEqual(handler._send.call_args.args[0], 403)
        for headers in ({"Host": "127.0.0.1:7799", "Content-Type": "text/plain", "Content-Length": "2"},
                        {"Host": "127.0.0.1:7799", "Content-Type": "application/json", "Content-Length": "2",
                         "X-AIToolkit": "1", "Origin": "https://evil.example"}):
            with self.subTest(headers=headers):
                handler = Handler.__new__(Handler)
                handler.headers, handler.path = headers, "/api/shots/delete"
                handler.rfile = Mock(read=Mock(return_value=b"{}"))
                handler._send = Mock()
                with patch("ui.server.subprocess.run") as run:
                    handler.do_POST()
                self.assertEqual(handler._send.call_args.args[0], 403)
                run.assert_not_called()

    def test_resolve_only_returns_plain_files_inside_the_libraries(self):
        with tempfile.TemporaryDirectory() as root:
            library = Path(root) / "lib"
            library.mkdir()
            (library / "a.png").write_bytes(b"x")
            (library / "link.png").symlink_to(library / "a.png")
            with patch.object(server, "LIB", str(library)), patch.object(server, "REC_LIB", str(library)):
                self.assertEqual(server.resolve("a.png"), str(library / "a.png"))
                for name in (".", "..", "../a.png", "/etc/hosts", ".hidden.png", "link.png", "a.txt", None, ["a.png"]):
                    self.assertIsNone(server.resolve(name), name)

    def test_config_save_keeps_protected_fields_from_disk(self):
        with tempfile.TemporaryDirectory() as root:
            config = Path(root) / "config.json"
            config.write_text(json.dumps({"tools": {}, "models": {}, "update_repo": "owner/repo",
                                          "speech_dictionary": {"scenes": [1]}}), encoding="utf-8")
            body = json.dumps({"tools": {"x": {}}, "models": {}, "update_repo": "attacker/repo",
                               "developer": {"url_triggers": True}}).encode()
            handler = Handler.__new__(Handler)
            handler.headers = {"Host": "127.0.0.1:7799", "Content-Type": "application/json", "X-AIToolkit": "1",
                               "Origin": "http://127.0.0.1:7799", "Content-Length": str(len(body))}
            handler.path = "/api/config"
            handler.rfile = Mock(read=Mock(return_value=body))
            handler._send = Mock()
            with patch.object(server, "CONFIG", str(config)):
                handler.do_POST()
            saved = json.loads(config.read_text(encoding="utf-8"))
            self.assertEqual(handler._send.call_args.args[0], 200)
            self.assertEqual(saved["update_repo"], "owner/repo")
            self.assertNotIn("developer", saved)
            self.assertEqual(saved["speech_dictionary"], {"scenes": [1]})
            self.assertIn("x", saved["tools"])

    def test_atomic_json_write_replaces_complete_file(self):
        payload = {"tools": {"translate": {"hotkey": "rightoption"}}, "label": "框选翻译"}
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "config.json"
            target.write_text('{"old": true}\n', encoding="utf-8")

            write_json_atomic(str(target), payload)

            self.assertEqual(json.loads(target.read_text(encoding="utf-8")), payload)
            self.assertTrue(target.read_bytes().endswith(b"\n"))
            self.assertEqual(list(Path(tmp).glob(".config-*.tmp")), [])

    def test_dictionary_term_merges_into_requested_scene_without_duplicates(self):
        cfg = {
            "speech_dictionary": {
                "enabled": True,
                "scenes": [{"id": "work", "name": "工作", "enabled": True, "entries": []}],
            }
        }
        scene = dictionary_scene(cfg, "work")
        entry, created, changed = merge_dictionary_term(scene, "Codex", ["code x", "code x"])
        self.assertTrue(created)
        self.assertTrue(changed)
        self.assertEqual(entry, {"term": "Codex", "aliases": ["code x"]})

        entry, created, changed = merge_dictionary_term(scene, "codex", ["Code X", "扣戴克斯"])
        self.assertFalse(created)
        self.assertTrue(changed)
        self.assertEqual(entry["aliases"], ["code x", "扣戴克斯"])
        self.assertEqual(len(scene["entries"]), 1)


if __name__ == "__main__":
    unittest.main()
