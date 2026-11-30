"""Read-only, on-demand macOS resource summary for the menu-bar panel."""
import json
import ntpath
import os
import plistlib
import re
import shutil
import subprocess
import time

if __package__:
    from .process_memory import physical_memory
else:
    from process_memory import physical_memory


def command(args):
    return subprocess.check_output(args, text=True, timeout=4)


def memory_summary(vm_text, total):
    match = re.search(r"page size of (\d+) bytes", vm_text)
    if not match or total <= 0:
        raise ValueError("Memory statistics unavailable")
    pages = {key.strip(): int(value) for key, value in re.findall(r"^([^:\n]+):\s+(\d+)\.", vm_text, re.M)}
    required = ("Pages free", "File-backed pages", "Pages purgeable", "Anonymous pages", "Pages wired down",
                "Pages occupied by compressor")
    if any(key not in pages for key in required):
        raise ValueError("Incomplete memory statistics")
    page_size = int(match.group(1))
    free = min(total, pages["Pages free"] * page_size)
    cached = min(total - free, (pages["File-backed pages"] + pages["Pages purgeable"]) * page_size)
    # Inactive anonymous pages remain in use. The residual also includes system
    # allocations not accounted for by the three traditional memory categories.
    used = total - free - cached
    app = max(0, pages["Anonymous pages"] - pages["Pages purgeable"]) * page_size
    wired = pages["Pages wired down"] * page_size
    compressed = pages["Pages occupied by compressor"] * page_size
    return {"total": total, "used": used, "free": free, "cached": cached, "available": total - used,
            "app": app, "wired": wired, "compressed": compressed,
            "other": max(0, used - app - wired - compressed), "percent": round(100 * used / total)}


def swap_usage(text):
    match = re.search(r"\bused\s*=\s*([\d.]+)\s*([KMGT]?)", text, re.I)
    if not match:
        raise ValueError("Swap statistics unavailable")
    return int(float(match[1]) * 1024 ** ("KMGT".index(match[2].upper()) + 1 if match[2] else 0))


def system_memory():
    result = memory_summary(command(["/usr/bin/vm_stat"]), int(command(["/usr/sbin/sysctl", "-n", "hw.memsize"])))
    result["sampledAt"] = time.time()
    try:
        result["swap"] = swap_usage(command(["/usr/sbin/sysctl", "-n", "vm.swapusage"]))
    except (OSError, ValueError, subprocess.SubprocessError):
        result["swap"] = None
    return result


def process_samples(ps_text, with_cpu=False, memory_reader=None, apps_only=False, with_identity=False):
    result, seen = [], set()
    memory_reader = memory_reader or physical_memory
    for line in ps_text.splitlines():
        columns = 2 + int(with_cpu) + 2 * int(with_identity)
        fields = line.strip().split(None, columns - 1)
        if len(fields) != columns or not fields[0].isdigit():
            continue
        pid = int(fields.pop(0))
        try:
            ppid = int(fields.pop(0)) if with_identity else None
            uid = int(fields.pop(0)) if with_identity else None
            cpu = float(fields.pop(0)) if with_cpu else None
        except ValueError:
            continue
        executable = fields[0]
        end = executable.find(".app/")
        if (apps_only and end < 0) or pid <= 0 or pid in seen:
            continue
        seen.add(pid)
        path = executable[:end + 4] if end >= 0 else None
        used = memory_reader(pid)
        if not isinstance(used, int) or isinstance(used, bool) or used < 0:
            used = None
        name = ntpath.basename(executable) if ntpath.splitdrive(executable)[0] else os.path.basename(executable)
        result.append({"pid": pid, "name": name, "path": executable,
                       "app": path, "bytes": used, "cpu": cpu, "ppid": ppid, "uid": uid,
                       "ownerSource": "bundle" if path else None})
    associate_processes(result)
    return result


def associate_processes(samples):
    by_pid = {row["pid"]: row for row in samples}
    for row in samples:
        if not row["app"] and row.get("uid") is not None:
            parent, visited = row, {row["pid"]}
            while parent.get("ppid", 0) not in (None, 0, 1):
                parent = by_pid.get(parent["ppid"])
                if not parent or parent["pid"] in visited or parent.get("uid") != row["uid"]:
                    break
                visited.add(parent["pid"])
                if parent["app"]:
                    row["app"], row["ownerSource"] = parent["app"], "parent"
                    break
        system = row["pid"] <= 1 or row["path"].startswith(("/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/"))
        other_user = row.get("uid") is not None and row["uid"] != os.getuid()
        row["memoryClass"] = "apps" if row["app"] else "system" if system or other_user else "background"


def top_apps(ps_text, limit=5, with_cpu=False, memory_reader=None, samples=None):
    apps = {}
    samples = samples if samples is not None else process_samples(ps_text, with_cpu, memory_reader, apps_only=True)
    for item in samples:
        if item["app"]:
            apps.setdefault(item["app"], []).append(item)
    result = []
    for path, processes in apps.items():
        info = {}
        try:
            with open(os.path.join(path, "Contents", "Info.plist"), "rb") as file:
                info = plistlib.load(file)
        except (OSError, plistlib.InvalidFileException):
            pass
        executable = info.get("CFBundleExecutable")
        prefix = path + "/Contents/MacOS/"
        main = [item for item in processes if item["path"] == prefix + executable] if executable else [
            item for item in processes if item["path"].startswith(prefix)
            and "/" not in item["path"][len(prefix):]]
        measured = [item for item in processes if item["bytes"] is not None]
        used = sum(item["bytes"] for item in main) if main and all(item["bytes"] is not None for item in main) else None
        result.append({"name": info.get("CFBundleDisplayName") or info.get("CFBundleName") or os.path.basename(path)[:-4],
                       "bundle": info.get("CFBundleIdentifier", ""), "path": path, "bytes": used,
                       "groupBytes": sum(item["bytes"] for item in measured) if measured else None,
                       "processCount": len(processes), "mainCount": len(main),
                       "groupPartial": len(measured) != len(processes), "memoryMetric": "phys_footprint"})
        if with_cpu:
            result[-1]["cpu"] = round(sum(item["cpu"] for item in main), 1) if main else None
            result[-1]["groupCPU"] = round(sum(item["cpu"] for item in processes), 1)
            main_pids = {item["pid"] for item in main}
            for item in processes:
                item["main"] = item["pid"] in main_pids
            result[-1]["processes"] = [dict(item) for item in processes]
    return sorted(result, key=lambda row: row["bytes"] if row["bytes"] is not None else -1, reverse=True)[:limit]


def snapshot(all_apps=False):
    result = {}
    disk = shutil.disk_usage(os.path.expanduser("~"))
    result["disk"] = {"total": disk.total, "free": disk.free, "used": disk.used}
    try:
        result["memory"] = system_memory()
    except (OSError, ValueError, subprocess.SubprocessError):
        result["memory"] = None
    try:
        fields = "pid=,ppid=,uid=,pcpu=,comm=" if all_apps else "pid=,comm="
        text = command(["/bin/ps", "-axo", fields])
        samples = process_samples(text, all_apps, apps_only=not all_apps, with_identity=all_apps)
        result["apps"] = top_apps(text, None if all_apps else 5, all_apps, samples=samples)
        if all_apps:
            result["processes"] = samples
    except (OSError, subprocess.SubprocessError):
        result["apps"] = []
    return result


if __name__ == "__main__":
    print(json.dumps(snapshot(), ensure_ascii=False))
