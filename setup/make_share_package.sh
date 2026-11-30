#!/bin/bash
# 在"我"的机器上运行，生成给朋友的一键安装包（含所有软件，唯独 Qwen3 大模型安装时再下）
set -e
SRC="$(cd "$(dirname "$0")/.." && pwd)"        # 当前 ai-toolkit 项目
OUT="$HOME/Downloads/嗷嗷小盒-安装包"
ZIP="$HOME/Downloads/嗷嗷小盒-安装包.zip"
APPS_HS="/Applications/Hammerspoon.app"
APPS_OL="/Applications/Ollama.app"

[ -d "$APPS_HS" ] || { echo "找不到 $APPS_HS，请先安装 Hammerspoon"; exit 2; }
[ -d "$APPS_OL" ] || { echo "找不到 $APPS_OL，请先安装 Ollama"; exit 2; }
[ -x "$SRC/bin/ffmpeg" ] || { echo "找不到 bin/ffmpeg，请先运行 setup/install_deps.sh"; exit 2; }
[ -f "$SRC/models/sensevoice/model.int8.onnx" ] || { echo "找不到语音模型，请先运行 setup/install_deps.sh"; exit 2; }

echo "=== 清理并新建打包目录 ==="
rm -rf "$OUT" "$ZIP"; mkdir -p "$OUT/apps"

echo "=== 0) 编译截图程序，确保安装包带最新版 ==="
bash "$SRC/screenshot/build.sh"

echo "=== 1) 拷贝需要安装的 App（Hammerspoon + Ollama）==="
ditto "$APPS_HS" "$OUT/apps/Hammerspoon.app"
ditto "$APPS_OL" "$OUT/apps/Ollama.app"

echo "=== 2) 拷贝项目本体（含 ffmpeg / 截图程序 / SenseVoice 语音模型）==="
rsync -a \
  --exclude '.git' --exclude '.venv' --exclude '.claude' --exclude '.update-backup' \
  --exclude 'models/whisper-turbo' --exclude 'config.json' \
  --exclude '.DS_Store' --exclude '.longshot_test.html' --exclude 'PRODUCT_LOG.md' \
  --exclude 'windows' --exclude 'wheels' --exclude 'recordings' --exclude 'logs' \
  --exclude 'setup/make_share_package.sh' --exclude 'setup/发布到GitHub.command' \
  --exclude '__pycache__' --exclude '*.pyc' --exclude '*.dSYM' \
  --exclude '*.wav' --exclude '*.mov' --exclude '*.mp4' --exclude '*.m4v' --exclude '*.gif' \
  --exclude '*.tiff' --exclude '*.log' --exclude '*.tmp' --exclude '*.zip' \
  --exclude 'screenshot/analyze' --exclude 'screenshot/analyze_live' \
  --exclude 'screenshot/dupcheck' --exclude 'screenshot/gentest' \
  --exclude 'screenshot/gradshift' --exclude 'screenshot/imgdiff' \
  "$SRC/" "$OUT/ai-toolkit/"
# 朋友拿到的是去掉个人信息（麦克风、个人词条等）的默认配置，不是你本机的 config.json。
python3 "$SRC/core/make_default_config.py" "$SRC/config.json" "$OUT/ai-toolkit/config.default.json"
cp "$OUT/ai-toolkit/config.default.json" "$OUT/ai-toolkit/config.json"
# Whisper 增强模型约 1.5GB，不打进安装包（否则超过 GitHub 单文件 2GB 上限）；需要的人装好后单独下载。

echo "=== 3) 预下载 Python 依赖 wheel（让朋友离线安装）==="
mkdir -p "$OUT/ai-toolkit/wheels"
"$SRC/.venv/bin/pip" download -q sherpa-onnx numpy 'opencc-python-reimplemented==0.1.7' 'mlx-whisper==0.4.3' -d "$OUT/ai-toolkit/wheels" || \
  echo "  (wheel 预下载失败，朋友安装时会联网装，不影响)"

