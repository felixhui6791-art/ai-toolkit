"""Discover and safely eject external physical storage."""
import json
import os
import plistlib
import re
import subprocess
from pathlib import Path

try:
    from .vscode_eject import prepare_editors
except ImportError:
    from vscode_eject import prepare_editors

DISKUTIL = "/usr/sbin/diskutil"
NATIVE = {"com.apple.finder": "访达", "com.apple.Preview": "预览"}
BROWSERS = {"com.apple.Safari": "Safari", "com.google.Chrome": "Chrome",
            "com.microsoft.edgemac": "Edge", "com.brave.Browser": "Brave"}
RUNNING_APPS = """function run(ids) {
    ObjC.import('AppKit');
    const found = {};
    for (const id of ids) {
        const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(id);
        found[id] = [];
        for (let i = 0; i < apps.count; ++i) found[id].push(apps.objectAtIndex(i).processIdentifier);
    }
    return JSON.stringify(found);
}"""


def disks(*filters):
    result = subprocess.run([DISKUTIL, "list", "-plist", *filters],
                            capture_output=True, check=True, timeout=10)
    return plistlib.loads(result.stdout)["AllDisksAndPartitions"]


def external_volumes():
    physical = {}
    stores = {}
    for disk in disks("external", "physical"):
        device = disk.get("DeviceIdentifier", "")
        if not re.fullmatch(r"disk[0-9]+", device) or disk.get("OSInternal"):
            continue
        entries = [disk, *disk.get("Partitions", [])]
        physical[device] = entries
        for entry in entries:
            if entry.get("DeviceIdentifier"):
                stores[entry["DeviceIdentifier"]] = device
    if not physical:
        return {}

    blocked = set()
    for container in disks():
        ids = [item.get("DeviceIdentifier") for item in container.get("APFSPhysicalStores", [])]
        owners = {stores.get(identifier) for identifier in ids}
        if len(owners) == 1 and None not in owners:
            physical[next(iter(owners))].extend(container.get("APFSVolumes", []))
        elif owners - {None}:
            # Do not eject one member of a container spanning several physical disks.
            blocked.update(owners - {None})

    volumes = {}
    for device, entries in physical.items():
        paths = [entry.get("MountPoint") or "" for entry in entries]
        paths.extend(snap.get("SnapshotMountPoint") or "" for entry in entries
                     for snap in entry.get("MountedSnapshots", []))
        if device in blocked or any(path == "/" or path.startswith("/System/Volumes/") for path in paths):
            continue
        for entry in entries:
            path = entry.get("MountPoint") or ""
            if re.fullmatch(r"/Volumes/[^/]+", path):
                volumes[path] = {
                    "path": path, "disk": device, "volume": entry.get("DeviceIdentifier"),
                    "label": entry.get("VolumeName") or path.rsplit("/", 1)[-1],
                    "uuid": entry.get("VolumeUUID") or entry.get("DiskUUID"),
                    "size": entry.get("Size"),
                }
    return volumes


def validated_device(expected, expected_paths):
    volumes = external_volumes()
    current = volumes.get(expected.get("path"))
    if not current or any(current.get(key) != expected.get(key) for key in ("disk", "volume", "uuid", "size")):
        raise ValueError("外接设备已断开或发生变化，请重新选择。")
    attached = sorted(path for path, item in volumes.items() if item["disk"] == current["disk"])
    if attached != sorted(expected_paths):
        raise ValueError("同一设备上的卷已变化，请重新确认。")
    return current, [volumes[path] for path in attached]


def running_targets():
    result = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", RUNNING_APPS, *NATIVE, *BROWSERS],
                            capture_output=True, text=True, timeout=8)
    if result.returncode:
        raise ValueError("无法确认正在运行的应用，未弹出。")
    active = []
    for app, pids in json.loads(result.stdout).items():
        for pid in pids:
            if pid <= 0:
                continue
            # Launch Services can retain a terminated Preview instance (Apple event -600).
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            except PermissionError:
                pass
            active.append(app)
            break
    return active


def native_documents(app, paths, phase):
    name = (NATIVE | BROWSERS)[app]
    script = Path(__file__).with_name("volume_documents.applescript" if app in NATIVE else "volume_browser.applescript")
    try:
        result = subprocess.run(["/usr/bin/osascript", str(script), phase, app, *paths],
                                capture_output=True, timeout=40, text=True)
    except subprocess.TimeoutExpired:
        raise ValueError(f"{name} 未响应，请检查权限或窗口提示后重试。") from None
    if result.returncode:
        if "-600" in result.stderr and app not in running_targets():
            return
        if "-1743" in result.stderr:
            raise ValueError(f"请在「系统设置 → 隐私与安全性 → 自动化」中允许 Hammerspoon 控制{name}。")
        raise ValueError(f"无法确认{name}的文件状态，请检查该应用后重试。")
    if result.stdout.strip() != "ok":
        raise ValueError(f"{name}：{result.stdout.strip() or '无法确认关闭状态。'}")


def eject_external_volume(expected, expected_paths, close_files=False, reviewed=None):
    current, identities = validated_device(expected, expected_paths)
    if close_files is True:
        paths = [v["path"] for v in identities]
        if not isinstance(reviewed, dict) or any(
                any((reviewed.get(v["path"]) or {}).get(k) != v.get(k) for k in ("disk", "volume", "uuid", "size"))
                for v in identities):
            raise ValueError("外接卷已发生变化，请重新确认。")
        def recheck():
            if validated_device(expected, paths)[1] != identities:
                raise ValueError("外接卷已发生变化，已停止弹出。")

        # A blocked app must veto ejection, not prevent other apps from closing their own files.
        errors = {}
        def attempt(key, action, *args):
            if key not in errors:
                try:
                    return action(*args)
                except (ValueError, OSError, subprocess.SubprocessError) as exc:
                    errors[key] = str(exc)

        # 先确认 VS Code 能配合（只检查、不关闭）；不能配合就什么都不关，避免白白关掉别的窗口后仍弹不出。
        editors = attempt("VS Code", prepare_editors, paths) or []
        if errors:
            raise ValueError("未弹出，也没有关闭任何内容：" + " ".join(dict.fromkeys(errors.values())))
        for app in running_targets():
            recheck()
            attempt(app, native_documents, app, paths, "close")
        pending_workspaces = []
        for editor in editors:
            recheck()
            if attempt(editor, editor, "close") == "workspace":
                pending_workspaces.append(editor)
        for editor in pending_workspaces:
            if not attempt(editor, editor, "approve"):
                break
            recheck()
            attempt(editor, editor, "release")
        for editor in editors:
            attempt(editor, editor, "verify")
        for app in running_targets():
            attempt(app, native_documents, app, paths, "verify")
        if errors:
            raise ValueError("未弹出：" + " ".join(dict.fromkeys(errors.values())))
        recheck()
    try:
        subprocess.run([DISKUTIL, "eject", current["disk"]], capture_output=True, check=True, timeout=30)
    except subprocess.TimeoutExpired:
        raise ValueError("弹出未确认，请在访达检查设备状态，先不要拔出。") from None
    except subprocess.CalledProcessError:
        raise ValueError("无法弹出。请关闭正在使用该磁盘的文件或应用后重试。") from None
    return {"ejected": True}
