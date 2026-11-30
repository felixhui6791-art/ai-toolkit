"""Opt-in macOS smoke test: creates temporary Finder/Chrome windows, never calls diskutil."""
import subprocess
import tempfile
import unittest
from pathlib import Path

from ui.mac_volumes import native_documents


def apple(source, *args):
    return subprocess.run(["/usr/bin/osascript", "-e", source, *args],
                          timeout=40, capture_output=True, text=True, check=True).stdout.strip()


class CloseWindowsSmoke(unittest.TestCase):
    def test_mixed_window_and_similarly_named_folder(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            base = Path(tmp).resolve()
            target, other = base / "U 测试", base / "U 测试-old"
            target.mkdir()
            other.mkdir()
            first, second = target / "盘内.html", other / "保留.html"
            first.touch()
            second.touch()
            finder, chrome = "com.apple.finder", "com.google.Chrome"
            try:
                apple('''on run argv
                    tell application id "com.apple.finder"
                        make new Finder window to (POSIX file (item 1 of argv) as alias)
                    end tell
                end run''', str(target))
                window_id = apple('''on run argv
                    tell application id "com.google.Chrome"
                        set w to make new window
                        set URL of active tab of w to item 1 of argv
                        make new tab at end of tabs of w with properties {URL:item 2 of argv}
                        return id of w
                    end tell
                end run''', first.as_uri(), second.as_uri())
                for app in (finder, chrome):
                    with self.assertRaisesRegex(ValueError, "仍有", msg=app):
                        native_documents(app, [str(target)], "verify")
                    native_documents(app, [str(target)], "close")
                    native_documents(app, [str(target)], "verify")
                self.assertEqual(apple('''on run argv
                    tell application id "com.google.Chrome"
                        set w to first window whose id is ((item 1 of argv) as integer)
                        return URL of tabs of w
                    end tell
                end run''', window_id), second.as_uri())
            finally:
                for app in (finder, chrome):
                    native_documents(app, [str(base)], "close")
