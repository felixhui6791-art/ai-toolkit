"""On-demand scan and allowlisted operations for the native Mac management window."""
from contextlib import closing
from dataclasses import dataclass
import errno
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import sqlite3
import stat
import subprocess
import sys
import time

if __package__:
    from . import disk_inspector
    from .menu_status import snapshot, system_memory
    from .mac_volumes import external_volumes, eject_external_volume
else:
    import disk_inspector
    from menu_status import snapshot, system_memory
    from mac_volumes import external_volumes, eject_external_volume

HOME = Path.home().resolve()
PROJECT = Path(__file__).resolve().parents[1]
MIB = 1024 ** 2
SF_DATALESS = 0x40000000
DISK_PAGE_SIZE = 400
DISK_EXCLUDED = {"/System/Volumes", "/Volumes", "/dev", "/Network"}
MODES = ("memory", "junk", "large", "duplicates", "apps", "privacy", "startup", "disk")
APP_ROOTS = (Path("/Applications"), HOME / "Applications")
PACKAGES = (".app", ".bundle", ".photoslibrary", ".photolibrary", ".sparsebundle", ".sparseimage", ".logicx", ".fcpbundle",
            ".pages", ".numbers", ".key", ".pvm", ".vmwarevm", ".utm", ".vbox", ".imovielibrary", ".musiclibrary",
            ".tvlibrary", ".band", ".xcarchive", ".xcodeproj", ".xcworkspace", ".playground", ".rtfd", ".framework",
            ".plugin", ".kext", ".lrlibrary", ".lrdata", ".cocatalog", ".aplibrary", ".theater", ".rcproject", ".scriv")
# 文件夹名带扩展名，通常是 App 或资料库这类“打包文件夹”；里面的文件一律不当作可删除的普通文件。
PACKAGE_LIKE = re.compile(r"\.[A-Za-z][A-Za-z0-9-]{1,15}$")
JUNK_RULES = (
    ("Homebrew 下载缓存", "Library/Caches/Homebrew", ()),
    ("pip 下载缓存", "Library/Caches/pip", ()),
    ("Xcode 构建缓存", "Library/Developer/Xcode/DerivedData", ()),
    ("诊断报告", "Library/Logs/DiagnosticReports", (".ips", ".crash", ".hang", ".diag")),
)
JUNK_INFO = {
    "Homebrew 下载缓存": ("apps", "已下载的软件包与安装缓存", "", ""),
    "pip 下载缓存": ("apps", "Python 依赖下载缓存", "", ""),
    "Xcode 构建缓存": ("apps", "编译中间文件与索引，下次构建时重新生成", "com.apple.dt.Xcode", "Xcode.app"),
    "诊断报告": ("system", "当前用户的诊断、崩溃与无响应报告", "", ""),
}
CHROMIUM = (
    ("Chrome", "Google/Chrome", "com.google.Chrome", "Google Chrome.app"),
    ("Edge", "Microsoft Edge", "com.microsoft.edgemac", "Microsoft Edge.app"),
    ("Brave", "BraveSoftware/Brave-Browser", "com.brave.Browser", "Brave Browser.app"),
)
BROWSER_CACHES = ("Cache", "Code Cache", "GPUCache")


def run(argv, timeout=5):
    return subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=True).stdout


def plain(path):
    return path.is_absolute() and path.resolve(strict=True) == path and not path.is_symlink()


def signature(st):
    return [str(st.st_dev), str(st.st_ino), str(st.st_size), str(st.st_mtime_ns), str(st.st_ctime_ns)]


def current(row):
    try:
        path = Path(row["path"])
        return plain(path) and signature(path.lstat()) == row["signature"]
    except (OSError, ValueError, RuntimeError, KeyError):
        return False


_PACKAGE_CACHE = {}


def system_package(path):
    """名字带扩展名的文件夹，问系统它是不是打包文件夹（App、资料库、虚拟机等）。
    普通文件夹（如 Show.S01.1080p、Media.localized）返回 False；系统无法判断时按打包文件夹保护。"""
    key = str(path)
    if key not in _PACKAGE_CACHE:
        if (path / "Contents/Info.plist").exists():
            _PACKAGE_CACHE[key] = True
        else:
            try:
                tree = subprocess.run(["/usr/bin/mdls", "-raw", "-name", "kMDItemContentTypeTree", key],
                                      capture_output=True, text=True, timeout=5)
                output = tree.stdout
                _PACKAGE_CACHE[key] = tree.returncode != 0 or "public.folder" not in output or "com.apple.package" in output
            except (OSError, subprocess.SubprocessError):
                _PACKAGE_CACHE[key] = True
    return _PACKAGE_CACHE[key]


def in_use(path):
    try:
        return subprocess.run(["/usr/sbin/lsof", "-t", "--", str(path)], capture_output=True, text=True,
                              timeout=10).stdout.strip() != ""
    except (OSError, subprocess.SubprocessError):
        return True


