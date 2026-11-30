import errno
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from ui import mac_manager as manager
from ui import disk_inspector
from ui.menu_status import top_apps


class MacManagerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name).resolve()
        self.root = self.home / "Downloads"
        self.root.mkdir()
        self.index = self.home / "disk.sqlite"
        home = patch.object(manager, "HOME", self.home)
        home.start()
        self.addCleanup(home.stop)

    def file(self, name, content=b"same"):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        return path

    def test_duplicate_scan_hashes_content_and_skips_links_packages_and_hidden(self):
        a = self.file("a.txt")
        b = self.file("folder/b.txt")
        self.file("different.txt", b"else")
        self.file(".hidden.txt")
        self.file("package.app/inside.txt")
        (self.root / "alias.txt").symlink_to(a)
        os.link(a, self.root / "hardlink.txt")
        rows = manager.scoped_scan("duplicates", self.root, manager.Budget(), 1)
        names = {Path(row["path"]).name for row in rows}
        self.assertEqual(len(names), 2)
        self.assertIn(b.name, names)
        self.assertTrue(names & {"a.txt", "hardlink.txt"})
        self.assertEqual(len({row["group"] for row in rows}), 1)

    def test_large_scan_threshold_and_disk_drill(self):
        self.file("small.txt", b"x")
        nested = self.file("sub/big.mov", b"x" * 16)
        result = manager.scoped_scan("large", self.root, manager.Budget(), 12)
        self.assertEqual([row["path"] for row in result], [str(nested)])
        disk = manager.scan_disk(str(self.root), self.index)
        folder = next(row for row in disk["rows"] if row["directory"])
        self.assertTrue(folder["drill"])
        self.assertFalse(folder["movable"])
        self.assertEqual(folder["bytes"], nested.stat().st_blocks * 512)

    def test_disk_includes_child_allocations_and_does_not_count_mirror_or_hardlink_twice(self):
        file = self.file("Users/local/movie.mov", b"x" * 8192)
        self.file("Applications/Sample.app/Contents/data", b"test")
        self.file("System/Volumes/Data/duplicate.mov", b"x" * 8192)
        os.link(file, self.root / "Applications" / "linked.mov")
        (self.root / "alias").symlink_to(file.parent, target_is_directory=True)
        with patch.object(manager, "DISK_EXCLUDED", {str(self.root / "System/Volumes")}):
            rows = manager.scan_disk(str(self.root), self.index)["rows"]
        by_name = {row["name"]: row for row in rows}
        self.assertEqual(set(by_name), {"Users", "Applications", "System", "alias"})
        self.assertFalse(by_name["alias"]["drill"])
        self.assertEqual(by_name["System"]["bytes"], 0)
        self.assertEqual(sum(r["bytes"] for r in rows), file.stat().st_blocks * 512
                         + (self.root / "Applications/Sample.app/Contents/data").stat().st_blocks * 512)
        users = by_name["Users"]
        self.assertEqual((users["folders"], users["files"]), (1, 0))
        self.assertEqual(manager.disk_page(self.index, users["node"])["rows"][0]["name"], "local")
        apps = manager.disk_page(self.index, by_name["Applications"]["node"])["rows"]
        app = next(row for row in apps if row["package"])
        self.assertTrue(app["drill"])
        self.assertFalse(app["movable"])

    def test_disk_navigation_only_reads_the_snapshot_at_every_depth(self):
        self.file("A/B/C/original.txt")
        result = manager.scan_disk(str(self.root), self.index)
        self.file("A/B/C/added-after-scan.txt")
        with patch.object(manager.os, "scandir", side_effect=AssertionError("navigation must not scan")):
            rows = result["rows"]
            for name in ("A", "B", "C"):
                self.assertEqual([row["name"] for row in rows], [name])
                rows = manager.disk_page(self.index, rows[0]["node"])["rows"]
            self.assertEqual([row["name"] for row in rows], ["original.txt"])
            self.assertEqual(manager.disk_page(self.index, 1), result)

    def test_disk_scan_lists_all_entries_through_pages_and_preserves_totals(self):
        files = [self.file(f"{index}.txt", b"data" * (index + 1)) for index in range(405)]
        result = manager.scan_disk(str(self.root), self.index)
        self.assertFalse(result["partial"])
        self.assertEqual(result["count"], len(files))
        self.assertEqual(len(result["rows"]), 400)
        self.assertEqual(result["nextOffset"], 400)
        last = manager.disk_page(self.index, 1, result["nextOffset"])
        self.assertIsNone(last["nextOffset"])
        self.assertEqual({row["path"] for row in result["rows"] + last["rows"]}, {str(file) for file in files})
        self.assertEqual(result["bytes"], sum(path.stat().st_blocks * 512 for path in files))
        budget = manager.Budget(seconds=None, limit=None)
        budget.seen = 10_000_000
        self.assertTrue(budget.available())

    def test_disk_inspector_samples_the_index_and_never_walks_the_directory(self):
        for index in range(30):
            self.file(f"Projects/{index}.txt")
        root = manager.scan_disk(str(self.root), self.index)
        folder = root["rows"][0]
        self.file("Projects/not-indexed.txt")
        with (patch.object(manager.os, "scandir", side_effect=AssertionError("must not scan")),
              patch.object(disk_inspector, "analyze", return_value={"summary": "ok"}) as model):
            result = manager.inspect_disk(self.index, "folder", folder)
        payload, _ = model.call_args.args
        self.assertEqual(result["summary"], "ok")
        self.assertEqual(payload["文件与其他项目数"], 30)
        self.assertEqual(len(payload["本层样本"]), 24)
        self.assertNotIn("not-indexed.txt", {row["名称"] for row in payload["本层样本"]})

    def test_disk_inspector_only_samples_matching_allowed_text(self):
        example = self.file("meeting.md", b"x" * (disk_inspector.SAMPLE_BYTES + 100))
        changed = self.file("changed.txt", b"old")
        self.file("meeting.pdf", b"binary")
        self.file("passwords.txt", b"secret")
        self.file("invalid.txt", b"\xff\x00")
        (self.root / "link.txt").symlink_to(example)
        result = manager.scan_disk(str(self.root), self.index)
        changed.write_bytes(b"updated after scan")
        with patch.object(disk_inspector, "analyze", return_value={"summary": "ok"}) as model:
            for row in result["rows"]:
                manager.inspect_disk(self.index, "file", row)
                payload, source = model.call_args.args
                if row["name"] == "meeting.md":
                    self.assertEqual(payload["开头的文本片段"], "x" * disk_inspector.SAMPLE_BYTES)
                    self.assertIn("开头", source)
                else:
                    self.assertNotIn("开头的文本片段", payload)
                    self.assertIn("未读取正文", source)

    def test_disk_inspector_rejects_remote_endpoints(self):
        self.assertEqual(disk_inspector.local_endpoint("http://localhost:11434/"), "http://127.0.0.1:11434")
        for endpoint in ("https://ollama.com", "http://localhost.example.com", "http://user@localhost"):
            with self.assertRaisesRegex(ValueError, "仅支持本机 Ollama"):
                disk_inspector.local_endpoint(endpoint)

    def test_disk_scan_separates_permission_denials_from_other_errors(self):
        self.file("ok/value.txt")
        self.file("denied/value.txt")
        self.file("io-error/value.txt")
        scandir = os.scandir

        def simulate_errors(path):
            if Path(path).name == "denied":
                raise PermissionError(errno.EPERM, "denied")
            if Path(path).name == "io-error":
                raise OSError(errno.EIO, "read error")
            return scandir(path)

        with patch.object(manager.os, "scandir", side_effect=simulate_errors):
            result = manager.scan_disk(str(self.root), self.index)
        self.assertEqual(result["denied"], 1)
        self.assertEqual(result["skipped"], 2)
        self.assertFalse(result["partial"])
        denied = next(row for row in result["rows"] if row["name"] == "denied")
        self.assertTrue(denied["incomplete"])
        self.assertEqual(manager.disk_page(self.index, denied["node"])["denied"], 1)

    def test_remove_disk_rows_updates_snapshot_ancestors_without_rescanning(self):
        file = self.file("A/B/file.txt")
        root = manager.scan_disk(str(self.root), self.index)
        folder = manager.disk_page(self.index, root["rows"][0]["node"])
        nested = manager.disk_page(self.index, folder["rows"][0]["node"])
        row = nested["rows"][0]
        self.assertEqual(row["signature"], manager.signature(file.stat()))
        with patch.object(manager.os, "scandir", side_effect=AssertionError("must not scan")):
            manager.remove_disk_rows(self.index, [row], [{"ok": True}])
            self.assertEqual(manager.disk_page(self.index, nested["node"])["count"], 0)
            self.assertEqual(manager.disk_page(self.index, 1)["bytes"], 0)

    def test_disk_progress_reports_counts_and_current_directory_at_a_limited_rate(self):
        calls = []
        with patch.object(manager.time, "monotonic", side_effect=[0, 0.2, 0.6, 0.7]):
            budget = manager.Budget(seconds=None, limit=None, progress=lambda *values: calls.append(values))
            for seen in (2048, 4096, 6144):
                budget.seen = seen
                budget.denied = 3
                self.assertTrue(budget.available(self.root))
        self.assertEqual(calls, [(4096, 3, self.root)])

    @patch.object(manager, "run")
    @patch.object(manager.os, "access", return_value=True)
    def test_trash_revalidates_identity_scope_and_preserved_copy(self, _access, run):
        a = self.file("a.txt")
        b = self.file("b.txt")
        rows = [manager.make_row(path, path.stat(), group=1) for path in (a, b)]
        self.assertFalse(manager.trash("duplicates", rows, rows, str(self.root))["results"][0]["ok"])
        run.assert_not_called()
        self.assertTrue(manager.trash("duplicates", rows[:1], rows[1:], str(self.root))["results"][0]["ok"])
        run.assert_called_once_with(["/usr/bin/trash", str(a)], timeout=20)
        run.reset_mock()
        b.write_bytes(b"modified")
        self.assertFalse(manager.trash("duplicates", rows[:1], rows[1:], str(self.root))["results"][0]["ok"])
        a.unlink()
        a.symlink_to(b)
        self.assertFalse(manager.trash("large", rows[:1], [], str(self.root))["results"][0]["ok"])
        run.assert_not_called()

    @patch.object(manager, "run")
    @patch.object(manager.os, "access", return_value=True)
    def test_privacy_only_lists_cache_and_does_not_move_running_browser_data(self, _access, run):
        profile = self.home / "Library/Caches/Google/Chrome/Default"
        cache = profile / "Cache"
        cache.mkdir(parents=True)
        (cache / "cache-data").write_bytes(b"cache")
        (profile / "Cookies").write_bytes(b"private")
        rows = manager.cache_scan("privacy", manager.Budget())
        self.assertEqual([row["name"] for row in rows], ["Cache"])
        run.return_value = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome\n"
        self.assertFalse(manager.trash("privacy", rows, [], None)["results"][0]["ok"])
        self.assertEqual(run.call_count, 1)

    def test_junk_groups_only_allowlisted_caches_and_reports(self):
        paths = [
            "Library/Caches/Homebrew/package.tar.gz",
            "Library/Caches/pip/http/cache-data",
            "Library/Developer/Xcode/DerivedData/Build/cache-data",
            "Library/Logs/DiagnosticReports/example.ips",
            "Library/Caches/Google/Chrome/Default/Cache/cache-data",
            "Library/Caches/Google/Chrome/Profile 1/Code Cache/cache-data",
            "Library/Caches/Firefox/Profiles/test.default/cache2/cache-data",
        ]
        for name in paths + [
            "Library/Caches/Google/Chrome/Default/Cookies",
            "Library/Caches/Google/Chrome/Default/History",
            "Library/Caches/Google/Chrome/Default/Login Data",
            "Library/Logs/DiagnosticReports/keep.txt",
            "Library/Application Support/example/user-data",
        ]:
            path = self.home / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"test")
        self.file("personal.txt")
        (self.home / "Library/Caches/pip/linked").symlink_to(self.root, target_is_directory=True)
        rows = manager.cache_scan("junk", manager.Budget())
        self.assertEqual({row["junkGroup"] for row in rows}, {"system", "apps", "web"})
        self.assertEqual(len(rows), len(paths))
        self.assertTrue(all(row["detail"] and row["bytes"] > 0 and not row["incomplete"] for row in rows))
        web = [row for row in rows if row["junkGroup"] == "web"]
        self.assertEqual({row["name"] for row in web}, {"Cache", "Code Cache", "cache2"})
        self.assertEqual({row["bundle"] for row in web}, {"com.google.Chrome", "org.mozilla.firefox"})
        self.assertEqual(next(row for row in rows if row["category"] == "Xcode 构建缓存")["bundle"], "com.apple.dt.Xcode")
        self.assertFalse(any("personal.txt" in row["path"] or row["name"] == "linked" for row in rows))

    def test_junk_scan_has_no_time_entry_or_result_cap(self):
        cache = self.home / "Library/Caches/Homebrew"
        cache.mkdir(parents=True)
        for index in range(505):
            (cache / f"package-{index}.tar.gz").write_bytes(b"cache")
        original = manager.cache_scan
        progress = []

        def inspect_budget(mode, budget):
            self.assertIsNone(budget.deadline)
            self.assertIsNone(budget.limit)
            budget.seen = 200_000
            budget.last_report -= 30
            self.assertTrue(budget.available(cache))
            return original(mode, budget)

        with patch.object(manager, "cache_scan", side_effect=inspect_budget):
            result = manager.scan("junk", progress=lambda *values: progress.append(values))
        self.assertEqual(len(result["rows"]), 505)
        self.assertEqual(result["count"], 505)
        self.assertGreater(result["scanned"], 200_000)
        self.assertFalse(result["partial"])
        self.assertEqual(result["bytes"], sum(row["bytes"] for row in result["rows"]))
        self.assertEqual(progress, [(200_000, 0, cache)])
        with patch.object(manager, "cache_scan", return_value=result["rows"]):
            privacy = manager.scan("privacy")
        self.assertEqual(len(privacy["rows"]), 505)
        self.assertFalse(privacy["partial"])

    def test_all_file_scans_use_unbounded_budgets_and_return_every_result(self):
        rows = [dict(name=str(index), path=str(self.root / str(index)), bytes=4096) for index in range(505)]
        for mode, scanner in (("large", "scoped_scan"), ("duplicates", "scoped_scan"),
                              ("apps", "app_scan"), ("startup", "startup_scan"), ("privacy", "cache_scan")):
            with self.subTest(mode=mode):
                progress = lambda *values: None

                def scan_all(*args):
                    budget = next(arg for arg in args if isinstance(arg, manager.Budget))
                    self.assertIsNone(budget.deadline)
                    self.assertIsNone(budget.limit)
                    self.assertIsNone(budget.hash_limit)
                    self.assertIs(budget.progress, progress)
                    budget.seen = 200_000
                    budget.hashed = 8 * 1024 ** 3
                    self.assertTrue(budget.available())
                    return (rows, None) if mode == "startup" else rows

                with patch.object(manager, scanner, side_effect=scan_all):
                    result = manager.scan(mode, str(self.root), progress)
                self.assertEqual(len(result["rows"]), 505)
                self.assertEqual(result["count"], 505)
                self.assertFalse(result["partial"])
                self.assertEqual(result["bytes"], 505 * 4096)

    def test_duplicate_groups_larger_than_400_are_not_dropped(self):
        for index in range(405):
            self.file(f"duplicate-{index}.txt", b"identical")
        self.file("second/a.txt", b"second")
        self.file("second/b.txt", b"second")
        result = manager.scan("duplicates", str(self.root))
        self.assertEqual(len(result["rows"]), 407)
        groups = {}
        for row in result["rows"]:
            groups[row["group"]] = groups.get(row["group"], 0) + 1
        self.assertEqual(sorted(groups.values()), [2, 405])
        self.assertFalse(result["partial"])

    def test_duplicate_hashing_continues_past_six_gib_and_reports_progress(self):
        path = self.file("hash.txt", b"content for hashing")
        progress = []
        budget = manager.Budget(progress=lambda *values: progress.append(values))
        budget.hashed = 7 * 1024 ** 3
        budget.last_report -= 1
        digest = manager.digest(path, path.stat(), budget)
        self.assertEqual(digest, manager.hashlib.sha256(path.read_bytes()).hexdigest())
        self.assertEqual(budget.hashed, 7 * 1024 ** 3 + path.stat().st_size)
        self.assertFalse(budget.partial)
        self.assertEqual(progress, [(0, 0, path, 7 * 1024 ** 3)])

    @patch.object(manager, "run")
    @patch.object(manager.os, "access", return_value=True)
    def test_junk_rechecks_running_apps_and_rejects_unlisted_or_changed_targets(self, _access, run):
        cache = self.home / "Library/Caches/Google/Chrome/Default/Cache"
        cache.mkdir(parents=True)
        (cache / "data").write_bytes(b"cache")
        build = self.home / "Library/Developer/Xcode/DerivedData/Build"
        build.mkdir(parents=True)
        (build / "data").write_bytes(b"cache")
        rows = manager.cache_scan("junk", manager.Budget())
        run.return_value = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome\n/Applications/Xcode.app/Contents/MacOS/Xcode\n"
        self.assertTrue(all(not item["ok"] for item in manager.trash("junk", rows, [], None)["results"]))
        run.assert_called_once_with(["/bin/ps", "-axo", "comm="])
        run.reset_mock()
        run.return_value = ""
        self.assertTrue(all(item["ok"] for item in manager.trash("junk", rows, [], None)["results"]))
        self.assertEqual(run.call_count, 3)
        self.assertEqual({call.args[0][1] for call in run.call_args_list[1:]}, {str(cache), str(build)})
        run.reset_mock()
        personal = self.file("keep.txt")
        unlisted = manager.make_row(personal, personal.stat())
        stale = manager.make_row(cache, cache.stat())
        cache.rename(cache.parent / "old-cache")
        cache.mkdir()
        self.assertTrue(all(not item["ok"] for item in manager.trash("junk", [unlisted, stale], [], None)["results"]))
        self.assertEqual(run.call_count, 1)

    def test_project_library_and_application_packages_are_not_user_trash_targets(self):
        with patch.object(manager, "PROJECT", self.root / "project"):
            self.assertFalse(manager.user_content(self.root))
            self.assertFalse(manager.user_content(self.root / "project/file"))
        self.assertFalse(manager.user_content(self.home / "Library/Secrets.txt"))
        self.assertFalse(manager.user_content(self.root / "photo.photoslibrary/a"))

    @patch.object(manager, "run")
    def test_startup_revalidates_the_plist_and_reads_back_state(self, run):
        agents = self.home / "Library/LaunchAgents"
        agents.mkdir(parents=True)
        path = agents / "test.example.agent.plist"
        path.write_bytes(plistlib.dumps({"Label": "test.example.agent"}))
        with patch.object(manager, "HOME", self.home):
            row = manager.make_row(path, path.stat(), label="test.example.agent", kind="agent")
            run.side_effect = ["", '"test.example.agent" => disabled']
            result = manager.toggle_startup([row], False)
            self.assertEqual(result["enabled"], False)
            self.assertTrue(result["results"][0]["ok"])
            self.assertIn("disable", run.call_args_list[0].args[0])
            run.reset_mock()
            path.write_bytes(plistlib.dumps({"Label": "other.agent"}))
            with self.assertRaises(ValueError):
                manager.toggle_startup([row], True)
            run.assert_not_called()

    @patch.object(manager, "run")
    def test_startup_rejects_protected_and_mislabelled_kinds(self, run):
        agents = self.home / "Library/LaunchAgents"
        agents.mkdir(parents=True)
        protected = agents / "org.hammerspoon.helper.plist"
        protected.write_bytes(plistlib.dumps({"Label": "org.hammerspoon.helper"}))
        plain_agent = agents / "test.example.plain.plist"
        plain_agent.write_bytes(plistlib.dumps({"Label": "test.example.plain"}))
        with patch.object(manager, "HOME", self.home):
            for row in (manager.make_row(protected, protected.stat(), label="org.hammerspoon.helper", kind="agent"),
                        manager.make_row(plain_agent, plain_agent.stat(), label="test.example.plain", kind="daemon"),
                        manager.make_row(plain_agent, plain_agent.stat(), label="test.example.plain", kind="btm")):
                with self.subTest(label=row["label"], kind=row["kind"]), self.assertRaises(ValueError):
                    manager.toggle_startup([row], False)
        run.assert_not_called()

    @patch.object(manager, "run")
    def test_startup_daemons_use_one_quoted_admin_request_and_cancel_changes_nothing(self, run):
        daemons = self.root / "LaunchDaemons"
        daemons.mkdir()
        path = daemons / "test.example.service.plist"
        path.write_bytes(plistlib.dumps({"Label": "test.example.service"}))
        row = manager.make_row(path, path.stat(), label="test.example.service", kind="daemon")
        with patch.object(manager, "startup_target", return_value=("daemon", path)), \
                patch.object(manager, "startup_domain", return_value="system"):
            run.side_effect = ["", '"test.example.service" => disabled']
            self.assertTrue(manager.toggle_startup([row], False)["results"][0]["ok"])
            argv = run.call_args_list[0].args[0]
            self.assertEqual(argv[:2], ["/usr/bin/osascript", "-e"])
            self.assertEqual(argv[3], "/bin/launchctl disable system/test.example.service")
            run.reset_mock()
            run.side_effect = subprocess.CalledProcessError(1, "osascript", stderr="User canceled. (-128)")
            with self.assertRaisesRegex(ValueError, "已取消授权"):
                manager.toggle_startup([row], True)
            self.assertEqual(run.call_count, 1)

    def test_startup_owner_prefers_program_bundle_then_association_then_path(self):
        bundles = {"com.example.app": Path("/Applications/Example.app"), "com.vendor.tool": Path("/Applications/Steam.app")}
        self.assertEqual(manager.startup_owner({"ProgramArguments": ["/usr/bin/open", "-a", "/Applications/Other.app"]},
                                               "x.y", bundles), Path("/Applications/Other.app"))
        self.assertEqual(manager.startup_owner({"Program": "/Library/PrivilegedHelperTools/helper",
                                                "AssociatedBundleIdentifiers": ["com.example.app"]}, "x.y", bundles),
                         Path("/Applications/Example.app"))
        self.assertEqual(manager.startup_owner({"Program": "/Users/a/Library/Application Support/Steam/clean"},
                                               "com.valvesoftware.clean", bundles), Path("/Applications/Steam.app"))
        self.assertIsNone(manager.startup_owner({}, "com.google.keystone.agent", {"com.google.Chrome": Path("/Applications/Chrome.app")}))

    def test_embedded_helpers_need_no_authorization_and_use_launchd_state(self):
        app = self.root / "Example.app"
        (app / "Contents/Library/LaunchAgents").mkdir(parents=True)
        (app / "Contents/Library/LaunchAgents/helper.plist").write_bytes(plistlib.dumps({"Label": "com.example.helper"}))
        (app / "Contents/Library/LaunchAgents/idle.plist").write_bytes(plistlib.dumps({"Label": "com.example.idle"}))
        (app / "Contents/Resources/zh_CN.lproj").mkdir(parents=True)
        (app / "Contents/Resources/zh_CN.lproj/InfoPlist.strings").write_text('"CFBundleDisplayName" = "示例";', encoding="utf-8")
        calls = []
        def fake_run(argv, timeout=5):
            calls.append(argv)
            return "PID\tStatus\tLabel\n12\t0\tcom.example.helper\n" if argv[1] == "list" else ""
        with patch.object(manager, "run", side_effect=fake_run):
            rows = manager.embedded_scan(manager.Budget(), {"com.example": app})
        self.assertEqual([(row["label"], row["enabled"], row["editable"]) for row in rows], [("com.example.helper", True, False)])
        self.assertFalse(any("sfltool" in " ".join(argv) or "osascript" in argv[0] for argv in calls))
        self.assertEqual(manager.app_display_name(app), "示例")

    @patch.object(manager, "run")
    def test_login_disable_is_recorded_before_removal_and_reverted_on_failure(self, run):
        app = self.root / "Example.app"
        app.mkdir()
        row = manager.make_row(app, app.lstat(), label="com.example", kind="login")
        state = self.root / "state.json"
        with patch.object(manager, "LOGIN_STATE", state), patch.object(manager, "startup_target", return_value=("login", app)):
            run.side_effect = [subprocess.CalledProcessError(1, "osascript", stderr="(-1743)"), ""]
            result = manager.toggle_startup([row], False)
            self.assertFalse(result["results"][0]["ok"])
            self.assertIn("System Events", result["results"][0]["reason"])
            self.assertEqual(manager.login_disabled(), [])
            run.side_effect = ["", ""]
            manager.toggle_startup([row], False)
            self.assertEqual(manager.login_disabled(), [str(app)])

    def test_process_totals_include_cpu_and_nested_helpers(self):
        rows = top_apps("10 12.5 /Applications/A.app/Contents/MacOS/A\n"
                        "11 3.0 /Applications/A.app/Contents/Helpers/B.app/Contents/MacOS/B",
                        limit=None, with_cpu=True, memory_reader={10: 1024, 11: 128}.get)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["cpu"], 12.5)
        self.assertEqual(rows[0]["groupCPU"], 15.5)
        self.assertEqual(rows[0]["bytes"], 1024)
        self.assertEqual(rows[0]["groupBytes"], 1152)


if __name__ == "__main__":
    unittest.main()
