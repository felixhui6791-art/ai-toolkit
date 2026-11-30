"""Opt-in macOS smoke test: real Code, isolated profile, disposable disk image."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest
import uuid

from ui.vscode_eject import EditorWindow, editor_request


class WorkspaceSmoke(unittest.TestCase):
    def test_close_real_workspace(self):
        self.exercise_workspace(mixed=False)

    def test_mixed_window_keeps_other_disk_tab_before_approval(self):
        self.exercise_workspace(mixed=True)

    def exercise_workspace(self, mixed):
        project = Path(__file__).resolve().parents[1]
        sockets = Path("/tmp") / ("aoao-eject-" + str(os.getuid()))
        before = set(sockets.glob("*.sock"))
        code = Path("/Applications/Visual Studio Code.app/Contents/MacOS/Code")
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            label = "AoAo-Test-" + uuid.uuid4().hex[:12]
            root = Path("/Volumes") / label
            roots = [str(root)]
            image = tmp / "test.dmg"
            subprocess.run(["hdiutil", "create", "-size", "16m", "-fs", "HFS+", "-volname", label, str(image)],
                           check=True, stdout=subprocess.DEVNULL)
            subprocess.run(["hdiutil", "attach", "-nobrowse", str(image)], check=True, stdout=subprocess.DEVNULL)
            try:
                self.assertTrue(root.is_dir())
                folder = root / "测试"
                folder.mkdir()
                doc = folder / "test.txt"
                doc.write_text("eject smoke test")
                files = [str(folder), str(doc)]
                if mixed:
                    local = tmp / "keep-open.txt"
                    local.write_text("other disk")
                    files.append(str(local))
                profile = tmp / "profile"
                (profile / "User").mkdir(parents=True)
                (profile / "User/settings.json").write_text(json.dumps({
                    "workbench.startupEditor": "none", "window.restoreWindows": "none",
                    "telemetry.telemetryLevel": "off", "update.mode": "none", "chat.disableAIFeatures": True
                }))
                extensions = tmp / "extensions"
                shutil.copytree(project / "integrations/vscode-eject", extensions / "aoao-toolkit.volume-eject")
                proc = subprocess.Popen([str(code), "--user-data-dir", str(profile), "--extensions-dir", str(extensions),
                                         "--disable-workspace-trust", "--skip-welcome", "--skip-release-notes",
                                         "--new-window", *files],
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    deadline = time.monotonic() + 55
                    while time.monotonic() < deadline:
                        for sock in set(sockets.glob("*.sock")) - before:
                            try:
                                info = editor_request(sock, roots, "check")
                            except OSError:
                                continue
                            if (info.get("workspaceOnDisk") and info.get("targetTabs") == 1
                                    and info.get("otherTabs") == int(mixed)):
                                break
                        else:
                            time.sleep(.3)
                            continue
                        break
                    else:
                        self.fail("Test workspace and file did not connect")
                    window = EditorWindow(sock, roots)
                    self.assertEqual(window("close"), "workspace")
                    after = editor_request(sock, roots, "check")
                    self.assertEqual(after["targetTabs"], 0)
                    self.assertEqual(after["otherTabs"], int(mixed))
                    self.assertEqual(after["terminals"], 0)
                    if mixed:
                        with self.assertRaisesRegex(ValueError, "工作区还未关闭"):
                            window("verify")
                        self.assertTrue(local.is_file())
                    else:
                        self.assertTrue(window("approve"))
                        self.assertTrue(window("release"))
                        self.assertTrue(window("verify"))
                    self.assertTrue(doc.is_file())
                finally:
                    proc.terminate()
                    proc.wait(timeout=20)
            finally:
                subprocess.run(["hdiutil", "detach", str(root)], check=True, timeout=30)