def user_content(path):
    if not path.is_relative_to(HOME) or path == HOME:
        return False
    parts = path.relative_to(HOME).parts
    return (parts[0] not in ("Library", "Applications", "Public")
            and not any(p.startswith(".") or p.lower().endswith(PACKAGES) for p in parts)
            and not any(PACKAGE_LIKE.search(name) and system_package(HOME.joinpath(*parts[:index + 1]))
                        for index, name in enumerate(parts[:-1]))
            and not path.is_relative_to(PROJECT) and not PROJECT.is_relative_to(path))


class Budget:
    def __init__(self, seconds=None, limit=None, hash_limit=None, progress=None):
        self.deadline = None if seconds is None else time.monotonic() + seconds
        self.limit = limit
        self.hash_limit = hash_limit
        self.seen = self.skipped = self.denied = self.hashed = 0
        self.partial = False
        self.progress = progress
        self.next_report = 2048
        self.next_hash_report = 64 * MIB
        self.last_report = time.monotonic()

    def available(self, directory=None):
        if self.progress and (self.seen >= self.next_report or self.hashed >= self.next_hash_report):
            self.next_report = self.seen + 2048
            self.next_hash_report = self.hashed + 64 * MIB
            now = time.monotonic()
            if now - self.last_report >= 0.45:
                if self.hashed:
                    self.progress(self.seen, self.denied, directory, self.hashed)
                else:
                    self.progress(self.seen, self.denied, directory)
                self.last_report = now
        if ((self.limit is not None and self.seen >= self.limit)
                or (self.deadline is not None and time.monotonic() >= self.deadline)):
            self.partial = True
            return False
        return True

    def skip(self, error):
        self.skipped += 1
        if error.errno in (errno.EACCES, errno.EPERM):
            self.denied += 1


def children(path, budget):
    try:
        with os.scandir(path) as entries:
            for entry in entries:
                if not budget.available(path):
                    break
                budget.seen += 1
                try:
                    st = entry.stat(follow_symlinks=False)
                    if not stat.S_ISLNK(st.st_mode):
                        yield Path(entry.path), st
                except OSError as error:
                    budget.skip(error)
    except OSError as error:
        budget.skip(error)


def files(root, budget, device, protected=True):
    stack = [iter(children(root, budget))]
    try:
        while stack and budget.available():
            item = next(stack[-1], None)
            if item is None:
                stack.pop()
                continue
            path, st = item
            if (st.st_dev != device or getattr(st, "st_flags", 0) & SF_DATALESS
                    or (protected and (path.name.startswith(".") or path.name.lower().endswith(PACKAGES)))):
                continue
            if stat.S_ISREG(st.st_mode):
                yield path, st
            elif stat.S_ISDIR(st.st_mode):
                stack.append(iter(children(path, budget)))
    finally:
        for iterator in stack:
            iterator.close()


def tree_size(path, st, budget, protected=False):
    if stat.S_ISREG(st.st_mode):
        return st.st_blocks * 512
    if not stat.S_ISDIR(st.st_mode):
        return 0
    seen = set()
    total = 0
    for _, file_st in files(path, budget, st.st_dev, protected=protected):
        identity = file_st.st_ino
        if file_st.st_nlink > 1:
            if identity in seen:
                continue
            seen.add(identity)
        total += file_st.st_blocks * 512
    return total


def make_row(path, st, **extra):
    return dict(name=path.name, path=str(path), signature=signature(st),
                bytes=st.st_size, directory=stat.S_ISDIR(st.st_mode), **extra)


def disk_devices(root):
    devices = {root.stat().st_dev}
    # macOS can expose firmlinked Data paths through the startup volume.
    if root == Path("/") or root.parts[1:2] in (("System",), ("usr",)):
        try:
            devices.add(Path("/System/Volumes/Data").stat().st_dev)
        except OSError:
            pass
    return devices


def disk_blocks(st, links):
    if st.st_nlink > 1:
        identity = (st.st_dev, st.st_ino)
        if identity in links:
            return 0
        links.add(identity)
    return st.st_blocks * 512


@dataclass
class DiskFolder:
    node: int
    path: str
    entries: object
    bytes: int = 0
    folders: int = 0
    files: int = 0
    skipped: int = 0
    denied: int = 0


