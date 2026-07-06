-- 本地 AI 工具集 —— Hammerspoon 入口
-- 在 ~/.hammerspoon/init.lua 里用一行加载它：
--   dofile(os.getenv("HOME") .. "/Hui/ai-toolkit/hammerspoon/init.lua")

local PROJ   = os.getenv("HOME") .. "/Hui/ai-toolkit"
local FFMPEG = PROJ .. "/bin/ffmpeg"
local PY     = PROJ .. "/.venv/bin/python"
local WAV    = PROJ .. "/recordings/clip.wav"
local DASH_URL = "http://127.0.0.1:7799"

local cfg = {}
local function loadConfig()
  cfg = hs.json.read(PROJ .. "/config.json") or {}
end
loadConfig()

------------------------------------------------------------
-- 工具函数
------------------------------------------------------------
local function pasteAtCursor(text)
  if not text or text == "" then return end
  local old = hs.pasteboard.getContents()
  hs.pasteboard.setContents(text)
  hs.eventtap.keyStroke({ "cmd" }, "v")
  hs.timer.doAfter(0.4, function()
    if old then hs.pasteboard.setContents(old) end
  end)
end

local function getSelectedText()
  local old = hs.pasteboard.getContents()
  hs.eventtap.keyStroke({ "cmd" }, "c")
  hs.timer.usleep(120000)
  local sel = hs.pasteboard.getContents()
  if old then hs.timer.doAfter(0.3, function() hs.pasteboard.setContents(old) end) end
  return sel
end

local function parseHotkey(spec)
  local mods, key = {}, nil
  for token in spec:gmatch("[^+]+") do
    local t = token:lower()
    if t == "cmd" or t == "command" then table.insert(mods, "cmd")
    elseif t == "alt" or t == "option" or t == "opt" then table.insert(mods, "alt")
    elseif t == "ctrl" or t == "control" then table.insert(mods, "ctrl")
    elseif t == "shift" then table.insert(mods, "shift")
    else key = t end
  end
  return mods, key
end

------------------------------------------------------------
-- 工具一：语音听写
------------------------------------------------------------
local recTask = nil
-- 用系统默认输入设备（避免连 iPhone 时误用其麦克风）
local function micInput()
  local din = hs.audiodevice.defaultInputDevice()
  if din then local n = din:name(); if n and n ~= "" then return ":" .. n end end
  return ":" .. (cfg.audio_device_index or "0")
end
local function startDictation()
  hs.fs.mkdir(PROJ .. "/recordings")
  recTask = hs.task.new(FFMPEG, nil, {
    "-y", "-f", "avfoundation", "-i", micInput(),
    "-ar", "16000", "-ac", "1", WAV,
  })
  recTask:start()
  hs.alert.show("🎙 录音中…（再按一次结束）", 999)
end
local function stopDictation()
  hs.alert.closeAll()
  if recTask then recTask:terminate(); recTask = nil end
  hs.alert.show("⏳ 转写中…", 999)
  hs.timer.doAfter(0.5, function()
    local t = hs.task.new(PY, function(code, out, err)
      hs.alert.closeAll()
      out = (out or ""):gsub("^%s+", ""):gsub("%s+$", "")
      if out ~= "" then pasteAtCursor(out)
      else hs.alert.show("没听清，再试一次 🙉"); if err and err ~= "" then print("[听写] " .. err) end end
    end, { PROJ .. "/core/transcribe.py", WAV })
    t:start()
  end)
end
-- 切换式：按一下开始，再按一下结束
local dictRecording = false
local function toggleDictation()
  if not dictRecording then dictRecording = true; startDictation()
  else dictRecording = false; stopDictation() end
end

------------------------------------------------------------
-- 文本工具
------------------------------------------------------------
local function textTool(preset, label)
  local sel = getSelectedText()
  if not sel or sel == "" then hs.alert.show("先选中一段文字再按 🙂"); return end
  hs.alert.show("⏳ " .. label .. "中…", 999)
  -- 用临时文件把选中的文字传给程序（比 stdin 稳）
  local tmp = PROJ .. "/recordings/_text.txt"
  local f = io.open(tmp, "w")
  if f then f:write(sel); f:close() end
  local t = hs.task.new(PY, function(code, out, err)
    hs.alert.closeAll()
    os.remove(tmp)
    out = (out or ""):gsub("%s+$", "")
    if out ~= "" then pasteAtCursor(out)
    else hs.alert.show(label .. "失败 — 可能还没下载大模型？点菜单栏 🤖 → 打开控制面板 → 选个型号下载", 4); if err and err ~= "" then print("[" .. label .. "] " .. err) end end
  end, { PROJ .. "/core/llm.py", "--preset", preset, "--infile", tmp })
  t:start()
end

------------------------------------------------------------
-- 绑定 / 解绑快捷键（按 config.json 里的 tools）
------------------------------------------------------------
-- 单独修饰键（按住说话）：名字 -> {keyCode, 设备无关flag名}
local MODKEYS = {
  rightcmd = { 54, "cmd" }, leftcmd = { 55, "cmd" }, cmd = { 54, "cmd" },
  rightoption = { 61, "alt" }, rightalt = { 61, "alt" },
  fn = { 63, "fn" }, rightshift = { 60, "shift" }, rightcontrol = { 62, "ctrl" },
}

-- ⌥A 截图：先用精准检测取景器(见下方 selectRegion，AX透明遮罩→网页内也准)选好区域，
-- 再截全屏、打开 AIShot 并“预选中”那块 → 直达标注/提字/翻译/钉图(放大镜取色+手柄微调也保留)。
-- 真正实现放在 selectRegion 定义之后(见 doScreenshot 实体)，这里先前向声明。
local doScreenshot

------------------------------------------------------------
-- 长截图：框选区域 → 滚动连拍 → 拼接
------------------------------------------------------------
-- 长截图：复用截图程序的选区器(--selectonly) → 滚动连拍 → 拼接
------------------------------------------------------------
-- 自动滚动长截图：框选滚动区域后，分步滚动、稳定后抓拍、到底自动停。
-- 这种节奏比“边滑边拍”更接近飞书/钉钉/CleanShot 的体验，也更不容易被惯性滚动和页面动画干扰。
local longHotkeys, longDir, longRegion, longCount, longStep, longMax, longDone, longFinishing, longPaused, longScale, longExpected, longMenu, longStillCount
local longTargetPx, longDeltaSum, longDeltaCount
local function longFrame(i) return string.format("%s/frame_%03d.tiff", longDir, i) end

local function longCapture(path, cb)
  hs.alert.closeAll()                           -- 截前清掉提示浮层
  hs.task.new("/usr/sbin/screencapture",
    function() if cb then hs.timer.doAfter(0.02, cb) end end,
    { "-x", "-t", "tiff",
      string.format("-R%d,%d,%d,%d", longRegion.x, longRegion.y, longRegion.w, longRegion.h),
      "-o", path }):start()
end

local function longCleanup()
  if longHotkeys then for _, hk in ipairs(longHotkeys) do hk:delete() end; longHotkeys = nil end
  if longMenu then longMenu:delete(); longMenu = nil end
end

local function longStitch()
  if longDone then return end
  longDone = true
  longCleanup()
  hs.alert.show("⏳ 拼接中…", 1.5)
  hs.timer.doAfter(0.5, function()
    local libdir = os.getenv("HOME") .. "/Pictures/截图收集"
    hs.execute("mkdir -p '" .. libdir .. "'")
    local out = libdir .. "/长截图_" .. os.date("%Y%m%d_%H%M%S") .. ".png"
    hs.task.new(PROJ .. "/screenshot/stitch", function(code, so, se)
      if code == 0 then
        local img = hs.image.imageFromPath(out)
        if img then hs.pasteboard.writeObjects(img) end
        -- 打开标注编辑器（可滚动 + 画框/箭头/打码/文字）；保存会覆盖这张图
        hs.task.new("/usr/bin/open", nil, { "-n", PROJ .. "/screenshot/AIShot.app", "--args", "--edit", out }):start()
        hs.alert.show("长截图完成 ✅ 已入收集架 + 复制 + 打开标注编辑器")
      else hs.alert.show("拼接失败：请稍后重试，或缩小选区再截一次"); print("[长截图] " .. (se or "")) end
    end, { longDir, out, tostring(longExpected or 0) }):start()   -- 把期望滚动量传给拼接器
  end)
end

