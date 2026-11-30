-- Local dictation lifecycle. Never decode a file before the recorder has exited.
local M = {}

function M.new(options)
  local self = { state = "idle", session = nil }
  local serial = 0
  local function notice(message, seconds)
    if self.alert then hs.alert.closeSpecific(self.alert); self.alert = nil end
    if message then self.alert = hs.alert.show(message, seconds or 3) end
  end
  local function release(session, message)
    if self.session ~= session then return end
    if session.readyTimer then session.readyTimer:stop(); session.readyTimer = nil end
    if session.watchdog then session.watchdog:stop() end
    if session.decodeTimer then session.decodeTimer:stop(); session.decodeTimer = nil end
    os.remove(session.path)
    os.remove(session.configPath)
    self.session, self.state = nil, "idle"
    notice(message)
  end
  local function decode(session)
    self.state = "transcribing"
    if not hs.json.write(session.speechConfig, session.configPath, false, true) then
      release(session, "无法创建听写任务")
      return
    end
    notice("正在转写…", 999)
    session.decoder = hs.task.new(options.python, function(code, out, err)
      if self.session ~= session then return end
      local text = (out or ""):gsub("^%s+", ""):gsub("%s+$", "")
      if code ~= 0 then
        local detail = (err or ""):match("[^\r\n]+") or "识别失败"
        release(session, detail)
      elseif text == "" then
        release(session, "未检测到清晰的人声")
      else
        local target = session.target
        local front = hs.application.frontmostApplication()
        release(session)
        if target and front and target:pid() == front:pid() then
          options.paste(text)
        else
          hs.pasteboard.setContents(text)
          notice("转写已复制，未向切换后的应用输入")
        end
      end
    end, { options.project .. "/core/transcribe.py", session.path, "--config", session.configPath })
    if not session.decoder or not session.decoder:start() then
      release(session, "无法启动语音识别")
      return
    end
    -- 识别程序卡住时自动放弃，避免听写键之后一直没反应。
    session.decodeTimer = hs.timer.doAfter(180, function()
      if self.session ~= session or self.state ~= "transcribing" then return end
      local decoder = session.decoder
      release(session, "语音识别超时，请重试")
      if decoder and decoder:isRunning() then decoder:terminate() end
    end)
  end

  function self:start(provisional)
    if self.state ~= "idle" then return false end
    local cfg = options.config()
    local name = ((cfg.speech or {}).microphone or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local device = name ~= "" and hs.audiodevice.findInputByName(name) or hs.audiodevice.defaultInputDevice()
    if not device or (name ~= "" and device:name() ~= name) then
      if not provisional then notice("找不到录音麦克风，请检查语音设置") end
      return false
    end
    hs.fs.mkdir(options.project .. "/recordings")
    serial = serial + 1
    local path = string.format("%s/recordings/dictation-%s-%d", options.project, tostring(hs.timer.absoluteTime()), serial)
    local session = { path = path .. ".wav", configPath = path .. ".json",
      target = hs.application.frontmostApplication(), provisional = provisional }
    session.speechConfig = {models={speech=(cfg.models or {}).speech}, speech=cfg.speech,
      speech_language=cfg.speech_language, speech_dictionary=cfg.speech_dictionary}
    self.session, self.state = session, "starting"
    session.recorder = hs.task.new(options.ffmpeg, function(code, _, err)
      if self.session ~= session then
        if session.discarded then os.remove(session.path) end
        return
      end
      if self.state ~= "stopping" then
        release(session, not session.provisional and "录音中断，请检查麦克风权限和输入设备" or nil)
        return
      end
      if session.watchdog then session.watchdog:stop(); session.watchdog = nil end
      local attr = hs.fs.attributes(session.path)
      if (code ~= 0 and code ~= 255) or not attr or attr.size <= 44 then
        release(session, "录音未完成，请重试")
        return
      end
      decode(session)
    end, function() return true end, {
      "-hide_banner", "-loglevel", "error", "-nostats", "-y", "-f", "avfoundation",
      "-probesize", "32", "-analyzeduration", "10000", "-i", ":" .. device:name(),
      "-map_metadata", "-1", "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", "-flush_packets", "1", session.path,
    })
    if not session.recorder or not session.recorder:start() then
      release(session, not provisional and "无法启动录音" or nil)
      return false
    end
    if not provisional then notice("麦克风准备中…", 999) end
    local started = hs.timer.absoluteTime()
    session.readyTimer = hs.timer.doEvery(0.04, function()
      if self.session ~= session or self.state ~= "starting" then return end
      -- A metadata-free mono PCM WAV header is smaller than 512 bytes. Poll only
      -- during startup: the first flushed packet counts even on a silent mic.
      local attr = hs.fs.attributes(session.path)
      if attr and attr.size > 512 then
        session.readyTimer:stop(); session.readyTimer = nil
        self.state = "recording"
        if not session.provisional then notice("录音中，可以说话", 999) end
      elseif hs.timer.absoluteTime() - started > 12e9 then
        session.recorder:terminate()
        release(session, "麦克风没有送入音频，请检查输入设备和录音权限")
      end
    end)
    return true
  end

  function self:confirmPress(session)
    if self.session ~= session or not session.provisional then return false end
    session.provisional = false
    notice(self.state == "recording" and "录音中，可以说话" or "麦克风准备中…", 999)
    return true
  end

  function self:cancelPress(session)
    if self.session ~= session or not session.provisional then return end
    session.discarded = true
    release(session)
    session.recorder:terminate()
  end

  function self:stop()
    if self.state ~= "recording" and self.state ~= "starting" then return false end
    self.state = "stopping"
    local session = self.session
    if session.readyTimer then session.readyTimer:stop(); session.readyTimer = nil end
    notice("正在结束录音…", 999)
    session.recorder:setInput("q\n")
    -- SIGINT is only a fallback; the completion callback remains the decode gate.
    session.watchdog = hs.timer.doAfter(3, function()
      if self.session == session and self.state == "stopping" then session.recorder:interrupt() end
    end)
    return true
  end

  function self:toggle()
    if self.state == "recording" or self.state == "starting" then return self:stop() end
    if self.state == "idle" then return self:start() end
    return false
  end
  function self:dispose()
    local session = self.session
    if not session then return end
    session.discarded = true
    self.session, self.state = nil, "idle"
    if session.readyTimer then session.readyTimer:stop() end
    if session.watchdog then session.watchdog:stop() end
    if session.recorder then session.recorder:terminate() end
    if session.decoder then session.decoder:terminate() end
    os.remove(session.path)
    os.remove(session.configPath)
    notice(nil)
  end
  return self
end

return M