def build_disk_index(db, root, budget):
    db.executescript("""
        PRAGMA journal_mode=OFF;
        PRAGMA synchronous=OFF;
        CREATE TABLE nodes (
            id INTEGER PRIMARY KEY, parent INTEGER, name BLOB NOT NULL, kind TEXT NOT NULL,
            bytes INTEGER NOT NULL DEFAULT 0, folders INTEGER NOT NULL DEFAULT 0, files INTEGER NOT NULL DEFAULT 0,
            skipped INTEGER NOT NULL DEFAULT 0, denied INTEGER NOT NULL DEFAULT 0, fingerprint TEXT
        );
        CREATE TABLE snapshot (root BLOB, total INTEGER, used INTEGER, free INTEGER, scanned INTEGER, partial INTEGER);
    """)
    devices, links = disk_devices(root), set()
    db.execute("INSERT INTO nodes (id, name, kind) VALUES (1, ?, 'folder')", (os.fsencode(root.name),))
    stack = [DiskFolder(1, os.fspath(root), os.scandir(root))]

    def failure(folder, error):
        budget.skip(error)
        folder.skipped += 1
        folder.denied += error.errno in (errno.EACCES, errno.EPERM)

    def finish():
        folder = stack.pop()
        if folder.entries is not None:
            folder.entries.close()
        db.execute("UPDATE nodes SET bytes=?, folders=?, files=?, skipped=?, denied=? WHERE id=?",
                   (folder.bytes, folder.folders, folder.files, folder.skipped, folder.denied, folder.node))
        if stack:
            parent = stack[-1]
            parent.bytes += folder.bytes
            parent.skipped += folder.skipped
            parent.denied += folder.denied

    try:
        while stack:
            folder = stack[-1]
            if not budget.available(folder.path):
                break
            try:
                entry = next(folder.entries, None) if folder.entries is not None else None
            except OSError as error:
                failure(folder, error)
                entry = None
            if entry is None:
                finish()
                continue
            budget.seen += 1
            kind, size, fingerprint = "locked", 0, None
            try:
                st = entry.stat(follow_symlinks=False)
                if entry.path not in DISK_EXCLUDED and st.st_dev in devices and not getattr(st, "st_flags", 0) & SF_DATALESS:
                    if stat.S_ISDIR(st.st_mode):
                        kind = "package" if entry.name.lower().endswith(PACKAGES) else "folder"
                    elif stat.S_ISREG(st.st_mode):
                        kind, size = "file", disk_blocks(st, links)
                        fingerprint = ":".join(signature(st))
            except OSError as error:
                failure(folder, error)
            node = db.execute("INSERT INTO nodes (parent, name, kind, bytes, fingerprint) VALUES (?, ?, ?, ?, ?)",
                              (folder.node, os.fsencode(entry.name), kind, size, fingerprint)).lastrowid
            folder.folders += kind == "folder"
            folder.files += kind != "folder"
            folder.bytes += size
            if kind in ("folder", "package"):
                try:
                    child = DiskFolder(node, entry.path, os.scandir(entry.path))
                except OSError as error:
                    child = DiskFolder(node, entry.path, None)
                    failure(child, error)
                stack.append(child)
        while stack:
            finish()
    finally:
        for folder in stack:
            if folder.entries is not None:
                folder.entries.close()
    disk = snapshot_disk(root)
    db.execute("INSERT INTO snapshot VALUES (?, ?, ?, ?, ?, ?)",
               (os.fsencode(root), disk["total"], disk["used"], disk["free"], budget.seen, budget.partial))
    db.execute("CREATE INDEX disk_children ON nodes (parent, bytes DESC, id)")
    db.commit()


def read_disk_page(db, node=1, offset=0, limit=DISK_PAGE_SIZE):
    db.row_factory = sqlite3.Row
    snapshot = db.execute("SELECT * FROM snapshot").fetchone()
    folder = db.execute("SELECT * FROM nodes WHERE id=? AND kind IN ('folder','package')", (node,)).fetchone()
    if folder is None:
        raise ValueError("目录不在本次扫描结果中")
    parts, ancestor = [], folder
    while ancestor["parent"] is not None:
        parts.append(os.fsdecode(ancestor["name"]))
        ancestor = db.execute("SELECT * FROM nodes WHERE id=?", (ancestor["parent"],)).fetchone()
    path = Path(os.fsdecode(snapshot["root"])).joinpath(*reversed(parts))
    rows = []
    for item in db.execute("SELECT * FROM nodes WHERE parent=? ORDER BY bytes DESC, id LIMIT ? OFFSET ?",
                           (node, limit, offset)):
        name = os.fsdecode(item["name"])
        item_path = path / name
        kind = item["kind"]
        rows.append(dict(node=item["id"], name=name, path=str(item_path), bytes=item["bytes"],
                         folders=item["folders"], files=item["files"], incomplete=bool(item["skipped"]),
                         directory=kind in ("folder", "package"), drill=kind in ("folder", "package"),
                         package=kind == "package", movable=kind == "file" and user_content(item_path),
                         signature=item["fingerprint"].split(":") if item["fingerprint"] else None))
    count = folder["folders"] + folder["files"]
    return dict(node=node, path=str(path), rows=rows, count=count, folders=folder["folders"], bytes=folder["bytes"],
                scanned=snapshot["scanned"], skipped=folder["skipped"], denied=folder["denied"],
                partial=bool(snapshot["partial"]),
                nextOffset=offset + len(rows) if offset + len(rows) < count else None,
                disk={key: snapshot[key] for key in ("total", "used", "free")})


def disk_page(index, node, offset=0, limit=DISK_PAGE_SIZE):
    with closing(sqlite3.connect(Path(index).as_uri() + "?mode=ro", uri=True)) as db:
        return read_disk_page(db, node, offset, limit)


def inspect_disk(index, subject, request):
    if subject == "folder":
        page = disk_page(index, int(request["node"]), limit=24)
        return disk_inspector.analyze_folder(page)
    if subject == "file":
        path = Path(request["path"])
        excerpt = None
        if user_content(path) and disk_inspector.can_sample(path) and current(request):
            excerpt = disk_inspector.text_sample(path, request["signature"], signature)
        return disk_inspector.analyze_file(request, excerpt)
    raise ValueError("无效的分析对象")