-- 一次进程调用同时拿到「画面变化千分比」和「滚动位移」（比分开跑 imgdiff + --shift 少解码一遍图）。
-- 预期值用「已实测的平均滚动量」：首帧没有先例就传 0(全范围搜索)，
-- 不能传 longTargetPx——不同 App 对合成滚轮的响应倍率不同，猜错会把测量带偏。
local function longProbe(a, b)
  local exp = (longDeltaCount or 0) > 0 and (longExpected or 0) or 0
  local out = hs.execute(string.format("'%s/screenshot/stitch' --probe '%s' '%s' %d", PROJ, a, b, exp))
  local diff = tonumber(out and out:match("DIFF%s+(%d+)")) or 1000
  local delta = tonumber(out and out:match("SHIFT%s+(%d+)")) or 0
  return diff, delta
end

local function longAppendDelta(delta)
  local f = io.open(longDir .. "/deltas.txt", "a")
  if f then f:write(tostring(math.floor(delta)) .. "\n"); f:close() end
  longDeltaSum = (longDeltaSum or 0) + delta
  longDeltaCount = (longDeltaCount or 0) + 1
  longExpected = math.floor(longDeltaSum / math.max(1, longDeltaCount))
end

local function longSetStatus(text)
  if longMenu then longMenu:setTitle(text) end
end

local function longStopAndStitch()
  if longDone or longFinishing then return end
  longFinishing = true
  longSetStatus("📜 收尾")
  local finalp = longDir .. "/final.tiff"
  longCapture(finalp, function()
    if longDone then return end
    local last = longFrame(longCount)
    local diff, delta = longProbe(last, finalp)
    local frameHpx = math.max(1, math.floor(longRegion.h * (longScale or 2)))
    local moveNeed = math.max(10, math.floor(delta * 1000 / frameHpx * 0.2))
    if delta > 8 and diff >= moveNeed then
      longCount = longCount + 1
      longAppendDelta(delta)
      os.rename(finalp, longFrame(longCount))
    else
      os.remove(finalp)
    end
    longSetStatus("📜 拼接中")
    longStitch()
  end)
end

local longGrabLoop

local function longTogglePause()
  if longDone or longFinishing then return end
  longPaused = not longPaused
  if longPaused then
    longSetStatus("📜 暂停")
    hs.alert.show("已暂停：↑/↓ 微调位置，↩ 收尾，空格继续", 1.5)
  else
    longSetStatus(string.format("📜 %d", longCount + 1))
    hs.alert.show("继续自动滚动", 0.8)
    hs.timer.doAfter(0.08, longGrabLoop)
  end
end

-- 分步自动滚动：滚一屏的一部分 → 等页面和惯性稳定 → 抓拍。
-- 连续两次几乎没变化认为到底；用户也可以按 Return 提前完成。
local function longScrollBurst()
  for _ = 1, 2 do
    hs.eventtap.scrollWheel({ 0, -longStep }, {}, "pixel")
    hs.timer.usleep(18000)
  end
end

longGrabLoop = function()
  if longDone or longFinishing then return end
  if longPaused then return end
  local nextp = longDir .. "/next.tiff"
  longScrollBurst()
  longSetStatus(string.format("📜 %d", longCount + 2))
  hs.timer.doAfter(0.30, function()
    longCapture(nextp, function()
      if longDone or longFinishing then return end
      local last = longFrame(longCount)
      -- 变化量闸门：位移估计在"页面没动+内容周期性重复(列表行/表格)"时会把光标闪烁、
      -- 悬浮小动画误判成"又滚了一行"，把页底反复拼十几遍。所以先看画面实际变化了多少(千分比)：
      -- 真滚动 delta 像素至少应改变约 delta/帧高 的像素，远低于此(取2成再兜底10‰)=其实没滚。
      local diff, delta = longProbe(last, nextp)
      local frameHpx = math.max(1, math.floor(longRegion.h * (longScale or 2)))
      local moveNeed = math.max(10, math.floor(delta * 1000 / frameHpx * 0.2))
      if delta < 8 or diff < moveNeed then
        -- 几乎没动：可能到底/惯性未到，丢弃这帧再滚一次；连续两次没动=到底
        longStillCount = longStillCount + 1
        os.remove(nextp)
        if longStillCount >= 2 or longCount >= longMax then
          longStopAndStitch()
        else
          hs.timer.doAfter(0.03, longGrabLoop)
        end
      else
        -- 只要动了就保留：小步=更多重叠=拼得更稳。
        -- 千万不要"嫌步子小就丢帧重滚"——那会让相邻保留帧之间隔两次滚动，超出可拼接范围。
        longStillCount = 0
        longCount = longCount + 1
        longAppendDelta(delta)
        os.rename(nextp, longFrame(longCount))
        if longCount >= longMax then
          longStopAndStitch()
        else
          hs.timer.doAfter(0.03, longGrabLoop)
        end
      end
    end)
  end)
end

local function longManualNudge(dir)
  if longDone or longFinishing then return end
  hs.eventtap.scrollWheel({ 0, dir * longStep }, {}, "pixel")
end

local function longCancel()
  if longDone then return end
  longDone = true
  longFinishing = false
  longCleanup()
  hs.alert.show("已取消长截图")
end

local function longValidRegion()
  if not longRegion or longRegion.full then return false end
  -- 高度下限 150pt：太矮的选区滚一步后剩余重叠不足，拼接器(要求≥200px重叠)无法可靠匹配
  if longRegion.w < 80 or longRegion.h < 150 then return false end
  return true
end

local function longPrimeTarget()
  hs.mouse.absolutePosition({ x = longRegion.x + longRegion.w / 2,
                              y = longRegion.y + longRegion.h / 2 })
  hs.timer.usleep(90000)
  -- 轻轻点一下，让滚动焦点落在所选区域所在的窗口/列表上。
  hs.eventtap.leftClick(hs.mouse.absolutePosition())
  hs.timer.usleep(120000)
end

local function longBuildHotkeys()
  longHotkeys = {
    hs.hotkey.bind({}, "return", longStopAndStitch),
    hs.hotkey.bind({}, "escape", longCancel),
    hs.hotkey.bind({}, "space", longTogglePause),
    hs.hotkey.bind({}, "up", function() longManualNudge(1) end),
    hs.hotkey.bind({}, "down", function() longManualNudge(-1) end),
  }
end

local function longShowGuide()
  hs.alert.show("📜 自动滚动截取中\n空格暂停 · ↑/↓ 微调 · 内容底部对齐后按 ↩ 收尾", 3.0)
  longMenu = hs.menubar.new()
  if longMenu then
    longMenu:setTitle("📜 0")
    longMenu:setTooltip("长截图进行中：点这里以当前内容位置收尾")
    longMenu:setClickCallback(longStopAndStitch)
  end
end

local function longChooseStep()
  local scale = longScale or 2
  local frameHpx = math.floor(longRegion.h * scale)
  -- 每步滚约 28% 帧高(≈72% 重叠，实测滚动量引导下精度足够)，且保证重叠 ≥280px 给拼接器留匹配空间。
  longTargetPx = math.floor(math.max(90, math.min(frameHpx * 0.28, 400)))
  longTargetPx = math.min(longTargetPx, math.max(48, frameHpx - 280))
  longExpected = 0                    -- 每步实际滚多少以 --shift 实测为准(首帧全范围测)
  -- 关键对齐：longScrollBurst 发 2 个滚动事件、每个 longStep 点 → 实际滚动 ≈ 2*longStep*scale 像素。
  -- 步长必须从 longTargetPx 反推；之前两者脱节(实际滚 428px 却按 183px 找匹配)导致长图折叠丢内容。
  longStep = math.max(15, math.floor(longTargetPx / (2 * scale)))
  longMax = math.max(24, math.min(320, math.ceil(90000 / math.max(longTargetPx, 120))))
end

local function longCaptureFirst()
  longCapture(longFrame(0), function()
    if longDone then return end
    longSetStatus("📜 1")
    hs.timer.doAfter(0.05, longGrabLoop)
  end)
end

local function longPrepareDir()
  longDir = "/tmp/aishot_longframes"
  hs.execute("rm -rf '" .. longDir .. "'; mkdir -p '" .. longDir .. "'")
end

local function longStartOrExplain()
  if not longValidRegion() then
    hs.alert.show("选区太小啦：请框选正文/聊天列表这类可滚动区域")
    return
  end
  longPrepareDir()
  longCount = 0
  longStillCount = 0
  longDeltaSum = 0
  longDeltaCount = 0
  longDone = false
  longFinishing = false
  longPaused = false
  longChooseStep()
  longPrimeTarget()
  longBuildHotkeys()
  longShowGuide()
  longCaptureFirst()
end

