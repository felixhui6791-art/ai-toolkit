-- 嗷嗷小盒：Hammerspoon 入口
-- 在 ~/.hammerspoon/init.lua 里用一行加载它：
--   dofile(os.getenv("HOME") .. "/Hui/ai-toolkit/hammerspoon/init.lua")

local PROJ   = os.getenv("HOME") .. "/Hui/ai-toolkit"
local FFMPEG = PROJ .. "/bin/ffmpeg"
local PY     = PROJ .. "/.venv/bin/python"
local DASH_URL = "http://127.0.0.1:7799"

-- 仓库只带公开的默认配置；首次运行生成 config.json，更新后补上新版新增的工具和预设（不改动用户已有设置）。
local function shellQuote(value) return "'" .. (tostring(value):gsub("'", "'\\''")) .. "'" end
local function ensureConfig()
  if not hs.fs.attributes(PROJ .. "/config.default.json") then return end
  local python = hs.fs.attributes(PY) and PY or "/usr/bin/python3"
  hs.execute(table.concat({ shellQuote(python), shellQuote(PROJ .. "/core/merge_config.py"), "--fill",
    shellQuote(PROJ .. "/config.json"), shellQuote(PROJ .. "/config.default.json") }, " "))
end
ensureConfig()

local cfg = {}
local function loadConfig()
  local ok, data = pcall(hs.json.read, PROJ .. "/config.json")
  if ok and type(data) == "table" then cfg = data; return true end
  hs.alert.show("⚠️ config.json 格式有误，继续使用上一次的设置", 4)
  return false
end
loadConfig()

------------------------------------------------------------
-- 工具函数
------------------------------------------------------------
-- 完整备份/还原剪贴板（包括图片、文件等非文字内容）。
local function saveClipboard() return hs.pasteboard.readAllData() end
local function restoreClipboard(saved)
  if saved and next(saved) then hs.pasteboard.writeAllData(saved) end
end

local function pasteAtCursor(text)
  if not text or text == "" then return end
  local saved = saveClipboard()
  hs.pasteboard.setContents(text)
  local written = hs.pasteboard.changeCount()
  hs.eventtap.keyStroke({ "cmd" }, "v")
  pasteRestoreTimer = hs.timer.doAfter(1.0, function()
    -- 用户这期间自己复制了新内容就不覆盖。
    if hs.pasteboard.changeCount() == written then restoreClipboard(saved) end
  end)
end

local function getSelectedText()
  local saved = saveClipboard()
  local before = hs.pasteboard.changeCount()
  hs.eventtap.keyStroke({ "cmd" }, "c")
  local sel
  for _ = 1, 8 do                       -- 最多等约 0.4 秒，慢的应用也能复制完
    hs.timer.usleep(50000)
    if hs.pasteboard.changeCount() ~= before then sel = hs.pasteboard.getContents(); break end
  end
  if hs.pasteboard.changeCount() ~= before then
    selRestoreTimer = hs.timer.doAfter(0.3, function() restoreClipboard(saved) end)
  end
  return sel                            -- 没复制到新内容 = 没选中文字，不再误用旧剪贴板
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
local dictation = dofile(PROJ .. "/hammerspoon/dictation.lua").new({
  project = PROJ, python = PY, ffmpeg = FFMPEG,
  config = function() return cfg end, paste = pasteAtCursor,
})
local function toggleDictation()
  dictation:toggle()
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
  local timedOut = false
  local t = hs.task.new(PY, function(code, out, err)
    if textToolTimer then textToolTimer:stop(); textToolTimer = nil end
    os.remove(tmp)
    if timedOut then return end
    hs.alert.closeAll()
    out = (out or ""):gsub("%s+$", "")
    if out ~= "" then pasteAtCursor(out)
    else hs.alert.show(label .. "失败 — 可能还没下载大模型？点菜单栏的工具集图标 → 控制面板 → 选个型号下载", 4); if err and err ~= "" then print("[" .. label .. "] " .. err) end end
  end, { PROJ .. "/core/llm.py", "--preset", preset, "--infile", tmp })
  if not t or not t:start() then
    hs.alert.closeAll(); os.remove(tmp)
    hs.alert.show(label .. "失败：找不到 Python 组件，请重新运行安装程序", 4)
    return
  end
  -- 最多等 3 分钟，避免模型卡住时提示一直挂着。
  textToolTimer = hs.timer.doAfter(180, function()
    if t:isRunning() then timedOut = true; t:terminate(); hs.alert.closeAll(); hs.alert.show(label .. "超时，请稍后重试", 3) end
  end)
end

local function liveLog(msg)
  local f = io.open("/tmp/ai_toolkit_live_translate.log", "a")
  if f then f:write(os.date("%m-%d %H:%M:%S ") .. tostring(msg) .. "\n"); f:close() end
end

local selectRegion
local doScreenshot

------------------------------------------------------------
-- 选区实时翻译：框选屏幕区域 → 周期截图 → OCR → 翻译到指定语言
------------------------------------------------------------
local liveTransTimer, liveTransWin, liveTransWinFrame, liveTransMenu, liveTransEsc, liveTransMark, liveTransOverlay, liveTransUserContent
local liveTransRegion, liveTransBusy, liveTransLastNorm, liveTransSeq = nil, false, "", 0
local liveTransLastSource, liveTransLastResult = "", ""
local liveTransLastItems = {}
local liveTransLastSegments = {}
local liveTransAutoRefresh, liveTransPanelStyle = false, "compare"
local liveTransSpeechTask, liveTransSpeechIndex, liveTransVoiceCache
local liveDictionary = { sceneId = nil }
local liveLayout = dofile(PROJ .. "/hammerspoon/translation_layout.lua")
liveLayout.delimiter = "<<<AI_TOOLKIT_SEGMENT>>>"

local function liveCleanUtf8(s)
  s = tostring(s or "")
  if not utf8 or not utf8.len then return s end
  while true do
    local ok, badPos = utf8.len(s)
    if ok then return s end
    if not badPos then return s end
    s = s:sub(1, badPos - 1) .. "�" .. s:sub(badPos + 1)
  end
end

local function htmlEscape(s)
  s = liveCleanUtf8(s)
  s = s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
  return s:gsub('"', "&quot;"):gsub("'", "&#39;")
end