def digest(path, st, budget):
    if budget.hash_limit is not None and budget.hashed + st.st_size > budget.hash_limit:
        budget.partial = True
        return None
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
            if signature(os.fstat(handle.fileno())) != signature(st):
                return None
            value = hashlib.sha256()
            while budget.available(path):
                block = handle.read(MIB)
                if not block:
                    return value.hexdigest() if signature(os.fstat(handle.fileno())) == signature(st) else None
                budget.hashed += len(block)
                value.update(block)
    except OSError:
        budget.skipped += 1
    return None


def scoped_scan(mode, root, budget, minimum=50 * MIB):
    if not plain(root) or not root.is_dir():
        raise ValueError("目录不可访问")
    device = root.stat().st_dev
    rows = []
    if mode == "large":
        rows = [make_row(path, st, movable=user_content(path))
                for path, st in files(root, budget, device) if st.st_size >= minimum]
    else:
        sizes = {}
        seen = set()
        for path, st in files(root, budget, device):
            if st.st_size < minimum or (st.st_dev, st.st_ino) in seen:
                continue
            seen.add((st.st_dev, st.st_ino))
            sizes.setdefault(st.st_size, []).append((path, st))
        groups = {}
        for size, candidates in sorted(sizes.items(), reverse=True):
            if len(candidates) < 2:
                continue
            for path, st in candidates:
                if not budget.available():
                    break
                value = digest(path, st, budget)
                if value:
                    groups.setdefault((size, value), []).append((path, st))
        for index, group in enumerate(groups.values(), 1):
            if len(group) < 2:
                continue
            rows.extend(make_row(path, st, movable=user_content(path), group=index) for path, st in group)
        return rows
    return sorted(rows, key=lambda row: (-row["bytes"], row["name"].casefold()))


def bundle_info(path):
    try:
        with (path / "Contents/Info.plist").open("rb") as handle:
            value = plistlib.load(handle)
            return value if isinstance(value, dict) else {}
    except (OSError, ValueError, plistlib.InvalidFileException):
        return {}


def allowed_app(path, bundle):
    return (path.parent in APP_ROOTS and path.suffix.lower() == ".app" and bool(bundle)
            and not bundle.lower().startswith(("com.apple.", "org.hammerspoon."))
            and not path.is_relative_to(PROJECT) and not PROJECT.is_relative_to(path))


def app_scan(budget):
    candidates = []
    for root in APP_ROOTS:
        if root.is_dir() and plain(root):
            for path, st in children(root, budget):
                if stat.S_ISDIR(st.st_mode) and path.suffix.lower() == ".app":
                    candidates.append((path, st))
    rows = []
    for path, st in sorted(candidates):
        info = bundle_info(path)
        bundle = str(info.get("CFBundleIdentifier") or "")
        row = make_row(path, st, bundle=bundle, movable=allowed_app(path, bundle))
        row["name"] = str(info.get("CFBundleDisplayName") or info.get("CFBundleName") or path.stem)
        row["bytes"] = tree_size(path, st, budget) if budget.available() else None
        rows.append(row)
    return sorted(rows, key=lambda row: (-(row["bytes"] or 0), row["name"].casefold()))


def junk_category(path):
    for label, relative, suffixes in JUNK_RULES:
        if path.parent == HOME / relative and (not suffixes or path.suffix.lower() in suffixes):
            return label
    return None


def privacy_source(path):
    for name, relative, bundle, executable in CHROMIUM:
        base = HOME / "Library/Caches" / relative
        if (path.parent.parent == base and re.fullmatch(r"Default|Profile \d+|Guest Profile", path.parent.name)
                and path.name in BROWSER_CACHES):
            return name, bundle, executable
    base = HOME / "Library/Caches/Firefox/Profiles"
    if path.parent.parent == base and path.name == "cache2":
        return "Firefox", "org.mozilla.firefox", "Firefox.app"
    return None


def cache_scan(mode, budget):
    rows = []
    bases = [HOME / "Library/Caches" / relative for _, relative, _, _ in CHROMIUM]
    bases.append(HOME / "Library/Caches/Firefox/Profiles")
    roots = [HOME / relative for _, relative, _ in JUNK_RULES] if mode == "junk" else []
    roots.extend(path for base in bases if base.is_dir() and plain(base)
                 for path, st in children(base, budget) if stat.S_ISDIR(st.st_mode))
    for root in roots:
        if not root.is_dir() or not plain(root):
            continue
        for path, st in children(root, budget):
            source = privacy_source(path)
            category = (source[0] + " 缓存" if mode == "junk" else source[0]) if source else junk_category(path) if mode == "junk" else None
            if not category or not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)):
                continue
            row = make_row(path, st, category=category, movable=True, bundle=source[1] if source else "")
            if mode == "junk":
                group, detail, bundle, _ = ("web", "网页、脚本和渲染缓存，不含历史、密码及 Cookie", source[1], source[2]) if source else JUNK_INFO[category]
                row.update(junkGroup=group, detail=detail, bundle=bundle)
            before = budget.skipped
            row["bytes"] = tree_size(path, st, budget)
            row["incomplete"] = budget.skipped > before or budget.partial
            if row["bytes"]:
                rows.append(row)
    return sorted(rows, key=lambda row: -row["bytes"])


