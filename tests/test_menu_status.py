import unittest
import ctypes
import io
import plistlib
from unittest.mock import patch

from ui.menu_status import memory_summary, process_samples, swap_usage, top_apps
from ui import process_memory


class MenuStatusTests(unittest.TestCase):
    def test_memory_uses_reported_page_size_and_excludes_file_cache(self):
        text = '''Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free: 40.
Pages active: 90.
Pages inactive: 110.
Pages speculative: 10.
File-backed pages: 80.
Anonymous pages: 130.
Pages purgeable: 20.
Pages wired down: 20.
Pages occupied by compressor: 30.
'''
        result = memory_summary(text, 300 * 16384)
        self.assertEqual(result["used"], 160 * 16384)
        self.assertEqual(result["percent"], 53)
        self.assertEqual(result["app"], 110 * 16384)
        self.assertEqual(result["cached"], 100 * 16384)
        self.assertEqual(result["available"], 140 * 16384)
        self.assertEqual(result["other"], 0)
        self.assertEqual(result["used"] + result["cached"] + result["free"], result["total"])
        self.assertEqual(memory_summary(text.replace("Pages active: 90.", "Pages active: 20."), 300 * 16384), result)
        extra = memory_summary(text, 310 * 16384)
        self.assertEqual(extra["used"], 170 * 16384)
        self.assertEqual(extra["other"], 10 * 16384)
        self.assertEqual(sum(extra[key] for key in ("app", "wired", "compressed", "other")), extra["used"])
        self.assertEqual(memory_summary(text.replace("16384", "4096"), 300 * 4096)["used"], 160 * 4096)
        with self.assertRaises(ValueError):
            memory_summary("unavailable", 1024)
        with self.assertRaises(ValueError):
            memory_summary("page size of 16384 bytes\nPages active: 100.", 1024)

    def test_swap_is_reported_separately_and_not_added_to_physical_memory(self):
        self.assertEqual(swap_usage("total = 1024.00M used = 12.50M free = 1011.50M (encrypted)"), int(12.5 * 1024 ** 2))
        self.assertEqual(swap_usage("used = 0.00M"), 0)
        with self.assertRaises(ValueError):
            swap_usage("unavailable")

    @patch("builtins.open", side_effect=OSError)
    def test_groups_helpers_under_parent_application_without_arguments(self, _):
        result = top_apps('''100 /Applications/Browser.app/Contents/MacOS/Browser
200 /Applications/Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper
250 /Applications/Another App.app/Contents/MacOS/Another App
999 /usr/libexec/other
''', memory_reader=lambda pid: pid * 1024)
        self.assertEqual([(app["name"], app["bytes"]) for app in result], [("Another App", 250 * 1024), ("Browser", 100 * 1024)])
        browser = result[1]
        self.assertEqual(browser["groupBytes"], 300 * 1024)
        self.assertEqual(browser["processCount"], 2)
        self.assertEqual(browser["mainCount"], 1)

    def test_main_executable_is_matched_to_the_bundle_not_any_direct_child(self):
        info = plistlib.dumps({"CFBundleExecutable": "Main"})
        with patch("builtins.open", return_value=io.BytesIO(info)):
            row = top_apps('''12 1.2 /Applications/A.app/Contents/MacOS/Main
13 55.5 /Applications/A.app/Contents/MacOS/Worker
13 55.5 /Applications/A.app/Contents/MacOS/Worker
''', with_cpu=True, memory_reader={12: 4096, 13: 8192}.get)[0]
        self.assertEqual(row["bytes"], 4096)
        self.assertEqual(row["cpu"], 1.2)
        self.assertEqual(row["groupBytes"], 12288)
        self.assertEqual(row["groupCPU"], 56.7)
        self.assertEqual(row["processCount"], 2)
        self.assertEqual([(process["pid"], process["main"]) for process in row["processes"]], [(12, True), (13, False)])
        self.assertEqual(row["processes"][1]["name"], "Worker")

    def test_process_details_include_independent_background_services_without_double_sampling(self):
        reads = []
        def memory(pid):
            reads.append(pid)
            return None if pid == 2 else pid * 1024
        samples = process_samples('''10 2.0 /Applications/A.app/Contents/MacOS/Main
11 3.0 /Applications/A.app/Contents/Helpers/Worker
99 5.5 /usr/local/bin/ollama
99 5.5 /usr/local/bin/ollama
2 0.0 /usr/libexec/protected
invalid output
''', with_cpu=True, memory_reader=memory)
        self.assertEqual(reads, [10, 11, 99, 2])

        self.assertEqual(len(samples), 4)
        service = next(item for item in samples if item["pid"] == 99)
        self.assertEqual(service["name"], "ollama")
        self.assertIsNone(service["app"])
        self.assertEqual(service["bytes"], 99 * 1024)
        with patch("builtins.open", side_effect=OSError):
            apps = top_apps("", with_cpu=True, samples=samples)
        self.assertEqual(len(apps), 1)
        self.assertEqual(len(apps[0]["processes"]), 2)
        self.assertEqual(reads, [10, 11, 99, 2])

    def test_windows_compatibility_process_keeps_full_path_but_has_a_readable_name(self):
        sample = process_samples(r"12 2.0 Z:\Apps\Game\Game.exe", with_cpu=True, memory_reader=lambda _: 4096)[0]
        self.assertEqual(sample["name"], "Game.exe")
        self.assertEqual(sample["path"], r"Z:\Apps\Game\Game.exe")

    @patch("builtins.open", side_effect=OSError)
    def test_unreadable_or_exited_process_is_not_replaced_with_rss_or_zero(self, _):
        row = top_apps('''10 /Applications/A.app/Contents/MacOS/Main
11 /Applications/A.app/Contents/Helpers/Worker
''', memory_reader={10: None, 11: 8192}.get)[0]
        self.assertIsNone(row["bytes"])
        self.assertTrue(row["groupPartial"])
        self.assertEqual(row["groupBytes"], 8192)
        row = top_apps('10 /Applications/A.app/Contents/MacOS/Main', memory_reader=lambda _: None)[0]
        self.assertIsNone(row["groupBytes"])

    def test_native_reader_uses_footprint_not_resident_size(self):
        class Library:
            def proc_pid_rusage(self, pid, flavor, pointer):
                self.pid, self.flavor = pid, flavor
                value = ctypes.cast(pointer, ctypes.POINTER(process_memory.RUsageInfoV0)).contents
                value.resident_size = 100000
                value.phys_footprint = 12345
                return 0
        lib = Library()
        with patch.object(process_memory, "library", return_value=lib):
            self.assertEqual(process_memory.physical_memory(10), 12345)
        self.assertEqual((lib.pid, lib.flavor), (10, 0))
        lib.proc_pid_rusage = lambda *args: -1
        with patch.object(process_memory, "library", return_value=lib):
            self.assertIsNone(process_memory.physical_memory(10))

    @patch("ui.menu_status.os.getuid", return_value=501)
    @patch("builtins.open", side_effect=OSError)
    def test_process_ownership_uses_bundle_or_same_user_ancestry(self, *_):
        samples = process_samples('''12 1 501 1.0 /Applications/Editor.app/Contents/MacOS/Editor
13 12 501 2.0 /Applications/Editor.app/Contents/XPCServices/Agent.xpc/Contents/MacOS/Agent
14 12 501 3.0 /usr/local/bin/node
15 14 501 4.0 /usr/local/bin/python3
16 12 0 0.0 /usr/local/bin/root-helper
17 1 501 0.0 /opt/homebrew/bin/ollama
18 1 501 0.0 /usr/libexec/shared-service
19 20 501 0.0 /tmp/cycle-a
20 19 501 0.0 /tmp/cycle-b
21 99 501 0.0 /tmp/missing-parent
''', with_cpu=True, with_identity=True, memory_reader=lambda pid: pid * 1024)
        by_pid = {row['pid']: row for row in samples}
        self.assertEqual([row['pid'] for row in samples if row['app']], [12, 13, 14, 15])
        self.assertEqual(by_pid[14]['ownerSource'], 'parent')
        self.assertEqual(by_pid[13]['ownerSource'], 'bundle')
        self.assertEqual(by_pid[16]['memoryClass'], 'system')
        self.assertEqual(by_pid[17]['memoryClass'], 'background')
        self.assertEqual(by_pid[18]['memoryClass'], 'system')
        self.assertIsNone(by_pid[19]['app'])
        self.assertIsNone(by_pid[21]['app'])
        app = top_apps('', limit=None, with_cpu=True, samples=samples)[0]
        self.assertEqual(app['processCount'], 4)
        self.assertEqual(app['groupBytes'], sum(pid * 1024 for pid in (12, 13, 14, 15)))
        self.assertEqual(app['mainCount'], 1)
        self.assertTrue(by_pid[12]['main'])

    def test_process_snapshot_retains_every_row_and_unknown_memory(self):
        output = '\n'.join(f'{pid} 1 501 0.0 /opt/bin/service-{pid}' for pid in range(10, 1010))
        samples = process_samples(output, with_cpu=True, with_identity=True, memory_reader=lambda _: None)
        self.assertEqual(len(samples), 1000)
        self.assertTrue(all(row['bytes'] is None for row in samples))


if __name__ == "__main__":
    unittest.main()