local function startLongCapture()
  longStartOrExplain()
end

-- 框选 / 智能检测一个区域。cb(region) 或 cb(nil) 取消。
-- 交互：鼠标移到窗口/界面元素上自动高亮 → 单击截取那一块；按住拖拽 = 自由框选；
--        空格 = 在「元素级 / 窗口级」之间切换；Esc 取消；allowFull 时回车 ↩ = 整屏（cb 收到 {full=true}）。
local selTap, selEsc, selCanvas, selFull, selSpace, selRect, selWatch, selCb
-- 面包屑日志：每次截图类快捷键的关键步骤都追记一行，"偶尔没反应"时看 /tmp/aishot_hotkey.log 便知卡在哪一步
local function shotLog(msg)
  local f = io.open("/tmp/aishot_hotkey.log", "a")
  if f then f:write(os.date("%m-%d %H:%M:%S ") .. msg .. "\n"); f:close() end
end
-- 清掉(可能残留的)选区器对象。选区器的事件监听可能被系统在休眠/超时后停用，
-- 留下一层几乎看不见的覆盖层——旧代码此时会静默忽略后续快捷键，表现就是"截图没反应"。
local function selTeardown()
  if selTap then selTap:stop(); selTap = nil end
  if selEsc then selEsc:delete(); selEsc = nil end
  if selFull then selFull:delete(); selFull = nil end
  if selSpace then selSpace:delete(); selSpace = nil end
  if selCanvas then selCanvas:delete(); selCanvas = nil end
  if selRect then selRect:delete(); selRect = nil end
  if selWatch then selWatch:stop(); selWatch = nil end
end
-- 命中检测：返回光标下窗口/元素的全局矩形（winMode=按窗口；否则按界面元素）
local function detectUnder(x, y, winMode, clampFrame)
  local function clamp(r)
    if not r then return nil end
    local x1 = math.max(r.x, clampFrame.x); local y1 = math.max(r.y, clampFrame.y)
    local x2 = math.min(r.x + r.w, clampFrame.x + clampFrame.w)
    local y2 = math.min(r.y + r.h, clampFrame.y + clampFrame.h)
    if x2 - x1 < 8 or y2 - y1 < 8 then return nil end
    return { x = x1, y = y1, w = x2 - x1, h = y2 - y1 }
  end
  if winMode then
    for _, w in ipairs(hs.window.orderedWindows()) do        -- 前→后，第一个命中=最上层
      local app = w:application()
      if app and app:name() ~= "Hammerspoon" then
        local fr = w:frame()
        if fr.w >= 40 and fr.h >= 40 and x >= fr.x and x <= fr.x + fr.w and y >= fr.y and y <= fr.y + fr.h then
          return clamp({ x = fr.x, y = fr.y, w = fr.w, h = fr.h })
        end
      end
    end
    return nil
  end
  local ok, el = pcall(hs.axuielement.systemElementAtPosition, x, y)
  if not ok or not el then return nil end
  local fr = el:attributeValue("AXFrame")
  if not fr then
    local pos = el:attributeValue("AXPosition"); local sz = el:attributeValue("AXSize")
    if pos and sz then fr = { x = pos.x, y = pos.y, w = sz.w, h = sz.h } end
  end
  if not fr or not fr.w or fr.w < 8 or fr.h < 8 then return nil end
  return clamp({ x = fr.x, y = fr.y, w = fr.w, h = fr.h })
end

local function selectRegion(cb, allowFull, startWin)
  if selTap or selCanvas then                                       -- 有残留/进行中的选区器：重置后照常打开新的
    shotLog("selectRegion: 发现残留选区器，自动重置")                -- (旧代码在这里静默 return，是"没反应"的主因之一)
    local oldCb = selCb
    selTeardown(); selCb = nil
    hs.alert.show("已重置上一次未完成的选区", 0.7)
    -- 替被重置的会话补发"取消"：让它的主人(录屏/GIF/长截图)跑自己的取消清理，
    -- 不然对方的"正在框选"旗标永远立着，之后再按它的快捷键就静默没反应
    if oldCb then pcall(oldCb, nil) end
  end
  selCb = cb
  local scr = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local sf = scr:fullFrame()
  selCanvas = hs.canvas.new(sf)
  selCanvas:level(hs.canvas.windowLevels.overlay)
  selCanvas:appendElements(
    { type = "rectangle", action = "fill", fillColor = { alpha = 0.18, white = 0 } },             -- [1] 压暗
    { type = "rectangle", action = "stroke", strokeColor = { alpha = 0 }, strokeWidth = 2 },       -- [2] (弃用占位，保持编号)
    { type = "rectangle", action = "fill", fillColor = { alpha = 0, white = 0.07 } },              -- [3] 提示胶囊底(由 drawHint 设置)
    { type = "text", text = "", textColor = { alpha = 0 } },                                       -- [4] 提示文字(由 drawHint 设置)
    { type = "text", text = "", textColor = { alpha = 0 } })                                       -- [5] 高亮角标(窗口/元素)
  selCanvas:show()
  -- 选框画在独立小画布上：拖拽时只移动这个小窗口(合成器代劳，接近零成本)，
  -- 不然每个拖拽事件都会触发整张视网膜全屏画布重画，选框会拖不上手。
  local RB = 3                                                       -- 描边留边，免得 2.5px 描边被画布边缘裁半
  selRect = hs.canvas.new({ x = 0, y = 0, w = 8, h = 8 })
  selRect:level(hs.canvas.windowLevels.overlay + 1)
  selRect:appendElements({ type = "rectangle", action = "strokeAndFill", strokeWidth = 2.5,
    strokeColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 },
    fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 0.10 },
    frame = { x = RB, y = RB, w = 2, h = 2 } })
  local function moveRect(r)                                         -- r=全局矩形；nil=隐藏
    if r then
      selRect[1].frame = { x = RB, y = RB, w = r.w, h = r.h }
      selRect:frame({ x = r.x - RB, y = r.y - RB, w = r.w + RB * 2, h = r.h + RB * 2 })
      selRect:show()
    else
      selRect:hide()
    end
  end

  local p0, dragging, winMode, detected = nil, false, startWin or false, nil
  local lastT = 0
  local pillW, pillH = 300, allowFull and 122 or 102
  local pillX, pillY = 24, sf.h - pillH - 24                         -- 提示胶囊：左下角(画布坐标，顶左原点)
  local pillShown = true
  local function drawHint()                                          -- 左下角提示胶囊，按 pillShown 显隐
    local a = pillShown and 0.82 or 0
    local ta = pillShown and 1 or 0
    local cur = winMode and "窗口" or "元素"
    local other = winMode and "元素" or "窗口"
    selCanvas[3] = { type = "rectangle", action = "fill", fillColor = { alpha = a, white = 0.07 },
      roundedRectRadii = { xRadius = 10, yRadius = 10 }, frame = { x = pillX, y = pillY, w = pillW, h = pillH } }
    local fullLine = allowFull and "↩ 回车：整屏" or nil
    local hint = string.format("检测：%s\n空格：切换为%s\n单击：截取当前高亮\n拖拽：自由框选%s\nEsc：取消",
      cur, other, fullLine and "\n" .. fullLine or "")
    selCanvas[4] = { type = "text",
      text = hint,
      frame = { x = pillX + 16, y = pillY + 12, w = pillW - 32, h = pillH - 20 },
      textColor = { white = 1, alpha = ta }, textSize = 15, textAlignment = "left" }
  end
  local function showRect(r)                                         -- r=全局矩形，nil=清除
    moveRect(r)
    if r then
      local ly = math.max(0, r.y - sf.y - 20)                        -- 角标贴在框左上(超出屏顶则改到框内)
      selCanvas[5] = { type = "text", text = winMode and " 窗口 " or " 元素 ", textSize = 13,
        textColor = { white = 1, alpha = 1 }, frame = { x = r.x - sf.x, y = ly, w = 60, h = 18 } }
    else
      selCanvas[5] = { type = "text", text = "", textColor = { alpha = 0 } }
    end
  end
  drawHint()

  local function finish(region)
    selTeardown(); selCb = nil
    cb(region)
  end
  if allowFull then selFull = hs.hotkey.bind({}, "return", function() finish({ full = true }) end) end
  selSpace = hs.hotkey.bind({}, "space", function()                 -- 切窗口/元素级，并就地重新检测
    winMode = not winMode; drawHint()
    local mp = hs.mouse.absolutePosition()
    detected = detectUnder(mp.x, mp.y, winMode, sf); showRect(detected)
  end)

  local T = hs.eventtap.event.types
  selTap = hs.eventtap.new({ T.mouseMoved, T.leftMouseDown, T.leftMouseDragged, T.leftMouseUp }, function(e)
    local t, m = e:getType(), e:location()
    if t == T.mouseMoved then
      local cx, cy = m.x - sf.x, m.y - sf.y                         -- 鼠标靠近左下角提示就自动隐藏它(不挡视线)
      local want = not (cx >= pillX - 40 and cx <= pillX + pillW + 40 and cy >= pillY - 40 and cy <= pillY + pillH + 40)
      if want ~= pillShown then pillShown = want; drawHint() end
      if not p0 then                                                -- 未按下时才做悬停检测(带轻微节流)
        local now = hs.timer.secondsSinceEpoch()
        if now - lastT >= 0.04 then
          lastT = now
          detected = detectUnder(m.x, m.y, winMode, sf); showRect(detected)
        end
      end
    elseif t == T.leftMouseDown then
      p0 = m; dragging = false
      -- 按下时不做同步 AX 检测(浏览器里一次要几毫秒，正是拖拽起步发涩的来源之一)；
      -- 单击截取在松手时有兜底检测，悬停高亮平时也一直在跑，不缺这一次。
    elseif t == T.leftMouseDragged and p0 then
      if math.abs(m.x - p0.x) > 6 or math.abs(m.y - p0.y) > 6 then dragging = true end
      if dragging then
        moveRect({ x = math.min(p0.x, m.x), y = math.min(p0.y, m.y),
                   w = math.abs(m.x - p0.x), h = math.abs(m.y - p0.y) })
      end
    elseif t == T.leftMouseUp and p0 then
      local a = p0; p0 = nil
      local w, h = math.abs(m.x - a.x), math.abs(m.y - a.y)
      if dragging and w >= 8 and h >= 8 then                        -- 自由框选：≥8×8 就有效
        -- (旧代码 <50×50 静默取消 = 用户说的"框小了就失效"；单击检测小元素本来就允许到 8，两边对齐)
        finish({ x = math.floor(math.min(a.x, m.x)), y = math.floor(math.min(a.y, m.y)),
                 w = math.floor(w), h = math.floor(h) })
      else                                                          -- 单击/手抖极小拖拽：截取当前高亮块
        local r = detected or detectUnder(m.x, m.y, winMode, sf)     -- 再兜底检测一次
        if r then finish({ x = math.floor(r.x), y = math.floor(r.y), w = math.floor(r.w), h = math.floor(r.h) })
        else hs.alert.show("这里没检测到内容，请拖拽框选 或按 Esc 取消", 1.2) end
      end
    end
    return true                                                     -- 吞掉鼠标事件，别让底下页面响应
  end)
  selTap:start()
  selEsc = hs.hotkey.bind({}, "escape", function() finish(nil) end)
  -- 看门狗：macOS 会在休眠/超时后停用事件监听(和听写键遇到过的是同一个问题)，
  -- 停用后选区器点不动也关不掉，还会挡住下一次截图。每 2 秒检查，被停用就自动重启。
  selWatch = hs.timer.new(2, function()
    if selTap and not selTap:isEnabled() then
      shotLog("selectRegion: 事件监听被系统停用，已自动重启")
      selTap:start()
    end
  end):start()