STARTUP_ROOTS = ((HOME / "Library/LaunchAgents", "agent", "用户级"),
                 (Path("/Library/LaunchAgents"), "agent", "用户级"),
                 (Path("/Library/LaunchDaemons"), "daemon", "系统级"))
STARTUP_PROTECTED = ("com.apple.", "org.hammerspoon.", "local.ai-toolkit", "com.hui.aitoolkit")
LOGIN_STATE = HOME / "Library/Application Support/ai-toolkit/startup-login-disabled.json"
LOGIN_READ = ('set out to ""\ntell application "System Events"\nrepeat with i in login items\n'
              'set out to out & (path of i) & linefeed\nend repeat\nend tell\nreturn out')
LOGIN_DELETE = ('on run argv\ntell application "System Events"\nrepeat with i in (get every login item)\n'
                'if (path of i) is (item 1 of argv) then delete i\nend repeat\nend tell\nend run')
LOGIN_MAKE = ('on run argv\ntell application "System Events" to make login item at end '
              'with properties {path:(item 1 of argv), hidden:false}\nend run')
ADMIN_RUN = ('on run argv\ndo shell script (item 1 of argv) with administrator privileges '
             'with prompt "嗷嗷小盒需要管理员权限来更改系统级启动项。"\nend run')


def disabled(domain):
    try:
        return {key: state in ("disabled", "true") for key, state in
                re.findall(r'"([^"]+)"\s*=>\s*(enabled|disabled|true|false)', run(["/bin/launchctl", "print-disabled", domain]))}
    except (OSError, subprocess.SubprocessError):
        return None


def startup_label(label):
    return (isinstance(label, str) and 0 < len(label) <= 240 and not label.startswith("-")
            and not re.search(r"[\x00-\x1f/]", label))


def startup_domain(path):
    return "system" if path.parent == Path("/Library/LaunchDaemons") else f"gui/{os.getuid()}"


def startup_editable(path, st, label):
    if not startup_label(label) or label.lower().startswith(STARTUP_PROTECTED):
        return False
    if path.parent == HOME / "Library/LaunchAgents":
        return st.st_uid == os.getuid()
    return path.parent in (Path("/Library/LaunchAgents"), Path("/Library/LaunchDaemons")) and st.st_uid == 0


def agent_info(path):
    try:
        with path.open("rb") as handle:
            value = plistlib.load(handle)
        if isinstance(value, dict):
            return value
    except (OSError, ValueError, plistlib.InvalidFileException):
        pass
    return {}


def app_bundles():
    index = {}
    for root in APP_ROOTS:
        try:
            apps = sorted(root.glob("*.app")) + sorted(root.glob("*/*.app"))
        except OSError:
            continue
        for app in apps:
            bundle = bundle_info(app).get("CFBundleIdentifier")
            if isinstance(bundle, str) and bundle:
                index.setdefault(bundle, app)
    return index


def app_in(value):
    match = re.match(r"(/.+?\.app)(?:/|$)", value) if isinstance(value, str) else None
    return Path(match.group(1)) if match else None


def startup_program(info):
    args = info.get("ProgramArguments")
    values = [info.get("Program")] + (list(args) if isinstance(args, list) else [])
    return [value for value in values if isinstance(value, str) and value]


def startup_owner(info, label, bundles):
    for value in startup_program(info):
        app = app_in(value)
        if app:
            return app
    associated = info.get("AssociatedBundleIdentifiers")
    for bundle in [associated] if isinstance(associated, str) else associated if isinstance(associated, list) else []:
        if bundle in bundles:
            return bundles[bundle]
    stems = {app.stem.casefold(): app for app in bundles.values()}
    for value in startup_program(info)[:1]:
        for part in reversed(Path(value).parts[1:-1]):
            if part.casefold() in stems:
                return stems[part.casefold()]
    best, shared = None, 2
    parts = label.lower().split(".")
    for bundle, app in bundles.items():
        count = 0
        for left, right in zip(parts, bundle.lower().split(".")):
            if left != right:
                break
            count += 1
        if count > shared:
            best, shared = app, count
    return best


def login_paths():
    return [line.rstrip("/") for line in run(["/usr/bin/osascript", "-e", LOGIN_READ], timeout=60).splitlines() if line.strip()]


def login_disabled():
    try:
        value = json.loads(LOGIN_STATE.read_text(encoding="utf-8"))
        return [item for item in value if isinstance(item, str)] if isinstance(value, list) else []
    except (OSError, ValueError):
        return []


def save_login_disabled(paths):
    LOGIN_STATE.parent.mkdir(parents=True, exist_ok=True)
    temporary = LOGIN_STATE.with_suffix(".tmp")
    temporary.write_text(json.dumps(sorted(set(paths)), ensure_ascii=False), encoding="utf-8")
    temporary.replace(LOGIN_STATE)


def login_app(path):
    return path.suffix.lower() == ".app" and path.is_dir() and plain(path)


def login_protected(path):
    return str(bundle_info(path).get("CFBundleIdentifier") or "").lower().startswith("org.hammerspoon.")