local function liveTranslateSettings()
  local c = cfg.live_translate or {}
  local target = (c.target_language or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if target == "" then target = "简体中文" end
  local seconds = tonumber(c.refresh_seconds or 6) or 6
  if seconds < 2 then seconds = 2 end
  if seconds > 30 then seconds = 30 end
  return target, seconds
end

local function liveTranslateDefaultAutoRefresh()
  return ((cfg.live_translate or {}).auto_refresh == true)
end

local function liveTranslateMaxChars()
  local n = tonumber(((cfg.live_translate or {}).max_chars) or 6000) or 6000
  if n < 120 then n = 120 end
  if n > 6000 then n = 6000 end
  return n
end

local function liveTranslateMaxLines()
  local n = tonumber(((cfg.live_translate or {}).max_lines) or 120) or 120
  if n < 3 then n = 3 end
  if n > 120 then n = 120 end
  return n
end

local function liveTranslateDisplayMode()
  local mode = tostring(((cfg.live_translate or {}).display_mode) or "panel"):lower()
  if mode ~= "panel" and mode ~= "both" and mode ~= "overlay" and mode ~= "auto" then mode = "panel" end
  return mode
end

local function liveTranslateDenseThresholds()
  local c = cfg.live_translate or {}
  local chars = tonumber(c.dense_chars or 650) or 650
  local lines = tonumber(c.dense_lines or 10) or 10
  return chars, lines
end

local function liveLimitText(s)
  s = liveCleanUtf8(s)
  local maxBytes = liveTranslateMaxChars()
  if #s <= maxBytes then return s end
  local lines, total = {}, 0
  for line in (s .. "\n"):gmatch("(.-)\n") do
    local add = #line + 1
    if total + add > maxBytes then break end
    table.insert(lines, line)
    total = total + add
  end
  if #lines == 0 then return s end
  return table.concat(lines, "\n") .. "\n（后续内容过长，已省略以保证实时速度）"
end

local function liveLimitItems(items)
  local kept, total = {}, 0
  local maxBytes, maxLines = liveTranslateMaxChars(), liveTranslateMaxLines()
  for _, item in ipairs(items or {}) do
    local text = tostring(item.text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if text ~= "" then
      local add = #text + 1
      if #kept >= maxLines or (#kept > 0 and total + add > maxBytes) then break end
      item.text = text
      table.insert(kept, item)
      total = total + add
    end
  end
  return kept
end

local function liveItemsText(items)
  local lines = {}
  for _, item in ipairs(items or {}) do table.insert(lines, tostring(item.text or "")) end
  return liveCleanUtf8(table.concat(lines, "\n"))
end

local function liveEndsSentence(s)
  s = tostring(s or ""):gsub("%s+$", "")
  for _, ending in ipairs({ "。", "！", "？", "!", "?", "；", ";", "：", ":", "." }) do
    if s:sub(-#ending) == ending then return true end
  end
  return false
end

local function liveJoinOCRLine(a, b)
  a, b = tostring(a or ""), tostring(b or "")
  if a == "" then return b end
  if b == "" then return a end
  if a:sub(-1) == "-" then return a:sub(1, -2) .. b end
  return a .. " " .. b
end

local function liveSplitSentences(text)
  text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then return {} end
  local parts = {}
  local pos = 1
  while pos <= #text do
    local bestS, bestE
    local function consider(s, e)
      if s and (not bestS or s < bestS) then bestS, bestE = s, e end
    end
    for _, p in ipairs({ "。", "！", "？", "；", "!", "?", ";" }) do
      consider(text:find(p, pos, true))
    end
    local dotPos = pos
    while dotPos <= #text do
      local s, e = text:find(".", dotPos, true)
      if not s then break end
      local prev = (s > 1) and text:sub(s - 1, s - 1) or ""
      local nextc = (e < #text) and text:sub(e + 1, e + 1) or ""
      local decimal = prev:match("%d") and nextc:match("%d")
      local likelyEnd = nextc == "" or nextc:match("%s") or nextc:match("[%)%]%}\"']")
      if (not decimal) and likelyEnd then consider(s, e); break end
      dotPos = e + 1
    end
    if not bestS then break end
    local part = text:sub(pos, bestE):gsub("^%s+", ""):gsub("%s+$", "")
    if part ~= "" then table.insert(parts, part) end
    pos = bestE + 1
  end
  local tail = text:sub(pos):gsub("^%s+", ""):gsub("%s+$", "")
  if tail ~= "" then
    table.insert(parts, tail)
  end
  if #parts == 0 then table.insert(parts, text) end
  return parts
end

local function liveSegmentsFromItems(items)
  return liveLayout.segments(items, liveEndsSentence, liveJoinOCRLine, liveSplitSentences)
end

local function liveSegmentsText(segments)
  local lines = {}
  for _, seg in ipairs(segments or {}) do table.insert(lines, tostring(seg.text or "")) end
  return table.concat(lines, "\n" .. liveLayout.delimiter .. "\n")
end

local function liveSegmentsJSON(segments)
  local rows = {}
  for i, seg in ipairs(segments or {}) do
    table.insert(rows, { id = i, text = tostring(seg.text or "") })
  end
  return hs.json.encode({ segments = rows })
end

local function liveTranslationSchema(count)
  return {
    type = "object",
    properties = {
      translations = {
        type = "array",
        minItems = count,
        maxItems = count,
        items = { type = "string" },
      },
    },
    required = { "translations" },
    additionalProperties = false,
  }
end

local function liveSplitSegmentTranslations(text, expected)
  text = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  text = text:gsub("^```[%w_%-]*%s*", ""):gsub("%s*```$", "")
  local out = {}
  local okJson, decoded = pcall(hs.json.decode, text)
  if okJson and type(decoded) == "table" and type(decoded.translations) == "table" then
    for _, value in ipairs(decoded.translations) do
      if type(value) == "table" then value = value.text or value.translation or "" end
      table.insert(out, tostring(value or ""))
    end
  elseif text:find(liveLayout.delimiter, 1, true) then
    local start = 1
    while true do
      local s, e = text:find(liveLayout.delimiter, start, true)
      if not s then
        table.insert(out, (text:sub(start):gsub("^%s+", ""):gsub("%s+$", "")))
        break
      end
      table.insert(out, (text:sub(start, s - 1):gsub("^%s+", ""):gsub("%s+$", "")))
      start = e + 1
    end
  elseif (expected or 0) <= 1 then
    out = { text }
  else
    for part in text:gmatch("[^\n]+") do
      part = part:gsub("^%s+", ""):gsub("%s+$", "")
      if part ~= "" then table.insert(out, part) end
    end
  end
  while #out < (expected or 0) do table.insert(out, "") end
  return out
end

local function liveIsDenseText(items, source)
  local denseChars, denseLines = liveTranslateDenseThresholds()
  return #(items or {}) >= denseLines or #tostring(source or "") >= denseChars
end

local function liveTextLines(s)
  s = tostring(s or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local lines = {}
  if s == "" then return lines end
  for line in (s .. "\n"):gmatch("(.-)\n") do table.insert(lines, line) end
  return lines
end

function liveDictionary.scenes()
  local dictionary = cfg.speech_dictionary or {}
  local scenes = {}
  for _, scene in ipairs(dictionary.scenes or {}) do
    if type(scene) == "table" and tostring(scene.id or "") ~= "" then
      table.insert(scenes, scene)
    end
  end
  return scenes
end

function liveDictionary.menuItems()
  local scenes = liveDictionary.scenes()
  local items = {}
  for _, scene in ipairs(scenes) do
    local id = tostring(scene.id or "")
    local name = tostring(scene.name or "未命名场景") .. ((scene.enabled == false) and "（停用）" or "")
    table.insert(items, string.format(
      [[<button type="button" class="dictionary-menu-item" role="menuitem" data-scene="%s" onclick="aiToolkitChooseDictionary(this)">%s</button>]],
      htmlEscape(id), htmlEscape(name)))
  end
  return table.concat(items)
end

function liveDictionary.clientScript()
  return [[
<script>
var aiToolkitPinnedSegment=0;
function aiToolkitLocateSegment(index,pin){
  if(pin) aiToolkitPinnedSegment=aiToolkitPinnedSegment===index?0:index;
  var active=pin?aiToolkitPinnedSegment:index;
  document.querySelectorAll('.seg[data-segment]').forEach(function(row){
    var selected=Number(row.dataset.segment)===active;
    row.classList.toggle('located',selected);
    row.querySelector('.segment-locate').setAttribute('aria-pressed',String(Number(row.dataset.segment)===aiToolkitPinnedSegment));
  });
  webkit.messageHandlers.aiToolkitTranslate.postMessage({action:'locate',segment:active,revision:Number(document.body.dataset.revision)});
}
document.addEventListener('click',function(event){
  var row=event.target.closest('.seg[data-segment]');
  if(!row||event.target.closest('.source-actions')) return;
  var selection=window.getSelection();
  if(selection&&!selection.isCollapsed&&!event.target.closest('.segment-locate')) return;
  aiToolkitLocateSegment(Number(row.dataset.segment),true);
});
function aiToolkitDictionaryTerm(button){
  var row=button.closest('.source-row');
  var source=row&&row.querySelector('.source-text');
  if(!source) return '';
  var term=source.textContent.trim();
  var selection=window.getSelection();
  if(selection&&selection.rangeCount&&selection.anchorNode&&selection.focusNode&&
     source.contains(selection.anchorNode)&&source.contains(selection.focusNode)){
    var selected=selection.toString().trim();
    if(selected) term=selected;
  }
  return term.replace(/^\s+|\s+$/g,'');
}
function aiToolkitCloseDictionaryMenus(except){
  document.querySelectorAll('.dictionary-picker.open').forEach(function(picker){
    if(picker===except) return;
    picker.classList.remove('open');
    var trigger=picker.querySelector('.source-dictionary');
    var menu=picker.querySelector('.dictionary-menu');
    if(trigger) trigger.setAttribute('aria-expanded','false');
    if(menu) menu.hidden=true;
  });
}
function aiToolkitOpenDictionaryMenu(button,segment){
  var term=aiToolkitDictionaryTerm(button);
  var status=document.querySelector('.status');
  var wordCount=term ? term.split(/\s+/).length : 0;
  if(!term||term.length>80||wordCount>8||/[。！？!?；;\n]/.test(term)){
    if(status) status.textContent='句子较长时，请先在原文中选中要加入的单词';
    return;
  }
  var picker=button.closest('.dictionary-picker');
  var menu=picker&&picker.querySelector('.dictionary-menu');
  if(!picker||!menu||!menu.children.length){ if(status) status.textContent='请先在语音词典里创建分类'; return; }
  var opening=!picker.classList.contains('open');
  aiToolkitCloseDictionaryMenus(picker);
  picker.dataset.term=term;
  picker.dataset.segment=String(segment);
  picker.classList.toggle('open',opening);
  menu.hidden=!opening;
  button.setAttribute('aria-expanded',opening?'true':'false');
  if(opening){
    menu.classList.remove('above');
    if(menu.getBoundingClientRect().bottom>window.innerHeight-8) menu.classList.add('above');
  }
}
function aiToolkitChooseDictionary(item){
  var picker=item.closest('.dictionary-picker');
  var button=picker&&picker.querySelector('.source-dictionary');
  var menu=picker&&picker.querySelector('.dictionary-menu');
  if(!picker||!button) return;
  var term=picker.dataset.term||'';
  var segment=Number(picker.dataset.segment||0);
  picker.classList.remove('open');
  if(menu) menu.hidden=true;
  button.setAttribute('aria-expanded','false');
  button.disabled=true;
  button.textContent='…';
  webkit.messageHandlers.aiToolkitTranslate.postMessage({
    action:'dictionaryAdd',segment:segment,term:term,scene_id:item.dataset.scene
  });
}
function aiToolkitDictionaryResult(segment,ok,message){
  var button=document.querySelector('.source-dictionary[data-segment="'+segment+'"]');
  var status=document.querySelector('.status');
  if(button){
    button.disabled=false;
    button.textContent=ok?'✓':'＋';
    button.classList.toggle('saved',ok);
    button.title=message;
    button.setAttribute('aria-label',message);
  }
  if(status) status.textContent=message;
}
document.addEventListener('click',function(event){
  if(!event.target.closest('.dictionary-picker')) aiToolkitCloseDictionaryMenus(null);
});
document.addEventListener('keydown',function(event){
  if(event.key==='Escape') aiToolkitCloseDictionaryMenus(null);
});
</script>]]
end

local function liveSourceSpeakButton(index, enabled)
  if not enabled then return "" end
  local active = liveTransSpeechTask ~= nil and liveTransSpeechIndex == index
  local icon = active and "&#9632;" or "&#128266;"
  local hint = active and "停止朗读" or "朗读英文原文"
  return string.format(
    [[<button class="source-speak%s" type="button" data-segment="%d" onclick="webkit.messageHandlers.aiToolkitTranslate.postMessage({action:'speak',segment:%d})" title="%s" aria-label="%s" aria-pressed="%s">%s</button>]],
    active and " active" or "", index, index, hint, hint, active and "true" or "false", icon)
end

function liveDictionary.button(index, enabled)
  if not enabled then return "" end
  local menuItems = liveDictionary.menuItems()
  local disabled = menuItems == "" and " disabled" or ""
  return string.format([[<div class="dictionary-picker"><button class="source-dictionary" type="button" data-segment="%d" onclick="aiToolkitOpenDictionaryMenu(this,%d)" title="选择词典并加入" aria-label="选择词典并加入" aria-haspopup="menu" aria-expanded="false"%s>&#43;</button><div class="dictionary-menu" role="menu" hidden>%s</div></div>]],
    index, index, disabled, menuItems)
end

function liveDictionary.actions(index, enabled)
  if not enabled then return "" end
  return [[<div class="source-actions">]] .. liveSourceSpeakButton(index, true) .. liveDictionary.button(index, true) .. [[</div>]]
end

local function liveCompareRows(source, result)
  local src, dst = liveTextLines(source), liveTextLines(result)
  local n = math.max(#src, #dst)
  if n == 0 then
    return [[<div class="empty-state">等待识别内容…</div>]]
  end
  local rows = {}
  for i = 1, n do
    local s = src[i] or ""
    local t = dst[i] or ""
    local pending = (t == "") and " pending" or ""
    table.insert(rows, string.format(
      [[<section class="pair"><div class="cell src"><div class="source-row"><span class="source-text">%s</span>%s</div></div><div class="cell dst%s">%s</div></section>]],
      htmlEscape(s ~= "" and s or " "), liveDictionary.actions(i, s ~= ""), pending,
      htmlEscape(t ~= "" and t or "等待翻译…")))
  end
  return table.concat(rows, "\n")
end

local function liveSegmentRows(segments, result)
  local translations = liveSplitSegmentTranslations(result, #(segments or {}))
  if #(segments or {}) == 0 then
    return [[<div class="empty-state">等待识别内容…</div>]]
  end
  local rows = {}
  for i, seg in ipairs(segments or {}) do
    local src = tostring(seg.text or "")
    local dst = tostring(translations[i] or "")
    local pending = (dst == "") and " pending" or ""
    table.insert(rows, string.format(
      [[<section class="seg" data-segment="%d" onmouseenter="aiToolkitLocateSegment(%d,false)" onmouseleave="aiToolkitLocateSegment(aiToolkitPinnedSegment,false)"><button type="button" class="segment-locate" title="定位原文 %d" aria-label="定位原文 %d" aria-pressed="false">%02d</button><div class="seg-content"><div class="source-row"><div class="seg-src"><span class="segment-label" aria-hidden="true">原文</span><span class="source-text">%s</span></div>%s</div><div class="seg-dst%s"><span class="segment-label" aria-hidden="true">译文</span>%s</div></div></section>]],
      i, i, i, i, i, htmlEscape(src), liveDictionary.actions(i, src ~= ""), pending,
      htmlEscape(dst ~= "" and dst or "等待翻译…")))
  end
  return table.concat(rows, "\n")
end

local function liveTranslateHeaderHTML(title, target)
  return string.format(
    [[<header><div class="title">%s</div><div class="target">→ %s</div></header>]],
    htmlEscape(title), htmlEscape(target))
end

local function liveTranslateHTML(status, source, result)
  local target = liveTranslateSettings()
  if liveTransPanelStyle == "segments" then
    local rows = liveSegmentRows(liveTransLastSegments, result)
    return [[
<!doctype html><html><head><meta charset="utf-8">
<style>
  *{box-sizing:border-box} body{margin:0;font-family:-apple-system,"PingFang SC","Helvetica Neue",sans-serif;background:#f7f8fa;color:#1d1d1f}
  header{height:44px;display:flex;align-items:center;justify-content:space-between;gap:10px;padding:0 14px;background:#fff;border-bottom:1px solid #e5e7eb}
  .title{font-size:14px;font-weight:700;white-space:nowrap}.target{font-size:12px;color:#667085;white-space:nowrap}.status{font-size:12px;color:#667085;padding:9px 14px;background:#fff;border-bottom:1px solid #eef0f3}
  main{padding:0 14px 14px;background:#fff}.seg{display:grid;grid-template-columns:30px minmax(0,1fr);gap:10px;padding:14px 0;border-bottom:1px solid #d0d5dd}.seg:last-child{border-bottom:0}.seg.located{background:#fff8ed;box-shadow:inset 3px 0 #df6414}.segment-locate{width:30px;height:28px;padding:0;border:0;border-radius:4px;background:transparent;color:#667085;font:600 12px -apple-system,sans-serif;cursor:pointer;font-variant-numeric:tabular-nums}.segment-locate:hover,.segment-locate:focus-visible,.segment-locate[aria-pressed=true]{background:#ffead5;color:#a3440b}.seg-content{min-width:0;display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:16px}.segment-label{display:block;font-size:10px;font-weight:600;color:#7b8491;line-height:1.3;margin-bottom:6px;user-select:none}.seg-dst .segment-label{color:#33705a}.seg-dst{border-left:1px solid #e4e7ec;padding-left:16px}.source-row{min-width:0}@media(max-width:600px){.seg-content{grid-template-columns:minmax(0,1fr);gap:10px}.seg-dst{border-left:0;padding-left:0}}
  .source-row{display:flex;align-items:flex-start;gap:8px}.seg-src{flex:1;min-width:0;font-size:13px;line-height:1.5;color:#667085;white-space:pre-wrap;word-break:break-word;user-select:text}
  .seg-dst{font-size:15px;line-height:1.58;color:#101828;white-space:pre-wrap;word-break:break-word}.pending{color:#98a2b3}
  .source-actions{flex:0 0 auto;display:flex;gap:2px}.source-speak,.source-dictionary{display:flex;align-items:center;justify-content:center;width:26px;height:26px;border:0;border-radius:6px;background:transparent;color:#475467;font:inherit;font-size:13px;cursor:pointer}.source-speak:hover,.source-dictionary:hover{background:#f2f4f7;color:#175cd3}.source-speak.active,.source-dictionary.saved{background:#eff8ff;color:#175cd3}.source-speak:disabled,.source-dictionary:disabled{opacity:.6;cursor:default}.dictionary-picker{position:relative}.dictionary-menu[hidden]{display:none}.dictionary-menu{position:absolute;z-index:30;top:30px;right:0;min-width:150px;padding:4px;background:#fff;border:1px solid #d0d5dd;border-radius:7px;box-shadow:0 8px 24px rgba(16,24,40,.16)}.dictionary-menu.above{top:auto;bottom:30px}.dictionary-menu-item{display:block;width:100%;border:0;border-radius:5px;background:transparent;color:#344054;padding:8px 9px;text-align:left;font:12px -apple-system,"PingFang SC",sans-serif;white-space:nowrap;cursor:pointer}.dictionary-menu-item:hover,.dictionary-menu-item:focus{outline:0;background:#eff8ff;color:#175cd3}
  .empty-state{margin:8px 2px;padding:18px;color:#98a2b3;text-align:center}
</style></head><body data-revision="]] .. tostring(liveTransSeq) .. [[">
]] .. liveTranslateHeaderHTML("框选翻译", target) .. [[
<div class="status">]] .. htmlEscape(status or "") .. [[</div>
<main>]] .. rows .. [[</main>]] .. liveDictionary.clientScript() .. [[</body></html>]]
  end
  if liveTransPanelStyle == "reader" then
    return [[
<!doctype html><html><head><meta charset="utf-8">
<style>
  *{box-sizing:border-box} body{margin:0;font-family:-apple-system,"PingFang SC","Helvetica Neue",sans-serif;background:#f7f8fa;color:#1d1d1f}
  header{height:44px;display:flex;align-items:center;justify-content:space-between;gap:10px;padding:0 14px;background:#fff;border-bottom:1px solid #e5e7eb}
  .title{font-size:14px;font-weight:700;white-space:nowrap}.target{font-size:12px;color:#667085;white-space:nowrap}.status{font-size:12px;color:#667085;padding:10px 14px 0}
  main{padding:10px 14px 14px}.block{background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:12px;margin-bottom:10px}
  .label{font-size:11px;color:#667085;font-weight:700;margin-bottom:7px}.source-row{display:flex;align-items:flex-start;gap:8px}.text{flex:1;min-width:0;font-size:14px;line-height:1.62;white-space:pre-wrap;word-break:break-word;user-select:text}
  .translation{border-color:#b9dcff;background:#fbfdff}.translation .text{font-size:15px;color:#101828}.empty{color:#98a2b3}
  .source-actions{flex:0 0 auto;display:flex;gap:2px}.source-speak,.source-dictionary{display:flex;align-items:center;justify-content:center;width:26px;height:26px;border:0;border-radius:6px;background:transparent;color:#475467;font:inherit;font-size:13px;cursor:pointer}.source-speak:hover,.source-speak.active,.source-dictionary:hover,.source-dictionary.saved{background:#eff8ff;color:#175cd3}.source-speak:disabled,.source-dictionary:disabled{opacity:.6;cursor:default}.dictionary-picker{position:relative}.dictionary-menu[hidden]{display:none}.dictionary-menu{position:absolute;z-index:30;top:30px;right:0;min-width:150px;padding:4px;background:#fff;border:1px solid #d0d5dd;border-radius:7px;box-shadow:0 8px 24px rgba(16,24,40,.16)}.dictionary-menu.above{top:auto;bottom:30px}.dictionary-menu-item{display:block;width:100%;border:0;border-radius:5px;background:transparent;color:#344054;padding:8px 9px;text-align:left;font:12px -apple-system,"PingFang SC",sans-serif;white-space:nowrap;cursor:pointer}.dictionary-menu-item:hover,.dictionary-menu-item:focus{outline:0;background:#eff8ff;color:#175cd3}
</style></head><body>
]] .. liveTranslateHeaderHTML("框选阅读翻译", target) .. [[
<div class="status">]] .. htmlEscape(status or "") .. [[</div>
<main>
  <section class="block translation"><div class="label">译文</div><div class="text ]] .. ((result and result ~= "") and "" or "empty") .. [[">]] .. htmlEscape((result and result ~= "") and result or "等待翻译…") .. [[</div></section>
  <section class="block"><div class="label">原文</div><div class="source-row"><div class="text source-text">]] .. htmlEscape((source and source ~= "") and source or "暂无") .. [[</div>]] .. liveDictionary.actions(0, source and source ~= "") .. [[</div></section>
</main>]] .. liveDictionary.clientScript() .. [[</body></html>]]
  end
  local rows = liveCompareRows(source, result)
  return [[
<!doctype html><html><head><meta charset="utf-8">
<style>
  *{box-sizing:border-box} body{margin:0;font-family:-apple-system,"PingFang SC","Helvetica Neue",sans-serif;background:#f7f8fa;color:#1d1d1f}
  header{height:44px;display:flex;align-items:center;justify-content:space-between;gap:10px;padding:0 14px;background:#fff;border-bottom:1px solid #e5e7eb}
  .title{font-size:14px;font-weight:700;white-space:nowrap}.target{font-size:12px;color:#667085;white-space:nowrap}.status{font-size:12px;color:#667085;padding:10px 14px 0}
  main{padding:10px 12px 14px}.legend{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:8px;padding:0 8px 6px;color:#667085;font-size:11px;font-weight:600}
  .pair{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:8px;align-items:stretch;margin-bottom:8px}
  .cell{background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:9px 10px;font-size:13px;line-height:1.45;white-space:pre-wrap;word-break:break-word;min-height:38px}
  .source-row{display:flex;align-items:flex-start;gap:8px}.source-row span{flex:1;min-width:0;user-select:text}.source-actions{flex:0 0 auto;display:flex;gap:2px}.source-speak,.source-dictionary{display:flex;align-items:center;justify-content:center;width:26px;height:26px;border:0;border-radius:6px;background:transparent;color:#475467;font:inherit;font-size:13px;cursor:pointer}.source-speak:hover,.source-speak.active,.source-dictionary:hover,.source-dictionary.saved{background:#eff8ff;color:#175cd3}.source-speak:disabled,.source-dictionary:disabled{opacity:.6;cursor:default}.dictionary-picker{position:relative}.dictionary-menu[hidden]{display:none}.dictionary-menu{position:absolute;z-index:30;top:30px;right:0;min-width:150px;padding:4px;background:#fff;border:1px solid #d0d5dd;border-radius:7px;box-shadow:0 8px 24px rgba(16,24,40,.16)}.dictionary-menu.above{top:auto;bottom:30px}.dictionary-menu-item{display:block;width:100%;border:0;border-radius:5px;background:transparent;color:#344054;padding:8px 9px;text-align:left;font:12px -apple-system,"PingFang SC",sans-serif;white-space:nowrap;cursor:pointer}.dictionary-menu-item:hover,.dictionary-menu-item:focus{outline:0;background:#eff8ff;color:#175cd3}
  .src{color:#344054}.dst{color:#101828;font-size:14px;border-color:#d0e6ff;background:#fbfdff}.pending{color:#98a2b3}
  .empty-state{margin:8px 2px;background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:18px;color:#98a2b3;text-align:center}
  @media (max-width:560px){.legend{display:none}.pair{grid-template-columns:minmax(0,1fr)}.cell{font-size:13px}.src:before{content:"原文";display:block;color:#667085;font-size:11px;font-weight:600;margin-bottom:4px}.dst:before{content:"译文";display:block;color:#667085;font-size:11px;font-weight:600;margin-bottom:4px}}
</style></head><body>
]] .. liveTranslateHeaderHTML("框选翻译", target) .. [[
<div class="status">]] .. htmlEscape(status or "") .. [[</div>
<main>
  <div class="legend"><span>原文</span><span>译文</span></div>
  ]] .. rows .. [[
</main>]] .. liveDictionary.clientScript() .. [[</body></html>]]
end

local function liveTranslateUpdate(status, source, result)
  liveLayout.clearHighlight()
  if liveTransWin then
    local ok, html = pcall(liveTranslateHTML, status, source, result)
    if not ok then
      liveLog("panel render failed: " .. tostring(html))
      return
    end
    local okSet, err = pcall(function() liveTransWin:html(html) end)
    if not okSet then liveLog("panel html failed: " .. tostring(err)) end
  end
end

local function liveTranslateSourceSpeechText(segmentIndex)
  segmentIndex = tonumber(segmentIndex)
  if segmentIndex and segmentIndex > 0 then
    local segment = liveTransLastSegments[segmentIndex]
    if segment then
      return tostring(segment.text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    end
    local lines = liveTextLines(liveTransLastSource)
    return tostring(lines[segmentIndex] or ""):gsub("^%s+", ""):gsub("%s+$", "")
  end
  local parts = {}
  for _, segment in ipairs(liveTransLastSegments) do
    local text = tostring(segment.text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if text ~= "" then table.insert(parts, text) end
  end
  return table.concat(parts, "\n")
end

function liveDictionary.panelResult(segmentIndex, ok, message)
  if not liveTransWin then return end
  segmentIndex = tonumber(segmentIndex) or 0
  message = liveCleanUtf8(tostring(message or ""))
  local payload = hs.json.encode({ segment = segmentIndex, ok = ok == true, message = message })
  local script = "(function(result){if(window.aiToolkitDictionaryResult){window.aiToolkitDictionaryResult(result.segment,result.ok,result.message)}})(" .. payload .. ")"
  pcall(function() liveTransWin:evaluateJavaScript(script) end)
end

function liveDictionary.addTerm(segmentIndex, term, sceneId)
  segmentIndex = tonumber(segmentIndex) or 0
  term = tostring(term or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if term == "" then term = liveTranslateSourceSpeechText(segmentIndex) end
  sceneId = tostring(sceneId or "")
  if term == "" or #term > 320 then
    liveDictionary.panelResult(segmentIndex, false, "请先在原文中选中一个单词")
    return
  end
  liveLog("dictionary add term=" .. term .. " scene=" .. tostring(sceneId))
  hs.http.asyncPost(DASH_URL .. "/api/dictionary/add", hs.json.encode({
    term = term,
    scene_id = sceneId,
  }), { ["Content-Type"] = "application/json", ["X-AIToolkit"] = "1" }, function(code, body)
    local callbackOk, callbackError = pcall(function()
      local okJson, data = pcall(hs.json.decode, body or "")
      if code >= 200 and code < 300 and okJson and type(data) == "table" then
        local sceneName = tostring(data.scene_name or "词典")
        local savedTerm = tostring(data.term or term)
        local prefix = data.created and "已加入" or (data.changed and "已更新" or "词典已有")
        local resultMessage = prefix .. "“" .. savedTerm .. "” → " .. sceneName
        liveDictionary.panelResult(segmentIndex, true, resultMessage)
        liveLog("dictionary add ok term=" .. savedTerm .. " scene=" .. sceneName)
      else
        local errorMessage = (okJson and type(data) == "table" and data.error) or "加入词典失败，请稍后重试"
        liveDictionary.panelResult(segmentIndex, false, tostring(errorMessage))
        liveLog("dictionary add failed code=" .. tostring(code) .. " body=" .. tostring(body or ""))
      end
    end)
    if not callbackOk then liveLog("dictionary callback error=" .. tostring(callbackError)) end
  end)
end

local function liveTranslateInstalledVoices()
  if liveTransVoiceCache then return liveTransVoiceCache end
  liveTransVoiceCache = {}
  local output = hs.execute("/usr/bin/say -v '?' 2>/dev/null") or ""
  for line in output:gmatch("[^\r\n]+") do
    local name = line:match("^(.-)%s%s+[%a][%a]_[%a][%a]%s+")
    if name then
      name = name:gsub("%s+$", "")
      liveTransVoiceCache[name] = true
    end
  end
  return liveTransVoiceCache
end

local function liveTranslateSourceVoice(text)
  local latin, han, kana, hangul = 0, 0, 0, 0
  if utf8 and utf8.codes then
    for _, code in utf8.codes(tostring(text or "")) do
      if (code >= 65 and code <= 90) or (code >= 97 and code <= 122) then latin = latin + 1
      elseif code >= 0x3040 and code <= 0x30ff then kana = kana + 1
      elseif code >= 0xac00 and code <= 0xd7af then hangul = hangul + 1
      elseif code >= 0x4e00 and code <= 0x9fff then han = han + 1 end
    end
  else
    latin = #(tostring(text or ""):gsub("[^%a]", ""))
  end
  local candidates
  if hangul > latin and hangul >= han then
    candidates = { "Eddy (韩语（韩国）)", "Yuna" }
  elseif kana > 0 and kana + han > latin then
    candidates = { "Eddy (日语（日本）)", "Kyoko" }
  elseif han > latin then
    candidates = { "Eddy (中文（中国大陆）)", "Tingting" }
  else
    candidates = { "Eddy (英语（美国）)", "Samantha", "Daniel" }
  end
  local installed = liveTranslateInstalledVoices()
  for _, voice in ipairs(candidates) do
    if installed[voice] then return voice end
  end
  return nil
end

local function liveTranslateUpdateSpeechButtons()
  if not liveTransWin then return end
  local activeIndex = liveTransSpeechTask and liveTransSpeechIndex or -1
  local script = string.format([[
    document.querySelectorAll('.source-speak').forEach(function(button) {
      var active = Number(button.dataset.segment) === %d;
      button.classList.toggle('active', active);
      button.innerHTML = active ? '&#9632;' : '&#128266;';
      button.title = active ? '停止朗读' : '朗读英文原文';
      button.setAttribute('aria-label', button.title);
      button.setAttribute('aria-pressed', active ? 'true' : 'false');
    });
  ]], activeIndex)
  pcall(function() liveTransWin:evaluateJavaScript(script) end)
end

local function stopLiveTranslateSpeech(showAlert)
  local task = liveTransSpeechTask
  if not task then return false end
  liveTransSpeechTask = nil
  liveTransSpeechIndex = nil
  task:terminate()
  liveLog("speak stop")
  liveTranslateUpdateSpeechButtons()
  if showAlert then hs.alert.show("已停止朗读", 0.8) end
  return true
end

local function toggleLiveTranslateSpeech(segmentIndex)
  segmentIndex = tonumber(segmentIndex)
  if not segmentIndex then
    hs.alert.show("请点英文原文旁的扬声器", 1.2)
    liveLog("speak skipped: no source segment")
    return
  end
  if liveTransSpeechTask then
    local sameSegment = liveTransSpeechIndex == segmentIndex
    stopLiveTranslateSpeech(false)
    if sameSegment then return end
  end
  local speechText = liveTranslateSourceSpeechText(segmentIndex)
  if speechText == "" then
    hs.alert.show("没有可朗读的英文原文", 1.2)
    liveLog("speak skipped: empty source segment=" .. tostring(segmentIndex))
    return
  end
  local voice = liveTranslateSourceVoice(speechText)
  local rate = tonumber(((cfg.live_translate or {}).speech_rate) or 170) or 170
  rate = math.floor(math.max(80, math.min(320, rate)))
  local args = { "-r", tostring(rate) }
  if voice then table.insert(args, "-v"); table.insert(args, voice) end
  table.insert(args, speechText)
  local task
  task = hs.task.new("/usr/bin/say", function(code, _, err)
    liveLog("speak done code=" .. tostring(code) .. ((err and err ~= "") and (" err=" .. err) or ""))
    if liveTransSpeechTask == task then
      liveTransSpeechTask = nil
      liveTransSpeechIndex = nil
      liveTranslateUpdateSpeechButtons()
    end
  end, args)
  liveTransSpeechTask = task
  liveTransSpeechIndex = segmentIndex
  if not task or not task:start() then
    liveTransSpeechTask = nil
    liveTransSpeechIndex = nil
    liveLog("speak failed to start")
    hs.alert.show("朗读启动失败", 1.2)
    return
  end
  liveLog("speak start source segment=" .. tostring(segmentIndex) .. " chars=" .. tostring(#speechText) .. " voice=" .. tostring(voice or "system") .. " rate=" .. tostring(rate))
  liveTranslateUpdateSpeechButtons()
end

local function liveSubtitleTextWidth(text, fontSize)
  local ascii, wide = 0, 0
  text = tostring(text or "")
  if utf8 and utf8.codes then
    for _, c in utf8.codes(text) do
      if c < 128 then ascii = ascii + 1 else wide = wide + 1 end
    end
  else
    ascii = #text
  end
  return math.max(64, math.min(360, ascii * fontSize * 0.56 + wide * fontSize + 28))
end

local function drawLiveTranslateOverlay(items, translated, status)
  if liveTransOverlay then liveTransOverlay:delete(); liveTransOverlay = nil end
  if not liveTransRegion then return end
  local r = liveTransRegion
  liveTransOverlay = hs.canvas.new({ x = r.x, y = r.y, w = r.w, h = r.h })
  liveTransOverlay:level(hs.canvas.windowLevels.overlay + 1)
  pcall(function() liveTransOverlay:behavior({ "canJoinAllSpaces", "fullScreenAuxiliary" }) end)

  local elements = {}
  local function addChip(x, y, w, h, text, size)
    if not text or text == "" then return end
    table.insert(elements, { type = "rectangle", action = "fill",
      fillColor = { red = 0.02, green = 0.08, blue = 0.12, alpha = 0.38 },
      roundedRectRadii = { xRadius = 7, yRadius = 7 },
      frame = { x = x, y = y, w = w, h = h } })
    table.insert(elements, { type = "rectangle", action = "stroke",
      strokeColor = { red = 0.38, green = 0.95, blue = 1.0, alpha = 0.45 },
      strokeWidth = 1,
      roundedRectRadii = { xRadius = 7, yRadius = 7 },
      frame = { x = x + 0.5, y = y + 0.5, w = w - 1, h = h - 1 } })
    table.insert(elements, { type = "text", text = text,
      textColor = { red = 0.38, green = 0.95, blue = 1.0, alpha = 1 },
      textSize = size, textAlignment = "left",
      frame = { x = x + 8, y = y + 4, w = w - 16, h = h - 8 } })
  end

  if status and status ~= "" then
    local sw = math.min(r.w - 16, math.max(110, liveSubtitleTextWidth(status, 12)))
    addChip(8, 8, sw, 26, status, 12)
  end

  local lines = liveTextLines(translated)
  for i, item in ipairs(items or {}) do
    local text = lines[i] or ""
    if text ~= "" then
      local bx = (tonumber(item.x) or 0) * r.w
      local by = (tonumber(item.y) or 0) * r.h
      local bw = math.max(24, (tonumber(item.w) or 0.2) * r.w)
      local bh = math.max(14, (tonumber(item.h) or 0.04) * r.h)
      local size = math.max(11, math.min(18, bh * 0.72))
      local th = math.max(24, size * 1.75)
      local tw = math.min(r.w - 12, math.max(bw + 28, liveSubtitleTextWidth(text, size)))
      local tx = math.max(6, math.min(bx, r.w - tw - 6))
      local ty
      if bx + bw + tw + 10 <= r.w then
        tx = bx + bw + 8
        ty = math.max(6, math.min(by + bh / 2 - th / 2, r.h - th - 6))
      elseif by + bh + th + 5 <= r.h then
        ty = by + bh + 4
      elseif by - th - 5 >= 0 then
        ty = by - th - 4
      else
        ty = math.max(6, math.min(r.h - th - 6, by + bh + 4))
      end
      addChip(tx, ty, tw, th, text, size)
    end
  end

  if #elements > 0 then
    liveTransOverlay:appendElements(table.unpack(elements))
    liveTransOverlay:show()
  end
end

function liveLayout.clearHighlight()
  if liveLayout.canvas then liveLayout.canvas:delete(); liveLayout.canvas = nil end
end

function liveLayout.locate(index)
  liveLayout.clearHighlight()
  index = math.tointeger(tonumber(index) or 0)
  local segment = index and liveTransLastSegments[index]
  if not liveTransRegion or not segment then return end
  local screen = hs.screen.find(hs.geometry.rect(liveTransRegion)) or hs.screen.mainScreen()
  local frame = screen:fullFrame()
  local elements = liveLayout.highlightElements(segment, liveTransRegion, frame, index)
  if #elements == 0 then return end
  liveLayout.canvas = hs.canvas.new(frame)
  liveLayout.canvas:level(hs.canvas.windowLevels.overlay + 2)
  pcall(function() liveLayout.canvas:behavior({ "canJoinAllSpaces", "fullScreenAuxiliary" }) end)
  liveLayout.canvas:appendElements(table.unpack(elements))
  liveLayout.canvas:show()
  liveLog("locate segment=" .. tostring(index) .. " lines=" .. tostring(#segment.rects))
end

local function hideLiveTranslateMark()
  liveLayout.clearHighlight()
  if liveTransMark then liveTransMark:hide() end
  if liveTransOverlay then liveTransOverlay:hide() end
end

local function showLiveTranslateMark()
  if liveTransMark and liveTransRegion then liveTransMark:show() end
  if liveTransOverlay and liveTransRegion then liveTransOverlay:show() end
end

local function drawLiveTranslateMark(region)
  if liveTransMark then liveTransMark:delete(); liveTransMark = nil end
  local w, h = math.max(24, region.w), math.max(24, region.h)
  liveTransMark = hs.canvas.new({ x = region.x, y = region.y, w = w, h = h })
  liveTransMark:level(hs.canvas.windowLevels.overlay)
  pcall(function() liveTransMark:behavior({ "canJoinAllSpaces", "fullScreenAuxiliary" }) end)
  liveTransMark:appendElements(
    { type = "rectangle", action = "stroke",
      strokeColor = { red = 0.04, green = 0.52, blue = 1, alpha = 0.95 },
      strokeWidth = 3, frame = { x = 1.5, y = 1.5, w = w - 3, h = h - 3 } },
    { type = "rectangle", action = "stroke",
      strokeColor = { white = 1, alpha = 0.85 },
      strokeWidth = 1, frame = { x = 5, y = 5, w = w - 10, h = h - 10 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = 0, y = 0, w = 28, h = 4 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = 0, y = 0, w = 4, h = 28 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = w - 28, y = 0, w = 28, h = 4 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = w - 4, y = 0, w = 4, h = 28 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = 0, y = h - 4, w = 28, h = 4 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = 0, y = h - 28, w = 4, h = 28 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = w - 28, y = h - 4, w = 28, h = 4 } },
    { type = "rectangle", action = "fill", fillColor = { red = 0.04, green = 0.52, blue = 1, alpha = 1 }, frame = { x = w - 4, y = h - 28, w = 4, h = 28 } }
  )
  liveTransMark:show()
  liveLog(string.format("marker shown frame=%d,%d,%d,%d", region.x, region.y, w, h))
end

local function stopLiveTranslate(msg)
  liveLayout.clearHighlight()
  stopLiveTranslateSpeech(false)
  liveTransSeq = liveTransSeq + 1
  liveTransBusy = false
  liveTransRegion = nil
  liveTransLastNorm = ""
  liveTransLastSource = ""
  liveTransLastResult = ""
  liveTransLastItems = {}
  liveTransLastSegments = {}
  liveTransAutoRefresh = false
  liveTransPanelStyle = "compare"
  liveLog("stop: " .. tostring(msg or ""))
  if liveTransTimer then liveTransTimer:stop(); liveTransTimer = nil end
  if liveTransEsc then liveTransEsc:delete(); liveTransEsc = nil end
  if liveTransMenu then liveTransMenu:delete(); liveTransMenu = nil end
  if liveTransMark then liveTransMark:delete(); liveTransMark = nil end
  if liveTransOverlay then liveTransOverlay:delete(); liveTransOverlay = nil end
  if liveTransWin then local w = liveTransWin; liveTransWin = nil; liveTransWinFrame = nil; liveTransUserContent = nil; w:delete() end
  if msg then hs.alert.show(msg, 1.2) end
end

local function liveRectsOverlap(a, b)
  if not a or not b then return false end
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function liveTranslateWindowFrame(region)
  local scr = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local sf = scr:frame()
  local desiredW = math.floor(math.min(760, math.max(460, sf.w * 0.42)))
  local desiredH = math.floor(math.min(520, math.max(360, sf.h * 0.45)))
  local gap = 12
  local minW, minH = 360, 260
  local function clamp(v, lo, hi)
    if hi < lo then return lo end
    return math.max(lo, math.min(v, hi))
  end
  local rightSpace = sf.x + sf.w - (region.x + region.w) - gap - 8
  local leftSpace = region.x - sf.x - gap - 8
  local bottomSpace = sf.y + sf.h - (region.y + region.h) - gap - 8
  local topSpace = region.y - sf.y - gap - 8
  local w, h, x, y
  if rightSpace >= minW or leftSpace >= minW then
    if rightSpace >= leftSpace then
      w = math.min(desiredW, rightSpace)
      x = region.x + region.w + gap
    else
      w = math.min(desiredW, leftSpace)
      x = region.x - w - gap
    end
    h = math.min(desiredH, sf.h - 16)
    y = clamp(region.y, sf.y + 8, sf.y + sf.h - h - 8)
  else
    w = math.min(desiredW, sf.w - 16)
    x = clamp(region.x + (region.w - w) / 2, sf.x + 8, sf.x + sf.w - w - 8)
    if bottomSpace >= minH or bottomSpace >= topSpace then
      h = math.min(desiredH, math.max(minH, bottomSpace))
      y = region.y + region.h + gap
    else
      h = math.min(desiredH, math.max(minH, topSpace))
      y = region.y - h - gap
    end
    h = math.min(h, sf.h - 16)
    y = clamp(y, sf.y + 8, sf.y + sf.h - h - 8)
  end
  return { x = x, y = y, w = w, h = h }
end

local function ensureLiveTranslatePanel()
  if liveTransWin or not liveTransRegion then return end
  local target, seconds = liveTranslateSettings()
  local intro = liveTransAutoRefresh and ("准备识别；每 " .. tostring(seconds) .. " 秒刷新一次。") or "准备识别；自动刷新已关闭，可点菜单栏“🌐译”刷新。"
  liveTransWinFrame = liveTranslateWindowFrame(liveTransRegion)
  liveTransUserContent = hs.webview.usercontent.new("aiToolkitTranslate"):setCallback(function(message)
    local body = message and message.body
    if type(body) == "table" and body.action == "speak" then
      liveLog("speaker panel click segment=" .. tostring(body.segment))
      toggleLiveTranslateSpeech(body.segment)
    elseif type(body) == "table" and body.action == "dictionaryAdd" then
      liveDictionary.addTerm(body.segment, body.term, body.scene_id)
    elseif type(body) == "table" and body.action == "locate" and tonumber(body.revision) == liveTransSeq then
      liveLayout.locate(body.segment)
    end
  end)
  local panel
  panel = hs.webview.new(liveTransWinFrame, {}, liveTransUserContent)
    :windowStyle({ "titled", "closable", "resizable" })
    :windowTitle("框选翻译")
    :allowTextEntry(true)
    :deleteOnClose(true)
    :windowCallback(function(action)
      if action == "closing" and liveTransWin == panel then
        liveLayout.clearHighlight()
        liveTransWin = nil
        liveTransWinFrame = nil
        liveTransUserContent = nil
      end
    end)
  liveTransWin = panel
  liveTransWin:html(liveTranslateHTML(intro, liveTransLastSource, liveTransLastResult))
  liveTransWin:show():bringToFront(true)
  liveLog("panel shown target=" .. target)
end

local function liveTranslatePanelOverlapsRegion()
  if liveTransWin then
    local ok, frame = pcall(function() return liveTransWin:frame() end)
    if ok and frame then liveTransWinFrame = frame end
  end
  return liveRectsOverlap(liveTransWinFrame, liveTransRegion)
end

local liveTranslateTick
local function scheduleLiveTranslateTick(delay)
  if liveTransTimer then liveTransTimer:stop(); liveTransTimer = nil end
  if delay == nil and not liveTransAutoRefresh then return end
  liveTransTimer = hs.timer.doAfter(delay or select(2, liveTranslateSettings()), function()
    liveTransTimer = nil
    liveTranslateTick()
  end)
end

local function liveTranslateRefreshNow()
  if liveTransBusy then hs.alert.show("正在翻译中，请稍候…", 1.0); return end
  scheduleLiveTranslateTick(0.1)
end

liveTranslateTick = function()
  if (not liveTransRegion) or liveTransBusy then return end
  liveTransBusy = true
  liveTransSeq = liveTransSeq + 1
  local seq = liveTransSeq
  local target = liveTranslateSettings()
  local dir = PROJ .. "/recordings"
  hs.fs.mkdir(dir)
  local img = string.format("%s/live_translate_%d.png", dir, seq)
  local txt = string.format("%s/live_translate_%d.txt", dir, seq)
  local schemaPath = string.format("%s/live_translate_%d.schema.json", dir, seq)
  local r = liveTransRegion
  liveLog(string.format("tick #%d region=%d,%d,%d,%d", seq, r.x, r.y, r.w, r.h))
  liveTranslateUpdate("正在识别选区…", liveTransLastSource, liveTransLastResult)
  hs.alert.closeAll()
  local hidePanel = liveTransWin and liveTranslatePanelOverlapsRegion()
  if hidePanel then liveTransWin:hide() end
  hideLiveTranslateMark()
  hs.task.new("/usr/sbin/screencapture", function(code)
    showLiveTranslateMark()
    if hidePanel and liveTransWin then liveTransWin:show() end
    if seq ~= liveTransSeq or not liveTransRegion then os.remove(img); return end
    if code ~= 0 or not hs.fs.attributes(img) then
      liveTransBusy = false
      liveLog("capture failed code=" .. tostring(code))
      liveTranslateUpdate("截屏失败：请确认 Hammerspoon 有屏幕录制权限。", "", "")
      scheduleLiveTranslateTick()
      return
    end
    local ocrBin = PROJ .. "/screenshot/AIShot.app/Contents/MacOS/aishot"
    hs.task.new(ocrBin, function(ocrCode, out, err)
      os.remove(img)
      if seq ~= liveTransSeq or not liveTransRegion then return end
      local okJson, parsed = pcall(hs.json.decode, out or "[]")
      if not okJson or type(parsed) ~= "table" then
        liveLog("ocr json parse failed")
        parsed = {}
      end
      local items = liveLimitItems(parsed)
      local lineSource = liveItemsText(items)
      local dense = liveIsDenseText(items, lineSource)
      local displayMode = liveTranslateDisplayMode()
      local usePanel = displayMode == "panel" or displayMode == "both" or (displayMode == "auto" and dense)
      local useOverlay = displayMode == "overlay" or displayMode == "both" or (displayMode == "auto" and not dense)
      local segments = liveSegmentsFromItems(items)
      local segmentSource = liveSegmentsText(segments)
      local source = liveCleanUtf8((usePanel and segmentSource ~= "") and segmentSource or lineSource)
      local norm = source:lower():gsub("%s+", "")
      liveTransPanelStyle = usePanel and "segments" or "compare"
      if ocrCode ~= 0 then
        liveTransBusy = false
        liveLog("ocr failed code=" .. tostring(ocrCode) .. " err=" .. tostring(err or ""))
        if usePanel then ensureLiveTranslatePanel(); liveTranslateUpdate("OCR 失败：" .. ((err and err ~= "") and err or "请稍后重试"), "", "") end
        if useOverlay and not usePanel then drawLiveTranslateOverlay({}, "", "OCR 失败") end
        scheduleLiveTranslateTick()
        return
      end
      if source == "" then
        liveTransBusy = false
        liveLog("ocr empty")
        if usePanel then ensureLiveTranslatePanel(); liveTranslateUpdate("未识别到文字。可点菜单栏“🌐译”重新识别。", "", "") end
        if useOverlay and not usePanel then drawLiveTranslateOverlay({}, "", "未识别到文字") end
        scheduleLiveTranslateTick()
        return
      end
      if norm == liveTransLastNorm then
        liveTransLastItems = items
        liveTransLastSegments = segments
        liveTransBusy = false
        liveLog("unchanged chars=" .. tostring(#source))
        if usePanel then ensureLiveTranslatePanel(); liveTranslateUpdate("内容无变化。可点菜单栏“🌐译”刷新。", liveTransLastSource, liveTransLastResult) end
        if useOverlay and not usePanel then drawLiveTranslateOverlay(liveTransLastItems, liveTransLastResult, "") end
        scheduleLiveTranslateTick()
        return
      end
      stopLiveTranslateSpeech(false)
      liveTransLastNorm = norm
      liveTransLastSource = source
      liveTransLastItems = items
      liveTransLastSegments = segments
      local modelSource = usePanel and liveSegmentsJSON(segments) or source
      local f = io.open(txt, "w")
      if f then f:write(modelSource); f:close() end
      if usePanel then
        local schemaFile = io.open(schemaPath, "w")
        if schemaFile then schemaFile:write(hs.json.encode(liveTranslationSchema(#segments))); schemaFile:close() end
      end
      local lineCount = #liveTextLines(lineSource)
      local system, timeout
      if usePanel then
        system = "你是专业屏幕分段翻译引擎。输入是 JSON 对象，其中 segments 数组按屏幕阅读顺序包含 " .. tostring(#segments) ..
          " 个片段；每项的 text 通常是一句话或一个段落，可能包含 OCR 断行、错别字或噪声。结合前后片段理解语境并修正明显的 OCR 错误，把每项完整、自然、准确地翻译成" .. target ..
          "。输出 JSON 的 translations 数组必须按输入顺序恰好包含 " .. tostring(#segments) ..
          " 个字符串，每个输入片段对应一个译文。不要合并、拆分或跳过片段，不要输出原文、编号、解释或 Markdown。保留必要的数字、代码、文件名、产品名和专有名词。"
        timeout = "60"
      else
        system = "你是屏幕实时字幕翻译引擎。请把用户给出的 OCR 文本逐行翻译成" .. target ..
          "。输入共有 " .. tostring(lineCount) .. " 行，输出也必须恰好 " .. tostring(lineCount) ..
          " 行；第 n 行只输出第 n 行的译文。尽量短、自然、适合贴在界面旁边。不要合并行、不要拆分行、不要编号、不要解释、不要 Markdown、不要输出原文。保留数字、链接、代码标识、产品名。"
        timeout = "30"
      end
      liveLog("translate start chars=" .. tostring(#source) .. " lines=" .. tostring(lineCount) .. " segments=" .. tostring(#segments) .. " dense=" .. tostring(dense) .. " target=" .. target)
      if usePanel then ensureLiveTranslatePanel(); liveTranslateUpdate("正在翻译…", source, "") end
      if useOverlay and not usePanel then drawLiveTranslateOverlay({}, "", "") end
      hs.task.new(PY, function(llmCode, translated, llmErr)
        os.remove(txt)
        os.remove(schemaPath)
        if seq ~= liveTransSeq or not liveTransRegion then return end
        liveTransBusy = false
        translated = (translated or ""):gsub("^%s+", ""):gsub("%s+$", "")
        if llmCode == 0 and translated ~= "" then
          translated = liveCleanUtf8(translated)
          liveTransLastResult = translated
          liveLog("translate ok chars=" .. tostring(#translated))
          if usePanel then
            local translatedParts = liveSplitSegmentTranslations(translated, #segments)
            local filled = 0
            for _, part in ipairs(translatedParts) do if tostring(part or "") ~= "" then filled = filled + 1 end end
            liveLog("translation aligned=" .. tostring(filled) .. "/" .. tostring(#segments))
            local status = (filled == #segments)
              and "翻译完成"
              or (tostring(#segments - filled) .. " 段未完成，可刷新重试")
            liveTranslateUpdate(status, source, translated)
            liveLog("panel updated done segments=" .. tostring(#segments))
          end
          if useOverlay and not usePanel then drawLiveTranslateOverlay(items, translated, "") end
        else
          local e = (llmErr and llmErr ~= "") and llmErr or "可能还没下载/启动本地大模型"
          liveLog("translate failed code=" .. tostring(llmCode) .. " err=" .. tostring(e))
          if usePanel then liveTranslateUpdate("翻译失败：" .. e, source, "") end
          if useOverlay then drawLiveTranslateOverlay(items, "", "翻译失败") end
        end
        scheduleLiveTranslateTick()
      end, (function()
        local args = { PROJ .. "/core/llm.py", "--system", system, "--timeout", timeout, "--infile", txt }
        if usePanel then
          table.insert(args, "--format-schema")
          table.insert(args, schemaPath)
          table.insert(args, "--temperature")
          table.insert(args, "0.1")
        end
        return args
      end)()):start()
    end, { "--ocr-json", img }):start()
  end, { "-x", "-t", "png", string.format("-R%d,%d,%d,%d", r.x, r.y, r.w, r.h), "-o", img }):start()
end

local function startLiveTranslate(region)
  if not region then hs.alert.show("已取消实时翻译"); return end
  if liveTransRegion then stopLiveTranslate() end
  local scr = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local sf = scr:fullFrame()
  if region.full then region = { x = math.floor(sf.x), y = math.floor(sf.y), w = math.floor(sf.w), h = math.floor(sf.h) } end
  liveTransRegion = region
  liveTransAutoRefresh = liveTranslateDefaultAutoRefresh()
  local initialMode = liveTranslateDisplayMode()
  liveTransPanelStyle = (initialMode == "panel" or initialMode == "both") and "segments" or "compare"
  local target, seconds = liveTranslateSettings()
  liveLog(string.format("start region=%d,%d,%d,%d target=%s interval=%.1f", region.x, region.y, region.w, region.h, target, seconds))
  drawLiveTranslateMark(region)
  if initialMode == "panel" or initialMode == "both" then ensureLiveTranslatePanel() end
  liveTransMenu = hs.menubar.new()
  liveTransMenu:setTitle("🌐译")
  liveTransMenu:setMenu({
    { title = "停止框选翻译", fn = function() stopLiveTranslate("已停止框选翻译") end },
    { title = "刷新一次", fn = function() liveTranslateRefreshNow() end },
    { title = liveTransAutoRefresh and "关闭自动刷新" or "开启自动刷新", fn = function()
        liveTransAutoRefresh = not liveTransAutoRefresh
        if liveTransAutoRefresh then scheduleLiveTranslateTick(); hs.alert.show("已开启自动刷新", 1.0)
        else if liveTransTimer then liveTransTimer:stop(); liveTransTimer = nil end; hs.alert.show("已关闭自动刷新", 1.0) end
      end },
    { title = "重新框选", fn = function() stopLiveTranslate(); doLiveTranslate() end },
    { title = "显示选区框", fn = function() showLiveTranslateMark() end },
    { title = "显示分段翻译框", fn = function() ensureLiveTranslatePanel(); liveTranslateUpdate("实时监听中；按 Esc 停止。", liveTransLastSource, liveTransLastResult) end },
  })
  liveTransEsc = hs.hotkey.bind({}, "escape", function() stopLiveTranslate("已停止实时翻译") end)
  hs.alert.show("已开始框选翻译 → " .. target .. "；Esc 停止", 0.8)
  scheduleLiveTranslateTick(0.9)
end

function doLiveTranslate()
  if liveTransRegion then stopLiveTranslate("已停止实时翻译"); return end
  local target = liveTranslateSettings()
  liveLog("hotkey target=" .. target)
  local centerHint = "框选翻译到 " .. target .. "\n单击选元素/窗口，或拖拽框选；Esc 取消"
  selectRegion(function(region)
    startLiveTranslate(region)
  end, true, nil, centerHint)
end

------------------------------------------------------------
-- 绑定 / 解绑快捷键（按 config.json 里的 tools）
------------------------------------------------------------
-- 可单独使用的左右修饰键：名字 -> {keyCode, 设备无关 flag 名}
local MODKEYS = {
  rightcmd = { 54, "cmd" }, leftcmd = { 55, "cmd" }, cmd = { 54, "cmd" },
  rightoption = { 61, "alt" }, rightalt = { 61, "alt" }, leftoption = { 58, "alt" }, leftalt = { 58, "alt" },
  fn = { 63, "fn" }, rightshift = { 60, "shift" }, leftshift = { 56, "shift" },
  rightcontrol = { 62, "ctrl" }, leftcontrol = { 59, "ctrl" },
}

-- ⌥A 截图：先用精准检测取景器(见下方 selectRegion，AX透明遮罩→网页内也准)选好区域，
-- 再截全屏、打开 AIShot 并“预选中”那块 → 直达标注/提字/翻译/钉图(放大镜取色+手柄微调也保留)。
-- 真正实现放在 selectRegion 定义之后(见 doScreenshot 实体)，这里先前向声明。

------------------------------------------------------------
-- 长截图：框选区域 → 滚动连拍 → 拼接
------------------------------------------------------------
-- 长截图：复用截图程序的选区器(--selectonly) → 滚动连拍 → 拼接
------------------------------------------------------------
-- 自动滚动长截图：框选滚动区域后，分步滚动、稳定后抓拍、到底自动停。
-- 这种节奏比“边滑边拍”更接近飞书/钉钉/CleanShot 的体验，也更不容易被惯性滚动和页面动画干扰。
local longCaptureModule = dofile(PROJ .. "/hammerspoon/long_capture.lua")
local longCapture = longCaptureModule.new(PROJ)
local function longValidRegion(region)
  local screen = hs.mouse.getCurrentScreen()
  local mode = screen and screen:currentMode()
  return longCaptureModule.validRegion(region, mode and mode.scale or 2)
end

-- 框选 / 智能检测一个区域。cb(region) 或 cb(nil) 取消。
-- 交互：鼠标移到窗口/界面元素上自动高亮 → 单击截取那一块；按住拖拽 = 自由框选；
--        空格 = 在「元素级 / 窗口级」之间切换；Esc 取消；allowFull 时回车 ↩ = 整屏（cb 收到 {full=true}）。
local selTap, selEsc, selCanvas, selFull, selSpace, selRect, selWatch, selCb, selCapture
-- 面包屑日志：每次截图类快捷键的关键步骤都追记一行，"偶尔没反应"时看 /tmp/aishot_hotkey.log 便知卡在哪一步
local function shotLog(msg)
  local f = io.open("/tmp/aishot_hotkey.log", "a")
  if f then f:write(os.date("%m-%d %H:%M:%S ") .. msg .. "\n"); f:close() end
end
-- 清掉(可能残留的)选区器对象。选区器的事件监听可能被系统在休眠/超时后停用，
-- 留下一层几乎看不见的覆盖层——旧代码此时会静默忽略后续快捷键，表现就是"截图没反应"。
local function selTeardown()
  if selCapture then
    for _, key in ipairs(selCapture.keys) do key:delete() end
    selCapture = nil
  end
  if selTap then selTap:stop(); selTap = nil end
  if selEsc then selEsc:delete(); selEsc = nil end
  if selFull then selFull:delete(); selFull = nil end
  if selSpace then selSpace:delete(); selSpace = nil end
  if selCanvas then selCanvas:delete(); selCanvas = nil end
  if selRect then selRect:delete(); selRect = nil end
  if selWatch then selWatch:stop(); selWatch = nil end
end
local selectionHit = dofile(PROJ .. "/hammerspoon/selection_hit.lua")

selectRegion = function(cb, allowFull, startWin, centerHint, panelFrame, capture)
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
  selCapture = capture
  local scr = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local sf = scr:fullFrame()
  selCanvas = hs.canvas.new(sf)
  selCanvas:level(hs.canvas.windowLevels.overlay)
  selCanvas:appendElements(
    { type = "rectangle", action = "fill", fillColor = { alpha = 0.18, white = 0 } },             -- [1] 压暗
    { type = "rectangle", action = "stroke", strokeColor = { alpha = 0 }, strokeWidth = 2 },       -- [2] (弃用占位，保持编号)
    { type = "rectangle", action = "fill", fillColor = { alpha = 0, white = 0.07 } },              -- [3] 提示胶囊底(由 drawHint 设置)
    { type = "text", text = "", textColor = { alpha = 0 } },                                       -- [4] 提示文字(由 drawHint 设置)
    { type = "text", text = "", textColor = { alpha = 0 } },                                       -- [5] 高亮角标(窗口/元素)
    { type = "rectangle", action = "fill", fillColor = { alpha = 0, white = 0.07 } },              -- [6] 居中提示底
    { type = "text", text = "", textColor = { alpha = 0 } })                                       -- [7] 居中提示文字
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
  local painted, paintedLabel
  local function moveRect(r)                                         -- r=全局矩形；nil=隐藏
    if r == painted or (r and painted and r.x == painted.x and r.y == painted.y and r.w == painted.w and r.h == painted.h) then
      return false
    end
    if r then
      selRect[1].frame = { x = RB, y = RB, w = r.w, h = r.h }
      selRect:frame({ x = r.x - RB, y = r.y - RB, w = r.w + RB * 2, h = r.h + RB * 2 })
      if not painted then selRect:show() end
    else
      selRect:hide()
    end
    painted = r
    return true
  end

  local p0, pending, winMode = nil, nil, startWin or false
  local canvas = selCanvas
  local hit = selectionHit.new(sf)
  if panelFrame then panelFrame = hit:clip(panelFrame) end
  local function windowAt(point, now)
    if panelFrame then
      return selectionHit.contains(panelFrame, point.x, point.y) and panelFrame or nil
    end
    local window = hit:windowAt(point.x, point.y, now)
    return window and window.rect or nil, window
  end
  local pillW, pillH = 300, allowFull and 122 or 102
  if capture then pillH = 108 end
  local pillX, pillY = 24, sf.h - pillH - 24                         -- 提示胶囊：左下角(画布坐标，顶左原点)
  local pillShown = true
  centerHint = tostring(centerHint or "")
  local centerW, centerH = math.min(620, math.max(340, sf.w - 80)), 74
  local centerX, centerY = (sf.w - centerW) / 2, (sf.h - centerH) / 2
  local centerShown = centerHint ~= ""
  local function drawHint()                                          -- 左下角提示胶囊，按 pillShown 显隐
    local a = pillShown and 0.82 or 0
    local ta = pillShown and 1 or 0
    local cur = winMode and "窗口" or "元素"
    local other = winMode and "元素" or "窗口"
    selCanvas[3] = { type = "rectangle", action = "fill", fillColor = { alpha = a, white = 0.07 },
      roundedRectRadii = { xRadius = 10, yRadius = 10 }, frame = { x = pillX, y = pillY, w = pillW, h = pillH } }
    local fullLine = allowFull and "↩ 回车：整屏" or nil
    local hint = panelFrame and "单击下拉面板：截取整块\n拖拽：自由框选\n↩ 回车：整屏\nEsc：取消"
      or string.format("检测：%s\n空格：切换为%s\n单击：截取当前高亮\n拖拽：自由框选%s\nEsc：取消",
        cur, other, fullLine and "\n" .. fullLine or "")
    if capture then
      local mode = capture.modes[capture.index]
      local tabs = {}
      for i, item in ipairs(capture.modes) do tabs[i] = i == capture.index and "【" .. item.label .. "】" or item.label end
      hint = table.concat(tabs, "  ") .. (#tabs > 1 and "   Tab 切换" or "") .. "\n"
        .. (panelFrame and "单击面板 · 拖拽框选" or "单击高亮 · 拖拽框选") .. "\n"
        .. (panelFrame and "" or "空格：" .. cur .. " / " .. other .. " · ") .. "Esc 取消\n"
        .. (capture.error or (mode.full and "↩ 整屏" or "选择可滚动区域"))
    end
    selCanvas[4] = { type = "text",
      text = hint,
      frame = { x = pillX + 16, y = pillY + 12, w = pillW - 32, h = pillH - 20 },
      textColor = { white = 1, alpha = ta }, textSize = 15, textAlignment = "left" }
  end
  local function drawCenterHint()
    local a = centerShown and 0.86 or 0
    local ta = centerShown and 1 or 0
    selCanvas[6] = { type = "rectangle", action = "fill", fillColor = { alpha = a, white = 0.07 },
      roundedRectRadii = { xRadius = 10, yRadius = 10 },
      frame = { x = centerX, y = centerY, w = centerW, h = centerH } }
    selCanvas[7] = { type = "text", text = centerHint,
      frame = { x = centerX + 18, y = centerY + 11, w = centerW - 36, h = centerH - 18 },
      textColor = { white = 1, alpha = ta }, textSize = 16, textAlignment = "center" }
  end
  local hintMouse = hs.mouse.absolutePosition()
  local mouse = hintMouse
  local hintSelection = nil
  local function hintHit(frame, padding)
    local mx, my = hintMouse.x - sf.x, hintMouse.y - sf.y
    if mx >= frame.x - padding and mx <= frame.x + frame.w + padding and
       my >= frame.y - padding and my <= frame.y + frame.h + padding then return true end
    if not hintSelection then return false end
    local rx, ry = hintSelection.x - sf.x, hintSelection.y - sf.y
    return rx < frame.x + frame.w + padding and rx + hintSelection.w > frame.x - padding and
           ry < frame.y + frame.h + padding and ry + hintSelection.h > frame.y - padding
  end
  local function refreshHints()
    local nextPillShown = not hintHit({ x = pillX, y = pillY, w = pillW, h = pillH }, 24)
    local nextCenterShown = centerHint ~= "" and
      not hintHit({ x = centerX, y = centerY, w = centerW, h = centerH }, 24)
    if nextPillShown ~= pillShown then pillShown = nextPillShown; drawHint() end
    if nextCenterShown ~= centerShown then centerShown = nextCenterShown; drawCenterHint() end
  end
  local function showRect(r, label)
    local moved = moveRect(r)
    hintSelection = r
    if r and label and (moved or paintedLabel ~= label) then
      local ly = math.max(0, r.y - sf.y - 20)                        -- 角标贴在框左上(超出屏顶则改到框内)
      selCanvas[5] = { type = "text", text = label, textSize = 13,
        textColor = { white = 1, alpha = 1 }, frame = { x = r.x - sf.x, y = ly, w = 60, h = 18 } }
    elseif (not r or not label) and paintedLabel then
      selCanvas[5] = { type = "text", text = "", textColor = { alpha = 0 } }
    end
    paintedLabel = r and label or nil
    refreshHints()
  end
  drawHint()
  drawCenterHint()
  refreshHints()

  local function finish(region)
    if selCanvas ~= canvas then return end
    local mode = capture and capture.modes[capture.index]
    if region and capture then
      capture.error = capture.problem(mode.id, region)
      if capture.error then if pillShown then drawHint() end; return end
    end
    selTeardown(); selCb = nil
    cb(region, sf, mode and mode.id, scr)
  end
  local anchor, hoverSince, detected, targetWindow, detectedKind
  local probeDirty, retryProbe, nextProbe = false, false, 0
  local function dragRect(a, b)
    return hit:clip({x=math.min(a.x, b.x), y=math.min(a.y, b.y),
      w=math.abs(b.x - a.x), h=math.abs(b.y - a.y)})
  end
  local function near(a, b)
    return a and math.abs(a.x - b.x) <= 3 and math.abs(a.y - b.y) <= 3
  end
  local function sameWindow(a, b)
    if a == b then return true end
    if not a or not b or a.pid ~= b.pid then return false end
    if a.id and b.id and a.id ~= b.id then return false end
    return a.rect.x == b.rect.x and a.rect.y == b.rect.y and a.rect.w == b.rect.w and a.rect.h == b.rect.h
  end
  local nextWatch = 0
  local function drawFrame()
    if selCanvas ~= canvas then return end
    local now = hs.timer.absoluteTime() / 1e9
    if now >= nextWatch then
      nextWatch = now + 0.25
      if selTap and not selTap:isEnabled() then
        shotLog("selectRegion: 事件监听被系统停用，已自动重启")
        p0, anchor, detected, detectedKind = nil, nil, nil, nil
        selTap:start()
      end
    end
    hintMouse = mouse
    if pending then
      local a, b = pending[1], pending[2]
      pending = nil
      local r = dragRect(a, b)
      if not r then
        local bounds, window = windowAt(b, now)
        if sameWindow(targetWindow, window)
            and selectionHit.contains(detected, b.x, b.y, detectedKind == "element" and 4 or 0) then
          r = detected
        else r = bounds end
      end
      if r then
        finish({x=math.floor(r.x), y=math.floor(r.y), w=math.floor(r.w), h=math.floor(r.h)})
      else
        hs.alert.show("这里没检测到内容，请拖拽框选 或按 Esc 取消", 1.2)
      end
      return
    end
    if p0 then
      local r = dragRect(p0, mouse)
      if r then showRect(r) else refreshHints() end
      return
    end
    if not near(anchor, mouse) then
      local bounds, window = windowAt(mouse, now)
      local keepElement = not panelFrame and not winMode and detectedKind == "element"
        and sameWindow(targetWindow, window)
      anchor, hoverSince, probeDirty, retryProbe = mouse, now, true, false
      targetWindow = window
      if not keepElement then
        detected, detectedKind = bounds, "window"
      end
    end
    local idleRetry = retryProbe and now - hoverSince >= 0.10
    if not panelFrame and not winMode and targetWindow and now >= nextProbe and (probeDirty or idleRetry) then
      -- A trailing debounce never fires during motion. Sample the latest position
      -- instead, with a short AX budget and at most one probe every 33 ms.
      local idle = not probeDirty and idleRetry
      local element = hit:elementAt(targetWindow, mouse.x, mouse.y, idle and 0.020 or 0.006)
      probeDirty, retryProbe = false, not element and not idle
      nextProbe = hs.timer.absoluteTime() / 1e9 + 1 / 30
      if detectedKind == "element" then
        element = selectionHit.stableElement(detected, element, mouse.x, mouse.y)
      end
      if element then
        detected, detectedKind = element, "element"
      elseif idle or detectedKind ~= "element" then
        detected, detectedKind = targetWindow and targetWindow.rect, "window"
      end
    end
    -- Commit once, avoiding a window-sized intermediate frame before the AX result.
    showRect(detected, panelFrame and " 面板 " or (detectedKind == "element" and " 元素 " or " 窗口 "))
  end
  if capture then
    capture.switch = function(id)
      if selCanvas ~= canvas then return end
      for i, mode in ipairs(capture.modes) do
        if mode.id == id then
          capture.index = i
          capture.error = nil
          shotLog("取景模式: " .. mode.id)
          if pillShown then drawHint() end
          return
        end
      end
    end
    if #capture.modes > 1 then
      for _, step in ipairs({1, -1}) do
        capture.keys[#capture.keys + 1] = hs.hotkey.bind(step == 1 and {} or {"shift"}, "tab", function()
          capture.switch(capture.modes[(capture.index - 1 + step) % #capture.modes + 1].id)
        end)
      end
    end
    selFull = hs.hotkey.bind({}, "return", function()
      if capture.modes[capture.index].full then finish({full=true}) end
    end)
  elseif allowFull then selFull = hs.hotkey.bind({}, "return", function() finish({ full = true }) end) end
  if not panelFrame then
    selSpace = hs.hotkey.bind({}, "space", function()
      if selCanvas ~= canvas then return end
      winMode = not winMode; anchor, detectedKind, nextProbe = nil, nil, 0; drawHint()
    end)
  end

  local T = hs.eventtap.event.types
  local events = { T.mouseMoved, T.leftMouseDown, T.leftMouseDragged, T.leftMouseUp }
  if panelFrame then events[#events+1] = T.rightMouseDown; events[#events+1] = T.rightMouseUp end
  selTap = hs.eventtap.new(events, function(e)
    if selCanvas ~= canvas then return false end
    -- Keep the event tap on the input-only path; AppKit rendering and AX run on the frame timer.
    local t, m = e:getType(), e:location()
    if t == T.mouseMoved then
      mouse = m
    elseif t == T.leftMouseDown and not pending then
      p0, mouse = m, m
    elseif t == T.leftMouseDragged and p0 then
      mouse = m
    elseif t == T.leftMouseUp and p0 then
      pending, p0, mouse = {p0, m}, nil, m
    end
    return true                                                     -- 吞掉鼠标事件，别让底下页面响应
  end)
  selTap:start()
  selEsc = hs.hotkey.bind({}, "escape", function() finish(nil) end)
  selWatch = hs.timer.doEvery(1 / 60, drawFrame)
end

------------------------------------------------------------
-- 工具：录屏（系统自带 screencapture -v，零依赖；框选区域或整屏）
-- 开始/停止用同一个快捷键切换；停止靠给进程发 SIGINT(才能写出完整 mov)
------------------------------------------------------------
local recVidTask, recVidPid, recVidOut, recVidMenu, recVidTimer, recVidStart, recVidHotkeys, recVidStopping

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

-- GIF 录制状态：供录屏 / GIF 两处互斥判断共用。
local gifTask, gifPid, gifMovTmp, gifOut, gifMenu, gifTimer, gifAutoTimer, gifStart, gifHotkeys, gifStopping, gifSelecting, gifConverting
local function gifBusy()
  return gifTask or gifStopping or gifSelecting or gifConverting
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
  local t
  t = hs.task.new(FFMPEG, function(code, _, err)
    if gifConvertTimer then gifConvertTimer:stop(); gifConvertTimer = nil end
    if not gifConverting then os.remove(tmp); return end      -- 已因超时放弃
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
  if not t or not t:start() then
    gifConverting = false
    hs.alert.closeAll()
    hs.alert.show("GIF 生成失败：找不到 ffmpeg 组件，请重新运行安装程序", 4)
    return
  end
  -- ffmpeg 卡住时自动放弃，避免之后一直提示“正在生成 GIF”。
  gifConvertTimer = hs.timer.doAfter(180, function()
    if gifConverting and t:isRunning() then
      t:terminate()
      gifConverting = false
      hs.alert.closeAll(); hs.alert.show("GIF 生成超时，请录短一点再试", 4)
    end
  end)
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
  if recVidTask or recVidStopping or (selCapture and selCapture.modes[selCapture.index].id == "record") then
    hs.alert.show("正在录屏/保存中，请稍后再录 GIF"); return
  end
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
  if recVidTask or recVidStopping or (selCapture and selCapture.modes[selCapture.index].id == "record") then
    hs.alert.show("正在录屏/保存中，请稍后再录 GIF"); return
  end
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

-- 截全屏后由 ShotWindow 预选同一区域，保留标注、提字和翻译。
local function captureStill(region, f, releasePanel)
    hs.alert.closeAll(0)                                             -- 截前立即清掉提示浮层，避免把“截图提示”截进画面
    local APP = PROJ .. "/screenshot/AIShot.app"
    -- 整屏截图只放在当前用户私有的临时目录（其他账户无法读取），每次用新文件名。
    local full = (os.getenv("TMPDIR") or "/tmp/") .. "aifull_" .. string.format("%.0f", hs.timer.absoluteTime()) .. ".tiff"
    for old in hs.fs.dir(os.getenv("TMPDIR") or "/tmp/") do
      local oldPath = (os.getenv("TMPDIR") or "/tmp/") .. old
      local modified = old:match("^aifull_%d+%.tiff$") and hs.fs.attributes(oldPath, "modification")
      if modified and os.time() - modified > 120 then os.remove(oldPath) end    -- 只清理两分钟前的旧截图
    end
    local captureStart = hs.timer.absoluteTime()
    local rx, ry, rw, rh
    if region.full then rx, ry, rw, rh = 0, 0, math.floor(f.w), math.floor(f.h)
    else rx, ry, rw, rh = math.floor(region.x - f.x), math.floor(region.y - f.y), region.w, region.h end
    local task = hs.task.new("/usr/sbin/screencapture", function(code)
      local file = io.open(full, "r")
      if file then file:close() end
      local captured = code == 0 and file ~= nil
      if releasePanel then releasePanel(captured) end
      if captured then
        shotLog(string.format("⌥A: 截屏成功 (%d ms) → 打开标注", math.floor((hs.timer.absoluteTime() - captureStart) / 1e6)))
        hs.task.new("/usr/bin/open", nil, { "-n", APP, "--args", "--shot", full,
          "--presel", string.format("%d,%d,%d,%d", rx, ry, rw, rh),
          "--screen", string.format("%d,%d,%d,%d", f.x, f.y, f.w, f.h) }):start()
      else
        -- 旧代码走到这里什么都不做——屏幕录制权限被系统收回时，表现就是"框选完没反应"
        shotLog("⌥A: 截屏失败 code=" .. tostring(code))
        hs.alert.show("截屏失败 ⚠️\n请到 系统设置→隐私与安全性→屏幕录制 确认已允许 Hammerspoon，然后重试", 3.5)
      end
    end, { "-x", "-t", "tiff", string.format("-R%d,%d,%d,%d", f.x, f.y, f.w, f.h), "-o", full })
    if not task or not task:start() then
      if releasePanel then releasePanel(false) end
      shotLog("⌥A: 无法启动截屏")
      hs.alert.show("无法启动截屏，请重试", 1.5)
    end
end

local function openCapture(initial)
  if longCapture:active() then
    if not longCapture:finish(initial) then hs.alert.show("长截图进行中，请先停止并保存", 1.2) end
    return
  end
  local function problem(mode, region)
    if mode == "record" then
      if gifBusy() then return "GIF 处理中，暂不能录屏" end
      if recVidTask then return "正在录屏，请先停止当前录制" end
      if recVidStopping then return "正在保存上一段录屏" end
    elseif mode == "longshot" and region and not longValidRegion(region) then
      return "请框选至少 80 × 150 的可滚动区域"
    end
  end
  local warning = problem(initial)
  if warning then hs.alert.show(warning, 1.4); return end
  if selCapture then selCapture.switch(initial); return end
  local capture = {modes={}, keys={}, problem=problem}
  for _, mode in ipairs({{id="screenshot",label="截屏",full=true}, {id="record",label="录屏",full=true},
                         {id="longshot",label="长截屏",full=false}}) do
    local tool = (cfg.tools or {})[mode.id]
    if not tool or tool.enabled ~= false or mode.id == initial then
      capture.modes[#capture.modes + 1] = mode
      if mode.id == initial then capture.index = #capture.modes end
    end
  end
  shotLog("打开取景器: " .. initial)
  local panelFrame, releasePanel
  if menuPanel then panelFrame, releasePanel = menuPanel:holdForCapture() end
  selectRegion(function(region, frame, mode, screen)
    if not region then
      if releasePanel then releasePanel(false) end
      shotLog("已取消取景"); return
    end
    shotLog("确认取景: " .. mode)
    if mode == "screenshot" then captureStill(region, frame, releasePanel); return end
    if releasePanel then releasePanel(false) end
    hs.alert.closeAll(0)
    if mode == "record" then
      local area = region.full and {x=math.floor(frame.x), y=math.floor(frame.y),
        w=math.floor(frame.w), h=math.floor(frame.h)} or region
      startScreenRecord(area)
    else
      local screenMode = screen:currentMode()
      longCapture:start(region, (screenMode and screenMode.scale) or 2, initial)
    end
  end, true, nil, nil, panelFrame, capture)
end

function doScreenshot() openCapture("screenshot") end
local function doLongShot() openCapture("longshot") end
local function toggleRecord()
  if recVidTask then recVidFinish() else openCapture("record") end
end

local bound = {}
local modifierTap = nil
local dashHotkeyCaptureActive = false

local function toolAction(tool)
  if tool.kind == "speech" then return toggleDictation end
  if tool.kind == "screenshot" then return doScreenshot end
  if tool.kind == "longshot" then return doLongShot end
  if tool.kind == "record" then return toggleRecord end
  if tool.kind == "gif" then return toggleGifRecord end
  if tool.kind == "live_translate" then return doLiveTranslate end
  local preset, label = tool.preset, tool.name
  return function() textTool(preset, label) end
end

local function bindAll()
  for _, hk in ipairs(bound) do hk:delete() end
  bound = {}
  if modifierTap then modifierTap:stop(); modifierTap = nil end
  local modifierBindings = {}
  for key, tool in pairs(cfg.tools or {}) do
    if tool.enabled and tool.hotkey and tool.hotkey ~= "" then
      local spec = tool.hotkey:lower()
      local mod = MODKEYS[spec]
      local action = toolAction(tool)
      if mod then
        modifierBindings[mod[1]] = { flag = mod[2], action = action, speech = tool.kind == "speech" }
      else
        local mods, k = parseHotkey(tool.hotkey)
        if k then
          table.insert(bound, hs.hotkey.bind(mods, k, action))
        end
      end
    end
  end
  if next(modifierBindings) then
    modifierTap = dofile(PROJ .. "/hammerspoon/modifier_keys.lua")(modifierBindings, dictation,
      function() return dashHotkeyCaptureActive end)
  end
end

------------------------------------------------------------
-- 控制面板（独立窗口，用 hs.webview 显示同一个面板）
------------------------------------------------------------
local dashWin, dashUserContent = nil, nil
local function openDashboard()
  if dashWin then dashWin:show():bringToFront(true); return end
  local scr = hs.screen.mainScreen():frame()
  local w, h = 900, 760
  dashHotkeyCaptureActive = false
  dashUserContent = hs.webview.usercontent.new("aiToolkitDashboard"):setCallback(function(message)
    local body = message and message.body
    if type(body) ~= "table" then return end
    if body.action == "hotkeyCapture" then
      dashHotkeyCaptureActive = body.active == true
    elseif body.action == "appearance" and dashWin and (body.theme == "gray" or body.theme == "white") then
      dashWin:darkMode(body.theme == "gray")
    end
  end)
  dashWin = hs.webview.new(
      { x = scr.x + (scr.w - w) / 2, y = scr.y + (scr.h - h) / 2, w = w, h = h },
      {}, dashUserContent)
    -- Extend the page background under the native title bar.
    :windowStyle({ "titled", "closable", "resizable", "fullSizeContentView" })
    :windowTitle("嗷嗷小盒 · 控制面板")
    :allowTextEntry(true)
    :deleteOnClose(true)
    :windowCallback(function(action)
      if action == "closing" then
        dashWin, dashUserContent = nil, nil
        dashHotkeyCaptureActive = false
      end
    end)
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
      -- 版本号是“年-月-日 时:分”，只认比本地更新的版本，防止被降级到旧版。
      if remote:match("^%d%d%d%d%-%d%d%-%d%d") and remote > localVersion() then
        updateAvail = true; updateRemoteVer = remote; refreshMenu()
        if manual then hs.alert.show("有新版本，点菜单栏的工具集图标 → 更新") end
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
      -- 先只编译不运行新代码；有语法错误就用更新前的备份还原，避免更新后整个工具集起不来。
      local compiled, compileError = true, nil
      for file in hs.fs.dir(PROJ .. "/hammerspoon") do
        if file:match("%.lua$") then
          local chunk, problem = loadfile(PROJ .. "/hammerspoon/" .. file)
          if not chunk then compiled, compileError = false, problem; break end
        end
      end
      if not compiled then
        print("[更新] 新版本无法加载：" .. tostring(compileError))
        updateRestoreTask = hs.task.new("/usr/bin/rsync", function(restoreCode)
          hs.alert.show(restoreCode == 0 and "新版本有问题，已自动还原到更新前的版本"
            or "新版本有问题，自动还原失败，请重新运行安装程序", 5)
        end, { "-ac", PROJ .. "/.update-backup/", PROJ .. "/" })
        if not updateRestoreTask:start() then hs.alert.show("新版本有问题，自动还原失败，请重新运行安装程序", 5) end
        return
      end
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
toolkitBrand = dofile(PROJ .. "/hammerspoon/brand.lua").new(PROJ)
menuPanel = dofile(PROJ .. "/hammerspoon/menu_panel.lua").new({
  menu = menu, project = PROJ, brand = toolkitBrand, config = function() return cfg end,
  toolAction = toolAction, hasUpdate = function() return updateAvail end,
  volumes = {
    task = function(callback) return macManager:task({"listExternalVolumes"}, nil, callback) end,
    review = function(volumes, path) return macManager:volumeReview(volumes, path) end,
    eject = function(review, callback) macManager:performEject(review, callback) end,
  },
  actions = {
    dashboard = function() openDashboard(); if dashWin then dashWin:url(DASH_URL) end end,
    tray = toggleTray, checkUpdate = function() checkUpdate(true) end, update = doUpdate,
    reload = function() hs.reload() end,
    dictionary = function()
      openDashboard()
      if dashWin then dashWin:url(DASH_URL .. "/dictionary") end
    end,
    macManager = function() macManager:open("memory") end,
    storage = function() macManager:open("disk") end,
    activity = function() hs.application.launchOrFocus("Activity Monitor") end,
  },
})
macManager = dofile(PROJ .. "/hammerspoon/mac_manager.lua").new(PROJ, getmetatable(menuPanel), toolkitBrand)
hs.shutdownCallback = function() dictation:dispose(); longCapture:dispose(); menuPanel:close(false); macManager:dispose() end
function refreshMenu()                                              -- 复用上面的前向声明(不要再 local)
  if not menu then return end
  toolkitBrand:applyMenu(menu, updateAvail)
  menu:setTooltip("嗷嗷小盒")
  menu:setMenu(nil)
  menu:setClickCallback(function() menuPanel:toggle() end)
  menuPanel:refresh()
end

------------------------------------------------------------
-- 控制面板服务器（本地网页）
------------------------------------------------------------
-- hs.reload() 只重载 Lua，旧的 Python 子进程有时会继续占着 7799，导致新版页面路由不生效。
-- 每次加载时只清理本项目自己的旧服务，再启动当前代码，避免误杀其他 Python 进程。
local serverTask, serverStartTimer = nil, nil
local serverScript = PROJ .. "/ui/server.py"
local function stopOldDashboardServer()
  local processes = hs.execute("/bin/ps -ax -o pid=,command=") or ""
  for line in processes:gmatch("[^\n]+") do
    local pid, command = line:match("^%s*(%d+)%s+(.+)$")
    local isPython = command and (command:find("/Python ", 1, true) or command:find("/python3 ", 1, true))
    local isExactServer = command and command:sub(-#serverScript) == serverScript
    if pid and isPython and isExactServer then
      hs.execute("/bin/kill " .. pid)
    end
  end
end

local function startDashboardServer()
  stopOldDashboardServer()
  serverStartTimer = hs.timer.doAfter(0.35, function()
    serverTask = hs.task.new("/usr/bin/python3", function(code, _, err)
      if code ~= 0 and err and err ~= "" then print("[控制面板] " .. err) end
    end, { serverScript })
    if not serverTask or not serverTask:start() then
      print("[控制面板] 本地服务启动失败")
    end
  end)
end
startDashboardServer()

------------------------------------------------------------
-- 配置变更自动重载
------------------------------------------------------------
configWatcher = hs.pathwatcher.new(PROJ .. "/config.json", function()   -- 全局持有，防止被回收后不再自动生效
  if not loadConfig() then return end
  bindAll(); refreshMenu()
  hs.alert.show("设置已更新 ✅")
end):start()

-- 设置开机自动启动，避免每次手动开
hs.autoLaunch(true)

bindAll()

------------------------------------------------------------
-- 自愈：单独修饰键监听偶尔会被系统停用，定时检查并自动重启。
------------------------------------------------------------
local function reviveModifierTap()
  if modifierTap and not modifierTap:isEnabled() then
    modifierTap:start()
    print("[快捷键] 单独修饰键监听已自动重启")
  end
end
dictWatchdog = hs.timer.new(4, reviveModifierTap):start()    -- 每4秒检查一次（全局持有防GC）
dictWake = hs.caffeinate.watcher.new(function(ev)            -- 休眠/锁屏唤醒后立刻补一枪
  local W = hs.caffeinate.watcher
  if ev == W.systemDidWake or ev == W.screensDidWake or ev == W.sessionDidBecomeActive then
    hs.timer.doAfter(1.5, reviveModifierTap)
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
hs.urlevent.bind("livetranslatetest", function()
  local scr = hs.screen.mainScreen()
  local f = scr:frame()
  startLiveTranslate({
    x = math.floor(f.x + f.w * 0.25),
    y = math.floor(f.y + f.h * 0.25),
    w = math.floor(f.w * 0.5),
    h = math.floor(f.h * 0.35),
  })
end)
hs.urlevent.bind("livetranslatesparsetest", function()
  local scr = hs.screen.mainScreen()
  local f = scr:frame()
  startLiveTranslate({
    x = math.floor(f.x + f.w * 0.28),
    y = math.floor(f.y + 42),
    w = math.floor(f.w * 0.28),
    h = 90,
  })
end)
hs.urlevent.bind("livetranslatespeakclicktest", function()
  if not liveTransWin then liveLog("speaker click test skipped: no panel"); return end
  liveTransWin:evaluateJavaScript("document.querySelector('.source-speak').click()", function()
    liveLog("speaker click test dispatched")
  end)
end)
hs.urlevent.bind("hotkeycapturetest", function()
  local logPath = "/tmp/ai_toolkit_hotkey_capture_test.log"
  local function testLog(message)
    local f = io.open(logPath, "a")
    if f then f:write(tostring(message) .. "\n"); f:close() end
  end
  openDashboard()
  hs.timer.doAfter(1.5, function()
    if not dashWin then testLog("dashboard=missing"); return end
    dashWin:show():bringToFront(true)
    dashWin:evaluateJavaScript([[
      (function(){
        var button=document.getElementById('hk-translate');
        if(!button) return 'missing';
        button.click(); button.focus(); return 'ready';
      })()
    ]], function(result, error)
      testLog("combo_ready=" .. tostring(result) .. " error=" .. tostring(error))
      if result ~= "ready" then return end
      hs.timer.doAfter(0.2, function()
        hs.eventtap.keyStroke({ "ctrl", "alt" }, "k", 0)
        hs.timer.doAfter(0.4, function()
          if not dashWin then return end
          dashWin:evaluateJavaScript([[
            (function(){var b=document.getElementById('hk-translate');return b ? JSON.stringify({value:b.dataset.hotkey,text:b.textContent}) : 'missing';})()
          ]], function(value) testLog("combo_result=" .. tostring(value)) end)
          dashWin:evaluateJavaScript([[
            (function(){
              var b=document.getElementById('hk-dictation');
              if(!b) return 'missing';
              b.click(); b.focus();
              document.dispatchEvent(new KeyboardEvent('keydown',{code:'MetaRight',key:'Meta',metaKey:true,bubbles:true,cancelable:true}));
              document.dispatchEvent(new KeyboardEvent('keyup',{code:'MetaRight',key:'Meta',bubbles:true,cancelable:true}));
              return JSON.stringify({value:b.dataset.hotkey,text:b.textContent});
            })()
          ]], function(value) testLog("modifier_result=" .. tostring(value)) end)
          hs.timer.doAfter(0.25, function()
            if not dashWin then return end
            dashWin:evaluateJavaScript([[
              (function(){
                var b=document.getElementById('hk-translate');
                if(!b) return 'missing';
                b.click(); b.focus(); return 'ready';
              })()
            ]], function(value)
              testLog("right_option_ready=" .. tostring(value))
              if value ~= "ready" then return end
              hs.timer.doAfter(0.15, function()
                hs.eventtap.event.newKeyEvent(61, true):post()
                hs.timer.doAfter(0.08, function()
                  hs.eventtap.event.newKeyEvent(61, false):post()
                  hs.timer.doAfter(0.3, function()
                    if not dashWin then return end
                    dashWin:evaluateJavaScript([[
                      (function(){var b=document.getElementById('hk-translate');return b ? JSON.stringify({value:b.dataset.hotkey,text:b.textContent}) : 'missing';})()
                    ]], function(result) testLog("right_option_result=" .. tostring(result)) end)
                  end)
                end)
              end)
            end)
          end)
        end)
      end)
    end)
  end)
end)
hs.urlevent.bind("livemarkershot", function()
  hs.task.new("/usr/sbin/screencapture", function(code)
    liveLog("marker screenshot code=" .. tostring(code))
  end, { "-x", "-t", "png", "/tmp/live_translate_marker_test.png" }):start()
end)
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
  local hit = selectionHit.new(sf)
  local target = hit:windowAt(p.x, p.y, hs.timer.absoluteTime() / 1e9)
  local r = hit:elementAt(target, p.x, p.y) or (target and target.rect)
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
hs.urlevent.bind("detectunit", function()                           -- 直接测取景命中（绕开事件合成）
  local app = hs.application.find("Google Chrome")
  if app then app:activate(); local w = app:mainWindow(); if w then w:focus(); w:maximize() end end
  hs.timer.doAfter(0.9, function()
    local sf = (hs.mouse.getCurrentScreen() or hs.screen.mainScreen()):fullFrame()
    local hit = selectionHit.new(sf)
    local window = hit:windowAt(864, 546, hs.timer.absoluteTime() / 1e9)
    local el = hit:elementAt(window, 864, 546)
    local wn = window and window.rect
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

hs.alert.show("嗷嗷小盒已加载 ✅")