end

local function doLongShot()
  hs.alert.show("📜 长截图：移到窗口/正文上单击直接选中，或拖拽框选；空格切窗口/元素；Esc 取消", 2.5)
  selectRegion(function(region)
    if not region then hs.alert.show("已取消长截图"); return end
    local scr = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    local mode = scr:currentMode()
    longScale = (mode and mode.scale) or 2                    -- Retina 缩放(通常2)
    longRegion = region                                       -- 用户框选的区域(全局点坐标，screencapture -R 直接用)
    hs.alert.show("📜 即将自动向下滚动截取所选区域\n到底自动停 · Esc 取消 · ↩ 提前完成", 1.0)
    hs.timer.doAfter(1.1, startLongCapture)
  end)
end

------------------------------------------------------------
-- 工具：录屏（系统自带 screencapture -v，零依赖；框选区域或整屏）
-- 开始/停止用同一个快捷键切换；停止靠给进程发 SIGINT(才能写出完整 mov)
------------------------------------------------------------
local recVidTask, recVidPid, recVidOut, recVidMenu, recVidTimer, recVidStart, recVidHotkeys, recVidStopping, recVidSelecting

local function recVidFinish()
  if not recVidTask or recVidStopping then return end
  recVidStopping = true
  if recVidHotkeys then for _, hk in ipairs(recVidHotkeys) do hk:delete() end; recVidHotkeys = nil end
  if recVidTimer then recVidTimer:stop(); recVidTimer = nil end
  if recVidMenu then recVidMenu:delete(); recVidMenu = nil end
  hs.alert.closeAll()
  local pid, out = recVidPid, recVidOut
  recVidTask = nil; recVidPid = nil
  -- 关键：screencapture 录屏要发 SIGINT 才会正常收尾写文件（SIGTERM/terminate 会把文件丢掉）
  if pid then hs.execute("kill -INT " .. pid) end
  hs.alert.show("⏳ 正在保存录屏…", 1.5)
  hs.timer.doAfter(1.6, function()
    recVidStopping = false
    if out and hs.fs.attributes(out) then
      hs.execute(string.format("open -R '%s'", out))                 -- 在访达里高亮这个文件
      hs.alert.show("录屏完成 ✅ 已存到「影片/录屏收集」并在访达打开")
    else
      hs.alert.show("录屏好像没保存成功 😕（看看是否给了屏幕录制权限）")
    end
  end)
end

local function startScreenRecord(region)                              -- region=nil → 整屏
  local libdir = os.getenv("HOME") .. "/Movies/录屏收集"
  hs.execute("mkdir -p '" .. libdir .. "'")
  recVidOut = libdir .. "/录屏_" .. os.date("%Y%m%d_%H%M%S") .. ".mov"
  local args = { "-v", "-x", "-k" }                                  -- -x 静音 -k 显示鼠标点击
  if region and not region.full then
    table.insert(args, string.format("-R%d,%d,%d,%d", region.x, region.y, region.w, region.h))
  end
  table.insert(args, recVidOut)
  recVidTask = hs.task.new("/usr/sbin/screencapture", function() end, args)
  recVidTask:start()
  recVidPid = recVidTask:pid()
  recVidStart = os.time()
  recVidMenu = hs.menubar.new()                                      -- 菜单栏红点+计时，点它即停
  local function tick()
    if not recVidMenu then return end
    local s = os.time() - (recVidStart or os.time())
    recVidMenu:setTitle(string.format("🔴 %d:%02d", math.floor(s / 60), s % 60))
  end
  tick()
  if recVidMenu then recVidMenu:setClickCallback(recVidFinish) end
  recVidTimer = hs.timer.new(1, tick):start()
  recVidHotkeys = { hs.hotkey.bind({}, "escape", recVidFinish) }     -- Esc 也能停（主快捷键由 toggle 处理）
  hs.alert.show("🔴 录制中（纯画面·无声音）…  再按一次快捷键 / 点菜单栏 🔴 / Esc  即可停止", 2.5)
end

local function doRecord()
  recVidSelecting = true                                             -- 标记"框选中"，挡住重复进入
  hs.alert.show("🎬 录屏（无声音）：移到窗口上单击直接选中，或拖拽框选；整屏按回车 ↩；空格切窗口/元素；取消按 Esc", 3.5)
  selectRegion(function(region)
    recVidSelecting = false
    if not region then hs.alert.show("已取消录屏"); return end
    startScreenRecord(region)
  end, true)                                                         -- allowFull：回车=整屏
end

-- GIF 录制状态：提前声明，供录屏 / GIF 两处互斥判断共用（Lua 里 local 函数只对其后代码可见，所以必须放在 toggleRecord 之前）
local gifTask, gifPid, gifMovTmp, gifOut, gifMenu, gifTimer, gifAutoTimer, gifStart, gifHotkeys, gifStopping, gifSelecting, gifConverting
local function gifBusy()
  return gifTask or gifStopping or gifSelecting or gifConverting
end

-- 同一个快捷键：没在录就开始（先框选），正在录就停止
local function toggleRecord()
  if gifBusy() then hs.alert.show("正在录制/生成 GIF，请稍后再录屏"); return end
  if recVidStopping then hs.alert.show("正在保存上一段录屏，请稍候…"); return end  -- 收尾窗口期，忽略
  if recVidTask then recVidFinish()
  elseif recVidSelecting then return                                 -- 正在框选，别叠第二个选区器（取消用 Esc）
  else doRecord() end