def login_scan(budget):
    try:
        active = login_paths()
    except subprocess.CalledProcessError as error:
        authorization = "-1743" in (error.stderr or "") or "-10004" in (error.stderr or "")
        return [], ({"message": "需要允许 Hammerspoon 控制「System Events」才能读取登录时打开的 App。", "settings": True}
                    if authorization else {"message": "未能读取登录时打开的 App，请稍后重新扫描。"})
    except (OSError, subprocess.SubprocessError):
        return [], {"message": "未能读取登录时打开的 App，请稍后重新扫描。"}
    rows = []
    remembered = [item for item in login_disabled() if item not in active]
    for value, enabled in [(item, True) for item in active] + [(item, False) for item in remembered]:
        path = Path(value)
        try:
            if not login_app(path):
                continue
            st = path.lstat()
        except (OSError, RuntimeError):
            continue
        budget.seen += 1
        protected = login_protected(path)
        bundle = str(bundle_info(path).get("CFBundleIdentifier") or "")
        row = make_row(path, st, label=bundle or path.stem, kind="login", category="用户级",
                       location="登录项", enabled=enabled, editable=not protected, app=str(path), appName=path.stem,
                       reason="嗷嗷小盒依赖 Hammerspoon 开机运行" if protected else "")
        row["name"] = "登录时打开"
        rows.append(row)
    return rows, None


