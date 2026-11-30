import subprocess
import unittest
from unittest.mock import patch

from ui import mac_volumes as volumes


def entry(device, path, uuid="volume-id"):
    return dict(DeviceIdentifier=device, MountPoint=path, VolumeUUID=uuid, Size=1024)


class MacVolumesTests(unittest.TestCase):
    def test_preclose_rechecks_identity_and_never_forces_eject(self):
        disk = dict(path="/Volumes/U", disk="disk4", volume="disk4s1", uuid="u", size=1)
        sibling = dict(path="/Volumes/V", disk="disk4", volume="disk4s2", uuid="v", size=2)
        mounted = {item["path"]: item for item in (disk, sibling)}
        calls = []
        def native(app, paths, phase):
            self.assertEqual(paths, list(mounted))
            calls.append("native:" + phase)
        def editors(paths):
            calls.append("editors:check")
            return [lambda phase: calls.append("editors:" + phase)]
        with patch.object(volumes, "external_volumes", return_value=mounted) as discover, \
             patch.object(volumes, "running_targets", return_value=["com.apple.finder"]), \
             patch.object(volumes, "native_documents", side_effect=native) as close, \
             patch.object(volumes, "prepare_editors", side_effect=editors), \
             patch.object(volumes.subprocess, "run") as run:
            volumes.eject_external_volume(disk, list(mounted))
            self.assertEqual(calls, [])
            volumes.eject_external_volume(disk, list(mounted), True, mounted)
            self.assertEqual(calls, ["editors:check", "native:close", "editors:close",
                                     "editors:verify", "native:verify"])
            self.assertEqual(run.call_args.args[0], [volumes.DISKUTIL, "eject", "disk4"])
            run.reset_mock()
            close.side_effect = ValueError("unsaved")
            with self.assertRaisesRegex(ValueError, "unsaved"):
                volumes.eject_external_volume(disk, list(mounted), True, mounted)
            run.assert_not_called()
            close.side_effect = native
            replaced = dict(mounted, **{sibling["path"]: dict(sibling, uuid="replacement")})
            with self.assertRaisesRegex(ValueError, "发生变化"):
                volumes.eject_external_volume(disk, list(mounted), True, replaced)
            discover.side_effect = [mounted, mounted, mounted, replaced]
            with self.assertRaisesRegex(ValueError, "发生变化"):
                volumes.eject_external_volume(disk, list(mounted), True, mounted)
            run.assert_not_called()

    def test_blocked_apps_do_not_block_other_closes_or_allow_eject(self):
        disk = dict(path="/Volumes/U", disk="disk4", volume="disk4s1", uuid="u", size=1)
        mounted = {disk["path"]: disk}
        calls = []
        def native(app, paths, phase):
            calls.append((app, phase))
            if app == "com.apple.Preview":
                raise ValueError("预览有未保存修改")
        with patch.object(volumes, "external_volumes", return_value=mounted), \
             patch.object(volumes, "running_targets", return_value=["com.apple.Preview", "com.apple.finder", "com.google.Chrome"]), \
             patch.object(volumes, "native_documents", side_effect=native), \
             patch.object(volumes, "prepare_editors", return_value=[]) as editors, \
             patch.object(volumes.subprocess, "run") as run:
            with self.assertRaisesRegex(ValueError, "未弹出.*预览有未保存修改"):
                volumes.eject_external_volume(disk, list(mounted), True, mounted)
            self.assertEqual(calls, [("com.apple.Preview", "close"), ("com.apple.finder", "close"),
                                     ("com.google.Chrome", "close"), ("com.apple.finder", "verify"),
                                     ("com.google.Chrome", "verify")])
            run.assert_not_called()
            # VS Code 无法配合时，在关闭任何窗口之前就停下。
            calls.clear()
            editors.side_effect = ValueError("编辑器未连接")
            with self.assertRaisesRegex(ValueError, "没有关闭任何内容.*编辑器未连接"):
                volumes.eject_external_volume(disk, list(mounted), True, mounted)
            self.assertEqual(calls, [])
            run.assert_not_called()

    def test_close_all_editors_before_prompt_and_recheck_disk_after_approval(self):
        disk = dict(path="/Volumes/U", disk="disk4", volume="disk4s1", uuid="u", size=1)
        mounted = {disk["path"]: disk}
        calls = []
        def first(phase):
            calls.append("first:" + phase)
            if phase == "close":
                return "workspace"
            if phase == "approve":
                mounted[disk["path"]] = dict(disk, uuid="replacement")
                return True
        def second(phase):
            calls.append("second:" + phase)
        with patch.object(volumes, "external_volumes", return_value=mounted), \
             patch.object(volumes, "running_targets", return_value=[]), \
             patch.object(volumes, "prepare_editors", return_value=[first, second]), \
             patch.object(volumes.subprocess, "run") as run:
            with self.assertRaisesRegex(ValueError, "发生变化"):
                volumes.eject_external_volume(disk, list(mounted), True, mounted.copy())
            self.assertEqual(calls, ["first:close", "second:close", "first:approve"])
            run.assert_not_called()

    def test_discovery_resolves_usb_and_apfs_but_excludes_images_and_boot_disk(self):
        stick = dict(DeviceIdentifier="disk4", Partitions=[entry("disk4s1", "/Volumes/USB")])
        ssd = dict(DeviceIdentifier="disk5", Partitions=[dict(DeviceIdentifier="disk5s2")])
        boot = dict(DeviceIdentifier="disk6", Partitions=[dict(DeviceIdentifier="disk6s2"),
                                                         entry("disk6s3", "/Volumes/Boot-Sibling")])
        apfs = dict(APFSPhysicalStores=[dict(DeviceIdentifier="disk5s2")],
                    APFSVolumes=[entry("disk8s1", "/Volumes/SSD"), entry("disk8s2", "/Volumes/Backup")])
        boot_apfs = dict(APFSPhysicalStores=[dict(DeviceIdentifier="disk6s2")],
                         APFSVolumes=[dict(MountedSnapshots=[dict(SnapshotMountPoint="/")])])
        image = entry("disk9", "/Volumes/Installer")
        with patch.object(volumes, "disks", side_effect=[[stick, ssd, boot], [apfs, boot_apfs, image]]):
            found = volumes.external_volumes()
        self.assertEqual(set(found), {"/Volumes/USB", "/Volumes/SSD", "/Volumes/Backup"})
        self.assertEqual(found["/Volumes/USB"]["disk"], "disk4")
        self.assertEqual(found["/Volumes/SSD"]["disk"], "disk5")

    def test_container_spanning_two_disks_is_not_ejectable(self):
        left = dict(DeviceIdentifier="disk4", Partitions=[dict(DeviceIdentifier="disk4s2")])
        right = dict(DeviceIdentifier="disk5", Partitions=[dict(DeviceIdentifier="disk5s2")])
        joined = dict(APFSPhysicalStores=[dict(DeviceIdentifier="disk4s2"), dict(DeviceIdentifier="disk5s2")],
                      APFSVolumes=[entry("disk7s1", "/Volumes/Joined")])
        with patch.object(volumes, "disks", side_effect=[[left, right], [joined]]):
            self.assertEqual(volumes.external_volumes(), {})

    @patch.object(volumes.subprocess, "run")
    def test_eject_revalidates_identity_and_siblings_before_normal_eject(self, run):
        disk = dict(path="/Volumes/USB", disk="disk4", volume="disk4s1", uuid="first", size=1024)
        backup = dict(path="/Volumes/Backup", disk="disk4", volume="disk4s2", uuid="second", size=1024)
        with patch.object(volumes, "external_volumes", return_value={disk["path"]: disk, backup["path"]: backup}):
            with self.assertRaises(ValueError):
                volumes.eject_external_volume(dict(disk, uuid="replaced"), [disk["path"]])
            with self.assertRaises(ValueError):
                volumes.eject_external_volume(disk, [disk["path"]])
            run.assert_not_called()
            paths = [disk["path"], backup["path"]]
            self.assertEqual(volumes.eject_external_volume(disk, paths), {"ejected": True})
            run.assert_called_once_with([volumes.DISKUTIL, "eject", "disk4"],
                                        capture_output=True, check=True, timeout=30)
            run.side_effect = subprocess.CalledProcessError(1, "diskutil")
            with self.assertRaisesRegex(ValueError, "关闭正在使用"):
                volumes.eject_external_volume(disk, paths)
