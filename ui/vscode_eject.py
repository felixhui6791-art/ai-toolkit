"""Ask local VS Code windows to close individual editors, never the application."""
import errno
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import time


def editor_request(endpoint, paths, phase, token=None):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(95 if phase == "approve" else 15)
        client.connect(str(endpoint))
        client.sendall(json.dumps({"phase": phase, "roots": paths, "token": token}).encode() + b"\n")
        with client.makefile("rb") as reader:
            line = reader.readline(8192)
    if not line:
        raise ConnectionResetError(errno.ECONNRESET, "VS Code 窗口连接中断")
    result = json.loads(line)
    if result.get("ok") is not True:
        raise ValueError(result.get("error") or "VS Code 未确认关闭，未弹出。")
    return result


class EditorWindow:
    def __init__(self, endpoint, paths):
        self.endpoint, self.paths = endpoint, paths
        self.closing_workspace = False
        self.token = None
        self.check_error = None

    def __call__(self, phase):
        deadline = time.monotonic() + 8
        while True:
            try:
                if phase == "close" and self.check_error:
                    raise ValueError(self.check_error)
                result = editor_request(self.endpoint, self.paths, phase, self.token if phase == "release" else None)
                if phase == "check" and result.get("protocol") != 2:
                    raise ValueError("请先保存工作，在 VS Code 命令面板运行「Developer: Reload Window」以启用新版推出助手。")
                if phase == "close" and result.get("workspacePending"):
                    return "workspace"
                if phase == "approve":
                    self.token = result.get("token")
                if phase == "release":
                    self.closing_workspace = result.get("closingWorkspace") is True
                return True
            except OSError as exc:
                if phase == "approve" and isinstance(exc, (TimeoutError, socket.timeout)):
                    raise ValueError("等待 VS Code 确认超时，请回到工作区处理后重试。") from exc
                if phase == "verify" and self.closing_workspace and exc.errno == errno.ECONNRESET and time.monotonic() < deadline:
                    time.sleep(0.2)
                    continue
                if exc.errno in (errno.ENOENT, errno.ECONNREFUSED):
                    if phase == "check":
                        return False
                    if phase == "verify" and self.closing_workspace:
                        return True  # Only this specific, intentionally closed host.
                raise ValueError("VS Code 未响应，未弹出。请检查编辑器后重试。") from exc
            except ValueError as exc:
                if phase == "check":
                    # Still process other windows, but never eject without this one.
                    self.check_error = ("请先在 VS Code 保存并运行 Developer: Reload Window 以启用新版推出助手。"
                                        if "工作区还含其他内容或活动任务" in str(exc) else str(exc))
                    return True
                if phase != "verify" or not self.closing_workspace or time.monotonic() >= deadline:
                    raise
                time.sleep(0.2)


def prepare_editors(paths):
    folder = Path("/tmp") / ("aoao-eject-" + str(os.getuid()))
    editors = []
    if folder.exists():
        st = folder.lstat()
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077:
            raise ValueError("VS Code 本地连接目录权限异常，未弹出。")
        for endpoint in folder.glob("*.sock"):
            info = endpoint.lstat()
            if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
                continue
            send = EditorWindow(endpoint, paths)
            if send("check"):
                editors.append(send)
    if not editors:
        status = subprocess.run(["/usr/bin/pgrep", "-f", r"^/.*/Visual Studio Code\.app/Contents/MacOS/(Code|Electron)( |$)"],
                                stdout=subprocess.DEVNULL, timeout=5)
        if status.returncode != 1:
            raise ValueError("VS Code 尚未连接。请运行工具目录 setup/安装VSCode推出助手.command 并重新加载 VS Code，或手动关闭相关内容后取消勾选。")
    return editors