def loaded_labels():
    try:
        output = run(["/bin/launchctl", "list"], timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    return {line.split("\t")[-1] for line in output.splitlines()[1:] if "\t" in line}


def app_display_name(app):
    for folder in ("zh_CN", "zh-Hans", "zh_Hans", "zh-Hans-CN", "zh"):
        path = app / "Contents/Resources" / f"{folder}.lproj/InfoPlist.strings"
        try:
            data = path.read_bytes()
        except OSError:
            continue
        try:
            value = plistlib.loads(data)
        except (ValueError, plistlib.InvalidFileException):
            text = data.decode("utf-16") if data[:2] in (b"\xff\xfe", b"\xfe\xff") else data.decode("utf-8", "ignore")
            value = dict(re.findall(r'"?(CFBundle(?:Display)?Name)"?\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', text))
        if isinstance(value, dict):
            name = value.get("CFBundleDisplayName") or value.get("CFBundleName")
            if isinstance(name, str) and name.strip():
                return name.strip()
    return None


def embedded_scan(budget, bundles):
    loaded = loaded_labels()
    if loaded is None:
        return []
    overrides = disabled(f"gui/{os.getuid()}") or {}
    rows = []
    for app in sorted(set(bundles.values())):
        helpers = []
        for path in sorted((app / "Contents/Library/LaunchAgents").glob("*.plist")):
            label = agent_info(path).get("Label")
            if isinstance(label, str) and label:
                helpers.append((path, label, "后台代理"))
        for path in sorted((app / "Contents/Library/LoginItems").glob("*.app")):
            label = bundle_info(path).get("CFBundleIdentifier")
            if isinstance(label, str) and label:
                helpers.append((path, label, "登录项"))
        for path, label, kind in helpers:
            if label not in loaded and not overrides.get(label):
                continue
            try:
                st = path.lstat()
            except OSError:
                continue
            budget.seen += 1
            row = make_row(path, st, label=label, kind="btm", category="用户级", location="应用内置",
                           enabled=label in loaded, editable=False, app=str(app), appName=app.stem,
                           reason="由应用自身注册，请在系统设置中更改")
            row["name"] = path.stem if kind == "登录项" else label
            rows.append(row)
    return rows


def startup_scan(budget):
    rows = []
    states = {domain: disabled(domain) for domain in (f"gui/{os.getuid()}", "system")}
    bundles = app_bundles()
    for root, kind, category in STARTUP_ROOTS:
        if not root.is_dir() or not plain(root):
            continue
        for path, st in children(root, budget):
            if not stat.S_ISREG(st.st_mode) or path.suffix != ".plist":
                continue
            info = agent_info(path)
            label = info.get("Label")
            if not isinstance(label, str) or not label:
                continue
            state = states[startup_domain(path)]
            app = startup_owner(info, label, bundles)
            editable = bool(state is not None and startup_editable(path, st, label))
            reason = ("" if editable else "无法读取启动状态" if state is None else
                      "系统或嗷嗷小盒依赖的项目" if label.lower().startswith(STARTUP_PROTECTED) else "受保护的配置")
            program = startup_program(info)
            rows.append(make_row(path, st, label=label, kind=kind, category=category,
                                 location=str(root).replace(str(HOME), "~", 1),
                                 enabled=None if state is None else not state.get(label, info.get("Disabled") is True),
                                 editable=editable, reason=reason, app=str(app) if app else "",
                                 appName=app.stem if app else label, program=program[0] if program else ""))
    counts = {}
    for row in rows:
        counts[row["label"]] = counts.get(row["label"], 0) + 1
    for row in rows:
        row["name"] = row["label"]
        if row["editable"] and counts[row["label"]] > 1:
            row["editable"], row["reason"] = False, "存在同名配置"
    logins, login_error = login_scan(budget)
    rows += logins + embedded_scan(budget, bundles)
    names = {}
    for row in rows:
        app = row.get("app")
        if app and app not in names:
            names[app] = app_display_name(Path(app))
        if app and names[app]:
            row["appLabel"] = row["appName"] = names[app]
    return sorted(rows, key=lambda row: (row["appName"].casefold(), row["category"], row["name"].casefold())), login_error


def scan_disk(scope, index, progress=None):
    root = Path(scope)
    if not plain(root) or not root.is_dir():
        raise ValueError("目录不可访问")
    with closing(sqlite3.connect(index)) as db:
        build_disk_index(db, root, Budget(progress=progress))
        return read_disk_page(db)


def scan(mode, scope=None, progress=None):
    if mode == "memory":
        return snapshot(all_apps=True)
    budget = Budget(progress=progress)
    if mode in ("large", "duplicates"):
        rows = scoped_scan(mode, Path(scope), budget, 1 if mode == "duplicates" else 50 * MIB)
    elif mode in ("junk", "privacy"):
        rows = cache_scan(mode, budget)
    elif mode == "apps":
        rows = app_scan(budget)
    elif mode == "startup":
        rows, login_error = startup_scan(budget)
    else:
        raise ValueError("无效的扫描类型")
    result = dict(rows=rows, count=len(rows), scanned=budget.seen,
                  bytes=sum(row["bytes"] or 0 for row in rows), skipped=budget.skipped,
                  partial=budget.partial)
    if mode == "startup":
        result["loginError"] = login_error
    return result


def snapshot_disk(path):
    total, used, free = shutil.disk_usage(path)
    return dict(total=total, used=used, free=free)


def trash(mode, rows, keepers, scope):
    if not os.access("/usr/bin/trash", os.X_OK):
        raise ValueError("此 macOS 不支持直接移到废纸篓，请在访达中处理")
    processes = run(["/bin/ps", "-axo", "comm="]).splitlines() if mode in ("apps", "privacy", "junk") else ()
    results = []
    selected = {row["path"] for row in rows}
    for row in rows:
        path = Path(row["path"])
        valid = current(row)
        if valid and mode in ("large", "duplicates", "disk"):
            valid = path.is_file() and path.is_relative_to(Path(scope)) and user_content(path)
            if valid and mode == "duplicates":
                # 保留的那一份必须是普通用户文件，不能是缓存或资料库内部会被自动清掉的副本。
                valid = any(item["group"] == row["group"] and item["path"] not in selected
                            and current(item) and user_content(Path(item["path"])) for item in keepers)
            if valid and in_use(path):
                results.append(dict(name=row["name"], ok=False, reason="文件正在被其他程序使用"))
                continue
        elif valid and mode == "junk":
            category, browser = junk_category(path), privacy_source(path)
            executable = browser[2] if browser else JUNK_INFO.get(category, ("", "", "", ""))[3]
            valid = bool(category or browser) and not (executable and any("/" + executable + "/" in command for command in processes))
        elif valid and mode == "apps":
            valid = allowed_app(path, str(bundle_info(path).get("CFBundleIdentifier") or ""))
            valid = valid and not any(command.strip().startswith(str(path) + "/") for command in processes)
        elif valid and mode == "privacy":
            source = privacy_source(path)
            valid = bool(source and not any("/" + source[2] + "/" in command for command in processes))
        else:
            valid = False
        if not valid:
            results.append(dict(name=row["name"], ok=False, reason="项目已改变、正在使用或受保护"))
            continue
        try:
            run(["/usr/bin/trash", str(path)], timeout=20)
            results.append(dict(name=row["name"], ok=True))
        except (OSError, subprocess.SubprocessError):
            results.append(dict(name=row["name"], ok=False, reason="无法移到废纸篓，请检查权限"))
    return dict(results=results)


def remove_disk_rows(index, rows, results):
    with closing(sqlite3.connect(Path(index).as_uri() + "?mode=rw", uri=True)) as db, db:
        for row, result in zip(rows, results):
            if not result["ok"]:
                continue
            item = db.execute("SELECT parent, bytes FROM nodes WHERE id=? AND kind='file'", (row["node"],)).fetchone()
            if not item:
                continue
            parent, size = item
            db.execute("DELETE FROM nodes WHERE id=?", (row["node"],))
            db.execute("UPDATE nodes SET files=files-1 WHERE id=?", (parent,))
            db.execute("""
                WITH RECURSIVE ancestors(id) AS (
                    SELECT ? UNION ALL
                    SELECT nodes.parent FROM nodes JOIN ancestors ON nodes.id=ancestors.id WHERE nodes.parent IS NOT NULL
                )
                UPDATE nodes SET bytes=bytes-? WHERE id IN (SELECT id FROM ancestors)
            """, (parent, size))


def startup_target(row):
    kind, path = row.get("kind"), Path(row["path"])
    if kind == "login":
        if not login_app(path) or login_protected(path) or not current(row):
            raise ValueError("登录项已改变或受保护")
        return kind, path
    if kind not in ("agent", "daemon") or not current(row) or not startup_editable(path, path.lstat(), row.get("label")):
        raise ValueError("启动项已改变或受保护")
    if agent_info(path).get("Label") != row["label"] or (startup_domain(path) == "system") != (kind == "daemon"):
        raise ValueError("启动项已改变或受保护")
    return kind, path


def toggle_startup(rows, enabled):
    if not isinstance(rows, list) or not rows or not isinstance(enabled, bool):
        raise ValueError("无效操作")
    targets = [(row, *startup_target(row)) for row in rows]
    verb = "enable" if enabled else "disable"
    daemons = [row["label"] for row, kind, _ in targets if kind == "daemon"]
    if daemons:
        command = " && ".join(f"/bin/launchctl {verb} " + shlex.quote("system/" + label) for label in daemons)
        try:
            run(["/usr/bin/osascript", "-e", ADMIN_RUN, command], timeout=300)
        except subprocess.CalledProcessError as error:
            raise ValueError("已取消授权，系统级启动项未更改" if "-128" in (error.stderr or "") else "未能取得管理员权限") from None
    gui = f"gui/{os.getuid()}"
    failed = {}
    for row, kind, _ in targets:
        if kind == "agent":
            try:
                run(["/bin/launchctl", verb, f"{gui}/{row['label']}"])
            except (OSError, subprocess.SubprocessError):
                failed[id(row)] = "系统未接受更改"
    logins = [(row, path) for row, kind, path in targets if kind == "login"]
    for row, path in logins:
        remembered = set(login_disabled())
        try:
            if enabled:
                run(["/usr/bin/osascript", "-e", LOGIN_MAKE, str(path)], timeout=60)
                remembered.discard(str(path))
                save_login_disabled(remembered)
            else:
                # Record first so a disabled item never disappears from the list.
                save_login_disabled(remembered | {str(path)})
                try:
                    run(["/usr/bin/osascript", "-e", LOGIN_DELETE, str(path)], timeout=60)
                except (OSError, subprocess.SubprocessError):
                    save_login_disabled(remembered)
                    raise
        except subprocess.CalledProcessError as error:
            failed[id(row)] = ("需要允许 Hammerspoon 控制「System Events」" if "-1743" in (error.stderr or "")
                               else "系统未接受更改")
        except (OSError, subprocess.SubprocessError):
            failed[id(row)] = "系统未接受更改"
    states = {domain: disabled(domain) for domain in {startup_domain(path) for _, kind, path in targets if kind != "login"}}
    try:
        active = set(login_paths()) if logins else set()
    except (OSError, subprocess.SubprocessError):
        active = None
    results = []
    for row, kind, path in targets:
        if kind == "login":
            ok = active is not None and (str(path) in active) == enabled
        else:
            state = states[startup_domain(path)]
            ok = state is not None and state.get(row["label"]) == (not enabled)
        ok = ok and id(row) not in failed
        results.append(dict(name=row.get("appName") or row["name"], item=row["name"], ok=ok,
                            reason="" if ok else failed.get(id(row), "未能确认状态，请在系统设置中检查")))
    return dict(results=results, enabled=enabled)


def report_progress(seen, denied, directory, hashed=0):
    data = {"seen": seen, "denied": denied}
    if hashed:
        data["hashed"] = hashed
    if directory is not None:
        path = os.fspath(directory)
        data["directory"] = path if len(path) <= 300 else "..." + path[-297:]
    print(json.dumps(data), file=sys.stderr, flush=True)


if __name__ == "__main__":
    streaming = False
    command = ""
    try:
        command = sys.argv[1]
        if command == "diskScan":
            streaming = True
            os.nice(8)
            result = scan_disk(sys.argv[2], sys.argv[3], report_progress)
        elif command == "diskPage":
            limit = min(DISK_PAGE_SIZE, max(1, int(sys.argv[5]))) if len(sys.argv) > 5 else DISK_PAGE_SIZE
            result = disk_page(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), limit)
        elif command == "diskAnalyze":
            result = inspect_disk(sys.argv[2], sys.argv[3], json.load(sys.stdin))
        elif command == "scan":
            streaming = sys.argv[2] != "memory"
            if streaming:
                os.nice(8)
            result = scan(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None,
                          report_progress if streaming else None)
        elif command == "memoryStatus":
            result = {"memory": system_memory()}
        elif command == "listExternalVolumes":
            result = {"volumes": external_volumes()}
        else:
            request = json.load(sys.stdin)
            if command == "trash":
                result = trash(request["mode"], request["rows"], request["keepers"], request.get("scope"))
                if request["mode"] == "disk" and request.get("index"):
                    try:
                        remove_disk_rows(request["index"], request["rows"], result["results"])
                    except sqlite3.Error:
                        result["indexWarning"] = "文件操作已完成，但索引未更新。请手动重新扫描。"
            elif command == "startup":
                result = toggle_startup(request["rows"], request["enabled"])
            elif command == "ejectVolume":
                result = eject_external_volume(request["volume"], request["paths"], request.get("closeFiles") is True,
                                               request.get("devices"))
            else:
                raise ValueError("无效操作")
    except PermissionError:
        result = {"error": "系统拒绝读取此目录", "denied": 1}
    except (OSError, ValueError, KeyError, RuntimeError, plistlib.InvalidFileException, sqlite3.Error, subprocess.SubprocessError) as error:
        result = {"error": str(error) if isinstance(error, ValueError) else "操作未完成，请检查目录或系统权限"}
    print(json.dumps(result, ensure_ascii=streaming or command == "diskPage"))