echo "=== 4) 生成朋友用的安装器 install.command ==="
cat > "$OUT/① 双击我安装.command" <<'INSTALL'
#!/bin/bash
cd "$(dirname "$0")"
echo "==============================================="
echo "   嗷嗷小盒 · 安装中（请勿关闭此窗口）"
echo "==============================================="

FAILED=""
fail(){ FAILED="$FAILED\n  · $1"; echo "    ⚠️ $1"; }

# 检查命令行工具（新 Mac 上 /usr/bin/python3 只是一个占位程序，必须先装命令行工具才能用）
if ! xcode-select -p >/dev/null 2>&1 || ! python3 -c "import venv" >/dev/null 2>&1; then
  echo "需要先安装命令行工具，系统会弹窗，请点【安装】，装完后再次双击本文件。"
  xcode-select --install
  exit 0
fi

echo "[1/5] 安装 Hammerspoon 和 Ollama 到 应用程序…"
osascript -e 'quit app "Hammerspoon"' 2>/dev/null; killall Ollama 2>/dev/null; sleep 1   # 重跑安装时先退旧的，免"资源占用"
for app in apps/*.app; do
  name="$(basename "$app")"
  xattr -dr com.apple.quarantine "$app" 2>/dev/null
  rm -rf "/Applications/$name"
  ditto "$app" "/Applications/$name"
done

echo "[2/5] 安装工具到 个人目录/Hui/ai-toolkit …"
mkdir -p "$HOME/Hui"
OLD_CFG=""
if [ -f "$HOME/Hui/ai-toolkit/config.json" ]; then
  OLD_CFG="$(mktemp)"
  cp "$HOME/Hui/ai-toolkit/config.json" "$OLD_CFG"
fi
# 重装时保留已下载的模型、录音和日志，只替换程序文件。
KEEP="$(mktemp -d)"
for item in models recordings logs; do
  [ -e "$HOME/Hui/ai-toolkit/$item" ] && mv "$HOME/Hui/ai-toolkit/$item" "$KEEP/$item"
done
rm -rf "$HOME/Hui/ai-toolkit"
ditto ai-toolkit "$HOME/Hui/ai-toolkit" || fail "复制工具文件失败（磁盘空间不足？）"
PROJ="$HOME/Hui/ai-toolkit"
for item in models recordings logs; do
  [ -e "$KEEP/$item" ] || continue
  if ditto "$KEEP/$item" "$PROJ/$item"; then rm -rf "$KEEP/$item"
  else fail "旧的 $item 没能放回（磁盘空间不足？），原文件暂存在：$KEEP/$item ，请手动拷回 $PROJ/"; fi
done
rmdir "$KEEP" 2>/dev/null
if [ -n "$OLD_CFG" ] && [ -f "$PROJ/core/merge_config.py" ]; then
  python3 "$PROJ/core/merge_config.py" "$OLD_CFG" "$PROJ/config.json" 2>/dev/null || cp "$OLD_CFG" "$PROJ/config.json"
  rm -f "$OLD_CFG"
fi
xattr -dr com.apple.quarantine "$PROJ" 2>/dev/null
chmod +x "$PROJ/bin/ffmpeg" "$PROJ/screenshot/AIShot.app/Contents/MacOS/aishot" "$PROJ/screenshot/stitch" 2>/dev/null

echo "[3/5] 配置语音引擎（Python）…"
if ! python3 -m venv "$PROJ/.venv"; then
  fail "语音引擎环境创建失败"
else
  "$PROJ/.venv/bin/pip" install -q -U pip 2>/dev/null
  if ! "$PROJ/.venv/bin/pip" install -q --no-index --find-links "$PROJ/wheels" sherpa-onnx numpy 'opencc-python-reimplemented==0.1.7' 'mlx-whisper==0.4.3' 2>/dev/null; then
    echo "    离线包不匹配，改为联网安装…"
    "$PROJ/.venv/bin/pip" install -q sherpa-onnx numpy 'opencc-python-reimplemented==0.1.7' 'mlx-whisper==0.4.3' -i https://pypi.tuna.tsinghua.edu.cn/simple \
      || fail "语音引擎组件下载失败（检查网络后重新双击安装）"
  fi
  "$PROJ/.venv/bin/python" -c "import sherpa_onnx, numpy" 2>/dev/null || fail "语音引擎组件不可用，听写和截图翻译暂时不能用"
fi

echo "[4/5] 让 Hammerspoon 加载工具集 + 设为开机启动…"
mkdir -p "$HOME/.hammerspoon"
LINE='dofile(os.getenv("HOME") .. "/Hui/ai-toolkit/hammerspoon/init.lua")'
grep -q ai-toolkit "$HOME/.hammerspoon/init.lua" 2>/dev/null || echo "$LINE" >> "$HOME/.hammerspoon/init.lua"

echo "[5/5] 启动 Ollama（大模型不打进安装包，装完到控制面板自己挑一个下载）…"
OLLAMA="/Applications/Ollama.app/Contents/Resources/ollama"
nohup "$OLLAMA" serve >/tmp/ollama.log 2>&1 &
# 按内存把"推荐型号"写进配置当默认选项（仅默认，不下载；到控制面板点"下载"才会下）
RAM=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
if   [ "$RAM" -lt 12 ]; then MODEL="qwen3:4b"
elif [ "$RAM" -lt 20 ]; then MODEL="qwen3:8b"
else MODEL="qwen3:14b"; fi
python3 - "$PROJ/config.json" "$MODEL" <<'PY'
import json, sys
p, m = sys.argv[1], sys.argv[2]
c = json.load(open(p, encoding="utf-8")); c["models"]["text"] = m
json.dump(c, open(p, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
PY
echo "    已把推荐型号设为 $MODEL（按内存 ${RAM}GB）——还没下载，见下方说明。"

open -a Hammerspoon
echo
if [ -n "$FAILED" ]; then
  echo "==============================================="
  echo "  ⚠️ 安装没有完全成功，以下步骤出了问题："
  printf "$FAILED\n"
  echo
  echo "  处理后重新双击本文件即可（已下载的模型会保留）。"
  echo "==============================================="
  exit 1
fi
echo "==============================================="
echo "  安装完成！还差两步："
echo
echo "  ① 授予权限：系统设置 → 隐私与安全性，把 Hammerspoon 在这三项打开："
echo "       · 辅助功能   · 麦克风   · 屏幕录制与系统录音"
echo
echo "  ② 选并下载一个大模型（翻译/润色/总结要用；听写、截图、录屏不需要它）："
echo "       点屏幕右上角的工具集图标 → 控制面板 → 在『文本大脑』选一个型号 → 点【下载】"
echo "       内存小就选小的(4B/8B)，大就选大的(14B)；下完自动可用。"
echo
echo "  详见『使用说明.txt』。"
echo "==============================================="
INSTALL
chmod +x "$OUT/① 双击我安装.command"

echo "=== 5) 生成使用说明 ==="
cat > "$OUT/使用说明.txt" <<'GUIDE'
嗷嗷小盒 · 使用说明
========================================

【安装】（安装包里不含大模型，所以装得很快；模型你自己挑一个下）
1. 双击「① 双击我安装.command」。
   - 如果提示"无法打开/未受信任"，右键点它 →「打开」→ 再「打开」。
   - 装完窗口会提示"安装完成"。

2. 授予权限：系统设置 → 隐私与安全性，把 Hammerspoon 在这三项里打开：
   · 辅助功能      （监听快捷键、把字粘到光标、检测窗口/界面元素都靠它）
   · 麦克风        （语音听写用）
   · 屏幕录制与系统录音（截图 / 长截图 / 录屏用）
   开完最好重启一次 Hammerspoon（启动台里打开它）。

3. 选并下载一个「文本大脑」大模型（只有 翻译/润色/总结 要用它；
   语音听写、截图、长截图、录屏 都不需要它，可以先不下）：
   · 点屏幕右上角的工具集图标 →「控制面板」。
   · 在「文本大脑」那一行的下拉框里选一个型号 → 点【下载】，会在你电脑上下载：
       Qwen3 1.7B  ~1.4GB（8GB 内存可跑）
       Qwen3 4B    ~2.5GB（建议 8–16GB）
       Qwen3 8B    ~5GB  （建议 16GB）
       Qwen3 14B   ~9GB  （建议 24GB 以上）
       Qwen3 30B   ~18GB （建议 48GB 以上）
     内存小就选小的。下载要联网，较大的要几分钟到几十分钟，下完自动设为当前模型。

【怎么用】（屏幕右上角有工具集图标就代表在运行；点它打开控制面板，点击快捷键框后直接按新按键即可修改）
  🎙 语音听写 ：按一下"右⌘"开始说话，再按一下"右⌘"结束，自动出字
  📸 截图标注 ：按 ⌥A，鼠标移到窗口/按钮上自动高亮(空格切窗口/元素)→单击截取
                 或拖拽框选 → 标注/钉图/提字(OCR)/翻译/保存/复制
  📜 长截图   ：按 ⌥L，框选正文那栏 → 自动向下滚动连拍拼成一张长图 → 标注
  🎬 录屏     ：按 ⌥R，框选区域或整屏录成视频；再按一次/点菜单栏🔴/Esc 停止
                 (纯画面无声音，存到「影片/录屏收集」)
  🎞 GIF录制  ：按 ⌥⇧G，框选区域或整屏录成 GIF 动图(默认最长10秒)；
                 再按一次/点菜单栏🟣/Esc 停止，自动转成 GIF 存到「影片/录屏收集」
  🌐 框选翻译 ：按 ⌥T 后拖拽框选屏幕区域，在旁边逐句对照；点英文旁的扬声器听该词或句子
  ✨ 划词润色 ：选中文字按 ⌥P
  📝 划词总结 ：选中文字按 ⌥S
  📦 收集架   ：按 ⌥G，右侧抽屉看所有截图、录屏和 GIF，可复制/播放/删除

【可选：更准的听写引擎 Whisper】（约 1.5GB，安装包里不带）
  · 默认用安装包自带的 SenseVoice，中文听写够用。
  · 想要中英混说更准：打开「终端」，粘贴下面这行回车，下完在控制面板「语音识别模型」里切到 Whisper：
      bash ~/Hui/ai-toolkit/setup/install_speech_enhancements.sh --whisper

【自动更新】（作者改进了功能后，你这边会收到提醒）
  · 作者发布新版后，你屏幕右上角的工具集图标旁会显示红点，
    点开菜单会有「🆕 有新版本 → 点此更新」，点一下就自动更新到最新，
    你自己改的快捷键、选的模型、设置都会保留不变。
  · 也可以随时点工具集图标 →「检查更新」手动看有没有新版。

【要求】
  · 必须是 Apple 芯片的 Mac（M1/M2/M3/M4/M5）。
  · 全部本地运行，不联网（除了第一次下模型、和更新时拉一下新代码）。

【出问题】
  · 快捷键没反应 / 检测不灵 → 启动台里打开一次 Hammerspoon；
    或 系统设置→隐私与安全性→辅助功能，把 Hammerspoon 重新打勾。
  · 截图程序打不开 → 在"访达"里进入 个人目录/Hui/ai-toolkit/screenshot，
    右键 AIShot.app →「打开」一次。
GUIDE

echo
echo "=== 打包完成 ==="
echo "位置: $OUT"
du -sh "$OUT" 2>/dev/null
echo
echo "=== 生成 GitHub Release 用 zip ==="
ditto -c -k --sequesterRsrc --keepParent "$OUT" "$ZIP"
echo "zip: $ZIP"
du -sh "$ZIP" 2>/dev/null
echo "把 zip 上传到 GitHub Releases；普通用户下载解压后双击「① 双击我安装.command」。"
