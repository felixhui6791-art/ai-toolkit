import unittest

from ui.server import clean_dictionary_aliases, dictionary_fallback_aliases, expand_dictionary_aliases


class DictionaryExpansionTests(unittest.TestCase):
    def test_cleans_duplicates_target_and_explanations(self):
        aliases = clean_dictionary_aliases(
            "Codex",
            ["Codex", " codex ", "code x", "code   x", "扣戴克斯", "bad\nvalue"],
        )
        self.assertEqual(aliases, ["code x", "扣戴克斯", "bad value"])

    def test_generates_spaced_acronym_fallback(self):
        self.assertEqual(dictionary_fallback_aliases("PRD"), ["P R D"])

    def test_generates_camel_case_fallback(self):
        aliases = dictionary_fallback_aliases("ChatGPT")
        self.assertEqual(aliases, ["Chat GPT"])

    def test_fallback_does_not_invent_chinese_meanings(self):
        self.assertEqual(dictionary_fallback_aliases("北极星指标"), [])

    def test_uses_fallback_when_model_service_is_unavailable(self):
        cfg = {"models": {"base_url": "http://127.0.0.1:1", "text": "missing"}}
        aliases, source = expand_dictionary_aliases("PRD", "产品与业务", cfg, timeout=0.1)
        self.assertEqual((aliases, source), (["P R D"], "fallback"))


if __name__ == "__main__":
    unittest.main()
