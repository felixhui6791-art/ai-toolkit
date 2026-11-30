import unittest

from core.transcribe import apply_speech_dictionary


class SpeechDictionaryTests(unittest.TestCase):
    def config(self, scenes, enabled=True):
        return {"speech_dictionary": {"enabled": enabled, "scenes": scenes}}

    def test_applies_enabled_scenes_and_canonicalizes_case(self):
        cfg = self.config([
            {
                "name": "AI 与开发",
                "enabled": True,
                "entries": [
                    {"term": "ChatGPT", "aliases": ["chat gpt", "查特GPT"]},
                    {"term": "Codex", "aliases": ["code x", "扣戴克斯"]},
                ],
            }
        ])
        self.assertEqual(
            apply_speech_dictionary("用chat gpt打开扣戴克斯。", cfg),
            "用ChatGPT打开Codex。",
        )

    def test_ignores_disabled_dictionary_and_scenes(self):
        scenes = [{"enabled": False, "entries": [{"term": "MVP", "aliases": ["最小版本"]}]}]
        self.assertEqual(apply_speech_dictionary("先做最小版本", self.config(scenes)), "先做最小版本")
        self.assertEqual(apply_speech_dictionary("chat gpt", self.config(scenes, enabled=False)), "chat gpt")

    def test_ascii_alias_uses_word_boundaries(self):
        cfg = self.config([
            {"enabled": True, "entries": [{"term": "AI", "aliases": ["ai"]}]}
        ])
        self.assertEqual(apply_speech_dictionary("AI in chair and ai tools", cfg), "AI in chair and AI tools")

    def test_replacements_do_not_cascade(self):
        cfg = self.config([
            {
                "enabled": True,
                "entries": [
                    {"term": "Codex", "aliases": ["扣戴克斯"]},
                    {"term": "代码助手", "aliases": ["Codex"]},
                ],
            }
        ])
        self.assertEqual(apply_speech_dictionary("打开扣戴克斯", cfg), "打开Codex")

    def test_accepts_compact_string_entries(self):
        cfg = self.config([
            {"enabled": True, "entries": ["PRD = P R D，屁阿迪"]}
        ])
        self.assertEqual(apply_speech_dictionary("评审P R D和屁阿迪", cfg), "评审PRD和PRD")


if __name__ == "__main__":
    unittest.main()