end


------------------------------------------------------------
-- 工具：GIF录制（先录临时 mov，再用 ffmpeg 转成 GIF）
-- 注：gifTask 等状态变量与 gifBusy() 已在上方（录屏之前）声明，供互斥判断共用
------------------------------------------------------------
local function gifMaxSeconds()
  local n = tonumber((((cfg.tools or {}).gif or {}).max_seconds) or 10) or 10
  if n < 1 then n = 1 end
  if n > 60 then n = 60 end
  return n
end

local function convertGif(mov, out)
  gifConverting = true
  hs.alert.show("⏳ 正在生成 GIF…", 999)
  local tmp = out .. ".tmp.gif"
  os.remove(tmp)
  -- 表情包/微信内联动图友好参数：宽最多 480、10fps、128 色 + bayer 抖动。
  -- 目的是把 GIF 压到 ~1MB 级别，微信才会当"会动的表情"内联显示，而不是当大文件发。
  -- 宽度用 force_original_aspect_ratio=decrease：大画面缩到 480 内，小画面保持原样不放大。
  local W = tonumber((((cfg.tools or {}).gif or {}).max_width)) or 480   -- 想更清晰可在 config.json 的 gif.max_width 调大
  local FPS = tonumber((((cfg.tools or {}).gif or {}).fps)) or 10
  local filter = string.format(
    "fps=%d,scale=w=%d:h=%d:force_original_aspect_ratio=decrease:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=128[p];[s1][p]paletteuse=dither=bayer:bayer_scale=5",
    FPS, W, W)
  local t = hs.task.new(FFMPEG, function(code, _, err)
    gifConverting = false
    hs.alert.closeAll()
    if code == 0 and hs.fs.attributes(tmp) then
      os.rename(tmp, out)
      os.remove(mov)
      hs.execute(string.format("open -R '%s'", out))
      hs.alert.show("GIF 完成 ✅ 已存到「影片/录屏收集」")
    else
      hs.alert.show("GIF 生成失败 😕（请检查 ffmpeg）", 4)
      if err and err ~= "" then print("[GIF] " .. err) end
    end
  end, { "-y", "-i", mov, "-filter_complex", filter, "-loop", "0", tmp })
  t:start()
end

local function gifRecFinish()
  if (not gifTask) or gifStopping then return end
  gifStopping = true
  if gifHotkeys then for _, hk in ipairs(gifHotkeys) do hk:delete() end; gifHotkeys = nil end
  if gifTimer then gifTimer:stop(); gifTimer = nil end
  if gifAutoTimer then gifAutoTimer:stop(); gifAutoTimer = nil end
  if gifMenu then gifMenu:delete(); gifMenu = nil end
  hs.alert.closeAll()
  local pid, mov, out = gifPid, gifMovTmp, gifOut
  gifTask = nil; gifPid = nil
  if pid then hs.execute("kill -INT " .. pid) end
  hs.alert.show("⏳ 正在保存并转换 GIF…", 999)
  hs.timer.doAfter(1.8, function()
    gifStopping = false
    if mov and hs.fs.attributes(mov) then convertGif(mov, out)
    else hs.alert.show("GIF 录制好像没保存成功 😕（看看是否给了屏幕录制权限）", 4) end
  end)
end

local function startGifRecord(region)
  if recVidTask or recVidStopping or recVidSelecting then hs.alert.show("正在录屏/保存中，请稍后再录 GIF"); return end
  local libdir = os.getenv("HOME") .. "/Movies/录屏收集"
  hs.execute("mkdir -p '" .. libdir .. "'")
  hs.execute("mkdir -p '" .. PROJ .. "/recordings'")
  local stamp = os.date("%Y%m%d_%H%M%S")
  gifMovTmp = PROJ .. "/recordings/gif_" .. stamp .. ".mov"
  gifOut = libdir .. "/GIF_" .. stamp .. ".gif"
  local args = { "-v", "-x", "-k" }
  if region and not region.full then
    table.insert(args, string.format("-R%d,%d,%d,%d", region.x, region.y, region.w, region.h))
  end
  table.insert(args, gifMovTmp)
  gifTask = hs.task.new("/usr/sbin/screencapture", function() end, args)
  gifTask:start(); gifPid = gifTask:pid(); gifStart = os.time()
  local maxS = gifMaxSeconds()
  gifMenu = hs.menubar.new()
  local function tick()
    if not gifMenu then return end
    local s = os.time() - (gifStart or os.time())
    gifMenu:setTitle(string.format("🟣GIF %d:%02d/%ds", math.floor(s / 60), s % 60, maxS))
  end
  tick(); if gifMenu then gifMenu:setClickCallback(gifRecFinish) end
  gifTimer = hs.timer.new(1, tick):start()
  gifAutoTimer = hs.timer.doAfter(maxS, gifRecFinish)
  gifHotkeys = { hs.hotkey.bind({}, "escape", gifRecFinish) }
  hs.alert.show(string.format("🟣 GIF录制中（最长%d秒）… 再按快捷键 / 点菜单栏 / Esc 停止", maxS), 2.5)
end

local function doGifRecord()
  if recVidTask or recVidStopping or recVidSelecting then hs.alert.show("正在录屏/保存中，请稍后再录 GIF"); return end
  if gifConverting then hs.alert.show("正在生成 GIF，请稍候…"); return end
  gifSelecting = true
  hs.alert.show("🎞 GIF录制：移到窗口上单击直接选中，或拖拽框选；整屏按回车 ↩；Esc 取消", 3.5)
  selectRegion(function(region)
    gifSelecting = false
    if not region then hs.alert.show("已取消 GIF录制"); return end
    startGifRecord(region)
  end, true)
end

local function toggleGifRecord()
  if gifStopping then hs.alert.show("正在保存上一段 GIF，请稍候…"); return end
  if gifConverting then hs.alert.show("正在生成 GIF，请稍候…"); return end
  if gifTask then gifRecFinish()
  elseif gifSelecting then return
  else doGifRecord() end
end

-- ⌥A 截图实体：精准检测取景(selectRegion，网页内也准) → 截全屏 → ShotWindow 预选中那块 → 直达标注/提字/翻译/钉图
function doScreenshot()
  -- 不再弹中间 hs.alert 提示；选区器左下角已有操作说明，避免提示遮挡截图目标。
  shotLog("⌥A: 打开选区器")
  selectRegion(function(region)
    if not region then shotLog("⌥A: 已取消"); return end
    hs.alert.closeAll(0)                                             -- 截前立即清掉提示浮层，避免把“截图提示”截进画面
    local APP = PROJ .. "/screenshot/AIShot.app"
    local full = "/tmp/aifull.tiff"; os.remove(full)
    local scr = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    local f = scr:fullFrame()
    local rx, ry, rw, rh
    if region.full then rx, ry, rw, rh = 0, 0, math.floor(f.w), math.floor(f.h)
    else rx, ry, rw, rh = math.floor(region.x - f.x), math.floor(region.y - f.y), region.w, region.h end
    hs.task.new("/usr/sbin/screencapture", function(code)
      local file = io.open(full, "r")
      if file then file:close()
        shotLog("⌥A: 截屏成功 → 打开标注")
        hs.task.new("/usr/bin/open", nil, { "-n", APP, "--args", "--shot", full,
          "--presel", string.format("%d,%d,%d,%d", rx, ry, rw, rh) }):start()
      else
        -- 旧代码走到这里什么都不做——屏幕录制权限被系统收回时，表现就是"框选完没反应"
        shotLog("⌥A: 截屏失败 code=" .. tostring(code))
        hs.alert.show("截屏失败 ⚠️\n请到 系统设置→隐私与安全性→屏幕录制 确认已允许 Hammerspoon，然后重试", 3.5)
      end
    end, { "-x", "-t", "tiff", string.format("-R%d,%d,%d,%d", f.x, f.y, f.w, f.h), "-o", full }):start()
  end, true)
end

