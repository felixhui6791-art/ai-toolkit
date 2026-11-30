#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
cli="/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"
if [[ ! -x "$cli" ]]; then cli="$(command -v code || true)"; fi
[[ -x "$cli" ]] || { echo "未找到 VS Code。"; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -f "$tmp/volume-eject.vsix"; rmdir "$tmp"' EXIT
/usr/bin/python3 - "$tmp/volume-eject.vsix" <<'PY'
from pathlib import Path
import json
import sys
from zipfile import ZipFile, ZIP_DEFLATED

root = Path("integrations/vscode-eject")
with ZipFile(sys.argv[1], "w", ZIP_DEFLATED) as package:
    package.writestr("[Content_Types].xml", '''<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
    <Default Extension="json" ContentType="application/json"/><Default Extension="js" ContentType="application/javascript"/>
    <Default Extension="vsixmanifest" ContentType="text/xml"/></Types>''')
    version = json.loads((root / "package.json").read_text())["version"]
    package.writestr("extension.vsixmanifest", f'''<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011"><Metadata>
    <Identity Language="zh-CN" Id="volume-eject" Publisher="aoao-toolkit" Version="{version}"/>
    <DisplayName>嗷嗷小盒 · 外接盘推出</DisplayName><Description>关闭目标卷的编辑器标签</Description>
    <Properties><Property Id="Microsoft.VisualStudio.Code.Engine" Value="^1.85.0"/></Properties></Metadata>
    <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
    <Dependencies/><Assets><Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/></Assets></PackageManifest>''')
    for name in ("extension.js", "package.json"):
        package.write(root / name, "extension/" + name)
PY
"$cli" --install-extension "$tmp/volume-eject.vsix" "$@"
echo "安装完成；已打开的 VS Code 窗口如未连接，请保存工作并重新加载窗口。"