local bound = {}
local dictTap = nil
local function bindAll()
  for _, hk in ipairs(bound) do hk:delete() end
  bound = {}
  if dictTap then dictTap:stop(); dictTap = nil end
  for key, tool in pairs(cfg.tools or {}) do
    if tool.enabled and tool.hotkey and tool.hotkey ~= "" then
      local spec = tool.hotkey:lower()
      local mod = (tool.kind == "speech") and MODKEYS[spec] or nil
      if mod then
        -- 按住单个修饰键说话（监听 flagsChanged）
        dictTap = hs.eventtap.new({ hs.eventtap.event.types.flagsChanged }, function(e)
          -- 仅在"按下"那一刻切换：按一下开始，再按一下结束
          if e:getKeyCode() == mod[1] and e:getFlags()[mod[2]] then toggleDictation() end
          return false
        end)
        dictTap:start()
      else
        local mods, k = parseHotkey(tool.hotkey)
        if k then
          if tool.kind == "speech" then
            table.insert(bound, hs.hotkey.bind(mods, k, toggleDictation))
          elseif tool.kind == "screenshot" then
            table.insert(bound, hs.hotkey.bind(mods, k, doScreenshot))
          elseif tool.kind == "longshot" then
            table.insert(bound, hs.hotkey.bind(mods, k, doLongShot))
          elseif tool.kind == "record" then
            table.insert(bound, hs.hotkey.bind(mods, k, toggleRecord))
          elseif tool.kind == "gif" then
            table.insert(bound, hs.hotkey.bind(mods, k, toggleGifRecord))
          else
            local preset, label = tool.preset, tool.name
            table.insert(bound, hs.hotkey.bind(mods, k, function() textTool(preset, label) end))
          end
        end
      end
    end
  end
end

------------------------------------------------------------
-- 控制面板（独立窗口，用 hs.webview 显示同一个面板）
------------------------------------------------------------
local dashWin = nil
local function openDashboard()
  if dashWin then dashWin:show():bringToFront(true); return end
  local scr = hs.screen.mainScreen():frame()
  local w, h = 900, 760
  dashWin = hs.webview.new({ x = scr.x + (scr.w - w) / 2, y = scr.y + (scr.h - h) / 2, w = w, h = h })
    :windowStyle({ "titled", "closable", "resizable" })
    :windowTitle("本地 AI 工具集 · 控制面板")
    :allowTextEntry(true)
    :deleteOnClose(true)
    :windowCallback(function(action) if action == "closing" then dashWin = nil end end)
    :url(DASH_URL)
  dashWin:show():bringToFront(true)
end

-- 截图收集架（右侧抽屉）
local trayWin = nil
local function toggleTray()
  if trayWin then trayWin:delete(); trayWin = nil; return end
  local f = hs.screen.mainScreen():frame()
  local W = 320
  trayWin = hs.webview.new({ x = f.x + f.w - W, y = f.y, w = W, h = f.h })
    :windowStyle({ "titled", "closable", "resizable" })
    :windowTitle("📸 截图·录屏 收集")
    :deleteOnClose(true)
    :windowCallback(function(a) if a == "closing" then trayWin = nil end end)
    :url(DASH_URL .. "/tray")
  trayWin:show():bringToFront(true)
end

------------------------------------------------------------
-- 自动更新：定时查 GitHub 仓库版本，有新版就在菜单栏提示，一键拉取覆盖更新(保留用户设置)
------------------------------------------------------------
local refreshMenu                                                   -- 前向声明：checkUpdate 在 refreshMenu 定义之前就要用它
local function localVersion()
  local f = io.open(PROJ .. "/VERSION"); local v = f and f:read("*l"); if f then f:close() end
  return (v or ""):gsub("%s+$", "")
end
local updateAvail, updateRemoteVer = false, nil
local updating = false
local function checkUpdate(manual)
  local repo = (cfg.update_repo or ""):gsub("%s+", "")
  if repo == "" then if manual then hs.alert.show("还没设置更新源（GitHub 仓库）") end; return end
  if manual then hs.alert.show("⏳ 检查更新中…", 1) end
  local url = "https://raw.githubusercontent.com/" .. repo .. "/main/VERSION"
  hs.task.new("/usr/bin/curl", function(code, out)
    local remote = (out or ""):gsub("%s+$", "")
    if code == 0 and remote ~= "" then
      if remote ~= localVersion() then
        updateAvail = true; updateRemoteVer = remote; refreshMenu()
        if manual then hs.alert.show("🆕 有新版本，点菜单栏 🤖 → 更新") end
      else
        updateAvail = false; refreshMenu()
        if manual then hs.alert.show("已经是最新版 ✅") end
      end
    elseif manual then hs.alert.show("检查更新失败（网络？仓库名？）") end
  end, { "-fsL", "--connect-timeout", "10", "--max-time", "20", url }):start()
end
local function doUpdate()
  if updating then return end
  local repo = (cfg.update_repo or ""):gsub("%s+", "")
  if repo == "" then return end
  updating = true
  hs.alert.show("⏳ 正在更新到最新版…（下载+覆盖，请稍候）", 999)
  hs.task.new("/bin/bash", function(code, _, se)
    updating = false; hs.alert.closeAll()
    if code == 0 then
      updateAvail = false
      hs.alert.show("✅ 已更新到最新版，正在重载…")
      hs.timer.doAfter(1.0, function() hs.reload() end)
    else
      hs.alert.show("更新失败，稍后再试（已保留你的配置不变）"); if se and se ~= "" then print("[更新] " .. se) end
    end
  end, { PROJ .. "/core/selfupdate.sh", repo }):start()
end

------------------------------------------------------------
-- 菜单栏图标
------------------------------------------------------------
menu = hs.menubar.new()  -- 用全局变量持有，防止被 Lua 垃圾回收导致图标消失
function refreshMenu()                                              -- 复用上面的前向声明(不要再 local)
  if not menu then return end
  menu:setTitle(updateAvail and "🤖🔴" or "🤖")
  local items = { { title = "本地 AI 工具集", disabled = true }, { title = "-" } }
  for _, key in ipairs({ "dictation", "translate", "polish", "summarize", "screenshot", "longshot", "record", "gif" }) do
    local t = (cfg.tools or {})[key]
    if t then
      table.insert(items, {
        title = string.format("%s %s   [%s]", t.icon or "•", t.name, t.hotkey or "未设"),
        checked = t.enabled,
        fn = function() openDashboard() end,
      })
    end
  end
  table.insert(items, { title = "-" })
  table.insert(items, { title = "文本模型: " .. ((cfg.models or {}).text or "未设"), disabled = true })
  table.insert(items, { title = "语音模型: " .. ((cfg.models or {}).speech or "未设"), disabled = true })
  table.insert(items, { title = "-" })
  table.insert(items, { title = "📸 截图·录屏 收集 (⌥G)", fn = function() toggleTray() end })
  table.insert(items, { title = "⚙︎ 打开控制面板", fn = function() openDashboard() end })
  table.insert(items, { title = "-" })
  if updateAvail then
    table.insert(items, { title = "🆕 有新版本（" .. (updateRemoteVer or "") .. "）→ 点此更新", fn = function() doUpdate() end })
  else
    table.insert(items, { title = "↻ 检查更新", fn = function() checkUpdate(true) end })
  end
  table.insert(items, { title = "↻ 重新加载", fn = function() hs.reload() end })
  menu:setMenu(items)
end

------------------------------------------------------------
-- 控制面板服务器（本地网页）
------------------------------------------------------------
local serverTask = hs.task.new("/usr/bin/python3", nil, { PROJ .. "/ui/server.py" })
serverTask:start()

------------------------------------------------------------
-- 配置变更自动重载
------------------------------------------------------------
local watcher = hs.pathwatcher.new(PROJ .. "/config.json", function()
  loadConfig(); bindAll(); refreshMenu()
  hs.alert.show("设置已更新 ✅")
end):start()

-- 设置开机自动启动，避免每次手动开
hs.autoLaunch(true)

bindAll()

------------------------------------------------------------
-- 自愈：听写用的修饰键监听(eventtap)偶尔被系统(休眠/超时/用户输入)禁用，
-- 会导致"过一会儿按右⌘没反应、要重载"。这里定时检查并自动重启，免手动重载。
------------------------------------------------------------
local function reviveDictTap()
  if dictTap and not dictTap:isEnabled() then
    dictTap:start()
    print("[听写] 监听曾被系统禁用，已自动重启")
  end
end
dictWatchdog = hs.timer.new(4, reviveDictTap):start()        -- 每4秒检查一次（全局持有防GC）
dictWake = hs.caffeinate.watcher.new(function(ev)            -- 休眠/锁屏唤醒后立刻补一枪
  local W = hs.caffeinate.watcher
  if ev == W.systemDidWake or ev == W.screensDidWake or ev == W.sessionDidBecomeActive then
    hs.timer.doAfter(1.5, reviveDictTap)
  end
end):start()

refreshMenu()
hs.hotkey.bind({ "alt" }, "g", toggleTray)   -- ⌥G 开关截图收集架

-- 启动 12 秒后自动查一次更新；之后每 6 小时查一次（都不阻塞、不打扰）
hs.timer.doAfter(12, function() checkUpdate(false) end)
updateTimer = hs.timer.new(6 * 3600, function() checkUpdate(false) end):start()  -- 全局持有防GC

local function devUrlTriggersEnabled()
  local dev = cfg.developer or {}
  return dev.url_triggers == true or os.getenv("AI_TOOLKIT_DEV_URLS") == "1"
end

if devUrlTriggersEnabled() then
-- 自动化验证用：URL 触发器。正式版默认关闭；开发时可在 config.json 打开 developer.url_triggers。
hs.urlevent.bind("longshot", function() doLongShot() end)
hs.urlevent.bind("record", function() toggleRecord() end)            -- 录屏开始/停止切换
hs.urlevent.bind("gifrecord", function() toggleGifRecord() end)      -- GIF录制开始/停止切换
hs.urlevent.bind("detectprobe", function()                           -- 可行性探针：命中测试能否拿到元素边框
  local f = io.open("/tmp/detect_probe.txt", "w")
  -- 聚焦 Chrome，鼠标移到其窗口内一个位置，做命中测试
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus() end end
  hs.timer.usleep(400000)
  local mp = hs.mouse.absolutePosition()
  local win = app and (app:mainWindow())
  local probePts = {}
  if win then local fr = win:frame()
    probePts = {
      { x = fr.x + fr.w/2, y = fr.y + 60 },     -- 顶部工具栏区域
      { x = fr.x + fr.w/2, y = fr.y + fr.h/2 }, -- 正文区域
    }
  else probePts = { { x = mp.x, y = mp.y } } end
  for i, p in ipairs(probePts) do
    f:write(string.format("--- 探测点%d (%.0f,%.0f) ---\n", i, p.x, p.y))
    local el = hs.axuielement.systemElementAtPosition(p.x, p.y)
    if not el then f:write("  systemElementAtPosition 返回 nil\n")
    else
      local role = el:attributeValue("AXRole")
      local frame = el:attributeValue("AXFrame")
      local pos = el:attributeValue("AXPosition")
      local size = el:attributeValue("AXSize")
      f:write("  AXRole=" .. tostring(role) .. "\n")
      f:write("  AXFrame=" .. (frame and string.format("%.0f,%.0f,%.0f,%.0f", frame.x, frame.y, frame.w, frame.h) or "nil") .. "\n")
      f:write("  AXPosition=" .. tostring(pos and (pos.x..","..pos.y)) .. "  AXSize=" .. tostring(size and (size.w..","..size.h)) .. "\n")
      -- 看父链能否走到"更大块"的元素(用于 window/element 两级)
      local parent = el:attributeValue("AXParent")
      local pframe = parent and parent:attributeValue("AXFrame")
      f:write("  父元素 AXRole=" .. tostring(parent and parent:attributeValue("AXRole")) ..
              "  AXFrame=" .. (pframe and string.format("%.0f,%.0f,%.0f,%.0f", pframe.x, pframe.y, pframe.w, pframe.h) or "nil") .. "\n")
    end
  end
  f:write("--- orderedWindows 数=" .. #hs.window.orderedWindows() .. " ---\n")
  for i, w in ipairs(hs.window.orderedWindows()) do
    if i > 5 then break end
    local fr = w:frame()
    f:write(string.format("  win%d %s [%s] %.0f,%.0f,%.0f,%.0f\n", i,
      (w:application() and w:application():name() or "?"), tostring(w:title()):sub(1,20), fr.x, fr.y, fr.w, fr.h))
  end
  -- 关键测试：盖一层全屏压暗 canvas 后，命中测试还能不能看穿到底下的应用？
  if win and #probePts >= 2 then
    local scr = hs.screen.mainScreen():fullFrame()
    local testCanvas = hs.canvas.new(scr)
    testCanvas:level(hs.canvas.windowLevels.overlay)
    testCanvas:appendElements({ type = "rectangle", action = "fill", fillColor = { alpha = 0.18, white = 0 } })
    testCanvas:show()
    hs.timer.usleep(300000)
    local p = probePts[2]
    local el2 = hs.axuielement.systemElementAtPosition(p.x, p.y)
    local role2 = el2 and el2:attributeValue("AXRole")
    -- 找出这个元素属于哪个 App（看是不是被 Hammerspoon 自己的遮罩挡了）
    local appOfEl = "?"
    local cur = el2
    for _ = 1, 12 do
      if not cur then break end
      local r = cur:attributeValue("AXRole")
      if r == "AXApplication" then appOfEl = tostring(cur:attributeValue("AXTitle")); break end
      cur = cur:attributeValue("AXParent")
    end
    f:write("--- 遮罩canvas在场时命中点2 ---\n")
    f:write("  AXRole=" .. tostring(role2) .. "  所属App=" .. appOfEl .. "\n")
    f:write(appOfEl == "Hammerspoon" and "  ❌ 被遮罩挡住(返回了Hammerspoon自己)\n" or "  ✅ 看穿了遮罩(返回底下应用的元素)\n")
    testCanvas:delete()
  end
  f:close()
end)
hs.urlevent.bind("recordfull", function()                            -- 自动化：直接整屏录制(跳过框选)
  if recVidTask then recVidFinish() else startScreenRecord(nil) end
end)
hs.urlevent.bind("gifrecordfull", function()                         -- 自动化：直接整屏录 GIF(跳过框选)
  if gifTask then gifRecFinish() else startGifRecord(nil) end
end)
hs.urlevent.bind("longtest", function()   -- 自动化：先把 Chrome 窗口聚焦并最大化，再长截图
  local app = hs.application.find("Google Chrome")
  if app then
    app:activate()
    local win = app:mainWindow() or (app:allWindows() or {})[1]
    if win then win:focus(); win:maximize() end
  end
  hs.timer.doAfter(0.8, doLongShot)
end)
hs.urlevent.bind("regiontest", function()   -- 自动化：聚焦Chrome → 模拟拖拽框选一个区域 → 长截图
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus(); w:maximize() end end
  hs.timer.doAfter(1.0, function()
    doLongShot()
    local ME, TY = hs.eventtap.event.newMouseEvent, hs.eventtap.event.types
    hs.timer.doAfter(0.6, function() ME(TY.leftMouseDown, { x = 220, y = 170 }):post() end)
    hs.timer.doAfter(0.70, function() ME(TY.leftMouseDragged, { x = 650, y = 600 }):post() end)
    hs.timer.doAfter(0.80, function() ME(TY.leftMouseDragged, { x = 1150, y = 980 }):post() end)
    hs.timer.doAfter(0.90, function() ME(TY.leftMouseUp, { x = 1150, y = 980 }):post() end)
  end)
end)
-- 自动化：驱动真实 selectRegion 验证检测交互（结果写 /tmp/detect_test.txt）
local function _detectRun(mode)
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus(); w:maximize() end end
  hs.timer.doAfter(0.9, function()
    selectRegion(function(region)
      local f = io.open("/tmp/detect_test.txt", "w")
      f:write("mode=" .. mode .. " region=" .. (region and (region.full and "FULL" or
        string.format("%d,%d,%d,%d", region.x, region.y, region.w, region.h)) or "nil") .. "\n")
      f:close()
    end)
    local ME, TY = hs.eventtap.event.newMouseEvent, hs.eventtap.event.types
    local pt = { x = 864, y = 546 }                                  -- Chrome 正文区
    if mode == "click" then                                          -- 移到元素→单击截取
      hs.timer.doAfter(0.3, function() ME(TY.mouseMoved, pt):post() end)
      hs.timer.doAfter(0.5, function() ME(TY.mouseMoved, { x = 866, y = 548 }):post() end)
      hs.timer.doAfter(0.8, function() ME(TY.leftMouseDown, pt):post() end)
      hs.timer.doAfter(0.9, function() ME(TY.leftMouseUp, pt):post() end)
    elseif mode == "drag" then                                       -- 自由拖拽框选
      hs.timer.doAfter(0.3, function() ME(TY.leftMouseDown, { x = 300, y = 250 }):post() end)
      hs.timer.doAfter(0.45, function() ME(TY.leftMouseDragged, { x = 700, y = 600 }):post() end)
      hs.timer.doAfter(0.6, function() ME(TY.leftMouseDragged, { x = 900, y = 760 }):post() end)
      hs.timer.doAfter(0.75, function() ME(TY.leftMouseUp, { x = 900, y = 760 }):post() end)
    end
  end)
end
hs.urlevent.bind("shottest", function() doScreenshot() end)         -- 完整 ⌥A 流程(检测取景)
local function _readPt()                                             -- 从 /tmp/aimove_pt.txt 读 "x y"
  local f = io.open("/tmp/aimove_pt.txt"); local s = f and f:read("*a"); if f then f:close() end
  local x, y = (s or "700 400"):match("(%-?%d+)%s+(%-?%d+)")
  return { x = tonumber(x) or 700, y = tonumber(y) or 400 }
end
hs.urlevent.bind("aimove", function()                               -- 测试用:真鼠标移到指定点触发悬停高亮
  local p = _readPt()
  hs.mouse.absolutePosition(p)
  hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.mouseMoved, p):post()
end)
hs.urlevent.bind("selonly", function() selectRegion(function() end, true) end)  -- 测试用:只打开选区器(不模拟点击)
hs.urlevent.bind("selesc", function() hs.eventtap.keyStroke({}, "escape") end)  -- 测试用:发 Esc 关掉选区器
hs.urlevent.bind("selwinshow", function()                           -- 测试用:以"窗口模式"开框选器，在指定点显示窗口高亮
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus(); w:maximize() end end
  hs.timer.doAfter(0.8, function()
    selectRegion(function() end, false, true)                        -- startWin=true
    local p = _readPt()
    hs.timer.doAfter(0.4, function() hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.leftMouseDown, p):post() end)
    hs.timer.doAfter(3.0, function() hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.leftMouseUp, p):post() end)
  end)
end)
hs.urlevent.bind("shotclick", function()                            -- 测试用:⌥A 取景→在指定点单击元素→截图
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus(); w:maximize() end end
  hs.timer.doAfter(0.9, function()
    doScreenshot()
    local p = _readPt()
    local ME, TY = hs.eventtap.event.newMouseEvent, hs.eventtap.event.types
    hs.timer.doAfter(0.4, function() ME(TY.leftMouseDown, p):post() end)
    hs.timer.doAfter(0.5, function() ME(TY.leftMouseUp, p):post() end)
  end)
end)
hs.urlevent.bind("selregionshow", function()                        -- 测试用:打开框选器并在指定点显示高亮(mouseDown触发，不松开)
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus(); w:maximize() end end
  hs.timer.doAfter(0.8, function()
    selectRegion(function() end, false)
    local p = _readPt()
    hs.timer.doAfter(0.4, function() hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.leftMouseDown, p):post() end)
    hs.timer.doAfter(3.0, function() hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.leftMouseUp, p):post() end)  -- 自动收尾关闭
  end)
end)
hs.urlevent.bind("detectat", function()                             -- 测试用:打印指定点的检测结果 vs 原始AXFrame
  local p = _readPt()
  local sf = (hs.mouse.getCurrentScreen() or hs.screen.mainScreen()):fullFrame()
  local r = detectUnder(p.x, p.y, false, sf)
  local ok, el = pcall(hs.axuielement.systemElementAtPosition, p.x, p.y)
  local role = ok and el and el:attributeValue("AXRole")
  local af = ok and el and el:attributeValue("AXFrame")
  local f = io.open("/tmp/detect_at.txt", "w")
  f:write(string.format("点=(%d,%d) 屏sf=%d,%d,%d,%d\n", p.x, p.y, sf.x, sf.y, sf.w, sf.h))
  f:write("AXRole=" .. tostring(role) .. "\n")
  f:write("原始AXFrame(全局)=" .. (af and string.format("%.0f,%.0f,%.0f,%.0f", af.x, af.y, af.w, af.h) or "nil") .. "\n")
  f:write("detectUnder(相对屏,裁剪后)=" .. (r and string.format("%d,%d,%d,%d", r.x, r.y, r.w, r.h) or "nil") .. "\n")
  f:close()
end)
hs.urlevent.bind("detecttest", function() _detectRun("click") end)
hs.urlevent.bind("detectdragtest", function() _detectRun("drag") end)
hs.urlevent.bind("detectunit", function()                           -- 直接测 detectUnder(绕开事件合成)
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus(); w:maximize() end end
  hs.timer.doAfter(0.9, function()
    local sf = (hs.mouse.getCurrentScreen() or hs.screen.mainScreen()):fullFrame()
    local el = detectUnder(864, 546, false, sf)                     -- 元素级
    local wn = detectUnder(864, 546, true, sf)                      -- 窗口级
    local f = io.open("/tmp/detect_test.txt", "w")
    f:write("元素=" .. (el and string.format("%d,%d,%d,%d", el.x, el.y, el.w, el.h) or "nil") .. "\n")
    f:write("窗口=" .. (wn and string.format("%d,%d,%d,%d", wn.x, wn.y, wn.w, wn.h) or "nil") .. "\n")
    f:close()
  end)
end)
hs.urlevent.bind("axprobe", function()   -- 可行性探测：能否读到真实滚动位置
  local tf = io.open("/tmp/ax_target.txt"); local target = (tf and tf:read("*l")) or "Google Chrome"; if tf then tf:close() end
  local f = io.open("/tmp/ax_probe.txt", "w")
  local app = hs.application.find(target)
  f:write("target=" .. target .. "  app=" .. (app and app:name() or "nil") .. "\n")
  if not app then f:write("找不到该App\n"); f:close(); return end
  app:activate()
  local axApp = hs.axuielement.applicationElement(app)
  local win = axApp and axApp:attributeValue("AXFocusedWindow")
  if not win then f:write("无焦点窗口\n"); f:close(); return end
  local found = {}
  local function walk(el, depth)
    if not el or depth > 14 or #found >= 1 then return end
    local ok, role = pcall(function() return el:attributeValue("AXRole") end)
    if ok and role == "AXScrollArea" then found[#found + 1] = el; return end
    local kids = el:attributeValue("AXChildren") or {}
    for _, k in ipairs(kids) do walk(k, depth + 1) end
  end
  walk(win, 0)
  f:write("找到 ScrollArea 数=" .. #found .. "\n")
  if #found >= 1 then
    local sa = found[1]
    local vsb = sa:attributeValue("AXVerticalScrollBar")
    local v1 = vsb and vsb:attributeValue("AXValue")
    f:write("竖滚动条=" .. tostring(vsb) .. "  值1=" .. tostring(v1) .. "\n")
    local w = app:focusedWindow() or app:mainWindow()
    if w then local fr = w:frame(); hs.mouse.absolutePosition({ x = fr.x + fr.w / 2, y = fr.y + fr.h / 2 }) end
    hs.eventtap.scrollWheel({ 0, -300 }, {}, "pixel")
    hs.timer.doAfter(0.5, function()
      local v2 = vsb and vsb:attributeValue("AXValue")
      local g = io.open("/tmp/ax_probe.txt", "a")
      g:write("值2(滚动后)=" .. tostring(v2) .. "\n")
      g:write(v1 ~= v2 and "✅ 滚动位置可读且会变化 → 方案②可行\n" or "❌ 读不到/不变 → 方案②对此App不可行\n")
      g:close()
    end)
  else
    f:write("❌ 没找到可读的滚动区域\n")
  end
  f:close()
end)
hs.urlevent.bind("captest", function()
  local f = io.open("/tmp/hs_diag.txt", "w")
  local win = hs.window.focusedWindow()
  f:write("focusedWindow=" .. tostring(win) .. "\n")
  if win then local fr = win:frame(); f:write(string.format("appname=%s frame=%d,%d,%d,%d\n",
      (win:application() and win:application():name()) or "?", fr.x, fr.y, fr.w, fr.h)) end
  local s = hs.screen.mainScreen():fullFrame()
  f:write(string.format("mainScreen=%d,%d,%d,%d screens=%d\n", s.x, s.y, s.w, s.h, #hs.screen.allScreens()))
  f:close()
  hs.task.new("/usr/sbin/screencapture", function(c, o, e)
    local g = io.open("/tmp/hs_diag.txt", "a"); g:write("FULLcap exit=" .. tostring(c) .. " err=" .. tostring(e) .. "\n"); g:close()
  end, { "-x", "-t", "tiff", "/tmp/hs_captest.tiff" }):start()
  hs.task.new("/usr/sbin/screencapture", function(c, o, e)
    local g = io.open("/tmp/hs_diag.txt", "a"); g:write("REGIONcap exit=" .. tostring(c) .. " err=" .. tostring(e) .. "\n"); g:close()
  end, { "-x", "-t", "tiff", "-R100,100,500,400", "/tmp/hs_captest_r.tiff" }):start()
end)
end

hs.alert.show("本地 AI 工具集 已加载 ✅")
