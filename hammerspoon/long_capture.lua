local M = {}

function M.validRegion(region, scale)
  return region and not region.full and region.w >= 80 and region.h >= 150
    and region.h * (scale or 2) >= 300
end

function M.new(project)
  local self = {session=nil, serial=0}
  local advance, captureStep, stitch

  local function alive(s) return self.session == s and not s.closed end
  local function status(s, text) if s.menu then s.menu:setTitle(text) end end
  local function frame(s, n) return string.format("%s/frame_%04d.tiff", s.dir, n) end
  local function stopTimer(s)
    if s.timer then s.timer:stop(); s.timer=nil end
  end
  local function schedule(s, delay, callback)
    stopTimer(s)
    s.timer = hs.timer.doAfter(delay, function()
      if not alive(s) then return end
      s.timer=nil
      callback()
    end)
  end
  local function close(s)
    if not alive(s) then return end
    s.closed=true
    stopTimer(s)
    if s.task then s.task:terminate(); s.task=nil end
    for _, key in ipairs(s.keys or {}) do key:delete() end
    if s.menu then s.menu:delete(); s.menu=nil end
    self.session=nil
    -- A cancelled capture can still be exiting; its directory is never reused.
    hs.timer.doAfter(1, function()
      hs.task.new("/bin/rm", nil, {"-rf", s.dir}):start()
    end)
  end
  local function fail(s, message, detail)
    if not alive(s) then return end
    close(s)
    hs.alert.show(message, 3)
    if detail and detail ~= "" then print("[长截图] " .. detail) end
  end
  local function run(s, path, args, callback)
    if not alive(s) then return end
    local task
    task = hs.task.new(path, function(code, out, err)
      if not alive(s) or s.task ~= task then return end
      s.task=nil
      callback(code, out or "", err or "")
    end, args)
    s.task=task
    if not task or not task:start() then fail(s, "长截图任务启动失败，请重试") end
  end
  local function capture(s, path, callback)
    hs.alert.closeAll(0)
    local r=s.region
    run(s, "/usr/sbin/screencapture", {"-x", "-t", "tiff", "-o",
      string.format("-R%d,%d,%d,%d", r.x,r.y,r.w,r.h), path}, function(code, _, err)
      if code ~= 0 or not hs.fs.attributes(path) then
        fail(s, "截取失败，请检查屏幕录制权限后重试", err)
      else callback() end
    end)
  end
  local function probe(s, path, callback)
    run(s, project .. "/screenshot/stitch", {"--probe", frame(s,s.count), path,
      tostring(s.expected)}, function(code, out, err)
      local delta=tonumber(out:match("SHIFT%s+(%d+)"))
      local state=out:match("STATE%s+(%a+)")
      if code ~= 0 or not delta or not state then
        fail(s, "无法分析长截图，请重试", err ~= "" and err or out)
      else callback(delta, state) end
    end)
  end
  local function append(s, path, delta)
    local file=io.open(s.dir .. "/deltas.txt", "a")
    if not file then fail(s, "无法保存长截图，请检查磁盘空间"); return false end
    local written=file:write(tostring(delta) .. "\n")
    local closed=file:close()
    if not written or not closed or not os.rename(path,frame(s,s.count+1)) then
      fail(s, "无法保存长截图，请检查磁盘空间"); return false
    end
    s.count=s.count+1
    s.total=s.total+delta
    s.expected=math.floor(s.total/s.count)
    return true
  end

  stitch=function(s)
    if not alive(s) or s.stitching then return end
    s.stitching=true; s.busy=true
    stopTimer(s)
    status(s, "拼接中")
    local dir=os.getenv("HOME") .. "/Pictures/截图收集"
    hs.fs.mkdir(dir)
    local out=dir .. "/长截图_" .. os.date("%Y%m%d_%H%M%S") .. "_" .. s.id .. ".png"
    run(s, project .. "/screenshot/stitch", {s.dir,out,tostring(s.expected)}, function(code, _, err)
      if code ~= 0 or not hs.fs.attributes(out) then
        fail(s, "拼接未完成，请检查磁盘空间后重试", err); return
      end
      local img=hs.image.imageFromPath(out)
      if not img then fail(s, "无法读取拼接结果，请重试"); return end
      hs.pasteboard.writeObjects(img)
      close(s)
      hs.task.new("/usr/bin/open", nil, {"-n",project .. "/screenshot/AIShot.app","--args","--edit",out}):start()
      hs.alert.show("长截图已保存并复制", 2)
    end)
  end

  local function completeStep(s)
    s.busy=false
    status(s, s.paused and "长截图已暂停" or string.format("长截图 %d",s.count+1))
    if s.finishRequested then stitch(s)
    elseif not s.paused then schedule(s,0.08,function() advance(s) end) end
  end

  captureStep=function(s, retry)
    local nextPath=s.dir .. "/next.tiff"
    capture(s,nextPath,function()
      probe(s,nextPath,function(delta,state)
        if state == "moved" and delta >= 4 then
          if not append(s,nextPath,delta) then return end
          s.still=0
          if s.count >= s.maxFrames and not s.finishRequested then
            s.paused=true; s.limitReached=true
            hs.alert.show("本次长图较大，已暂停。按回车保存，剩余内容可另截一张", 4)
          end
        elseif state == "still" then
          os.remove(nextPath)
          s.still=s.still+1
          if s.still >= 3 then s.finishRequested=true end
        elseif not retry and not s.finishRequested then
          schedule(s,0.5,function() captureStep(s,true) end)
          return
        else
          os.remove(nextPath)
          s.paused=true
          if not s.finishRequested then
            hs.alert.show("无法确认滚动位置，已暂停。可调整位置后继续，或按回车完成", 4)
          end
        end
        completeStep(s)
      end)
    end)
  end

  advance=function(s)
    if not alive(s) or s.busy or s.paused or s.stitching then return end
    s.busy=true
    if s.finishRequested then captureStep(s,false); return end
    hs.mouse.absolutePosition({x=s.region.x+s.region.w/2,y=s.region.y+s.region.h/2})
    hs.eventtap.scrollWheel({0,-s.step},{},"pixel")
    schedule(s,0.018,function()
      if not s.finishRequested then hs.eventtap.scrollWheel({0,-s.step},{},"pixel") end
      schedule(s,0.35,function() captureStep(s,false) end)
    end)
  end

  function self:active() return self.session ~= nil end
  function self:dispose()
    if self.session then close(self.session) end
  end
  function self:cancel()
    local s=self.session
    if s then close(s); hs.alert.show("已取消长截图",1.5) end
  end
  function self:finish(trigger)
    local s=self.session
    if not s then return false end
    if trigger and trigger ~= "longshot" and trigger ~= s.trigger then return false end
    if s.stitching or s.finishRequested then return true end
    s.finishRequested=true
    if not s.busy then
      stopTimer(s)
      s.busy=true
      captureStep(s,false)
    end
    return true
  end
  function self:pause()
    local s=self.session
    if not s or s.stitching or s.finishRequested then return end
    if s.limitReached then return end
    s.paused=not s.paused
    status(s,s.paused and "长截图已暂停" or "长截图继续")
    if s.paused then
      if not s.busy then stopTimer(s) end
    elseif not s.busy then schedule(s,0.08,function() advance(s) end) end
  end
  function self:nudge(direction)
    local s=self.session
    if s and s.paused and not s.busy and not s.stitching then
      hs.eventtap.scrollWheel({0,direction*s.step},{},"pixel")
    end
  end
  function self:start(region, scale, trigger)
    if self:active() then return false end
    if not M.validRegion(region,scale) then hs.alert.show("选区过小，请增加选区高度",2); return false end
    self.serial=self.serial+1
    local id=string.format("%.0f_%d",hs.timer.absoluteTime(),self.serial)
    local s={id=id,dir=(os.getenv("TMPDIR") or "/tmp/") .. "aishot_long_" .. id,region=region,scale=scale or 2,trigger=trigger or "longshot",
      count=0,total=0,expected=0,still=0,busy=true,paused=false}
    if not hs.fs.mkdir(s.dir) then hs.alert.show("无法创建长截图临时目录",2); return false end
    self.session=s
    local h=region.h*s.scale
    local target=math.min(math.max(90,math.min(h*0.28,400)),math.max(48,h-280))
    s.step=math.max(15,math.floor(target/(2*s.scale)))
    s.maxFrames=math.max(24,math.min(320,math.ceil(90000/math.max(target,120))))
    s.keys={
      hs.hotkey.bind({},"escape",function() self:finish() end),
      hs.hotkey.bind({},"return",function() self:finish() end),
      hs.hotkey.bind({},"padenter",function() self:finish() end),
      hs.hotkey.bind({},"space",function() self:pause() end),
      hs.hotkey.bind({},"up",function() self:nudge(1) end),
      hs.hotkey.bind({},"down",function() self:nudge(-1) end),
    }
    s.menu=hs.menubar.new()
    if s.menu then
      s.menu:setTitle("长截图 1")
      s.menu:setTooltip("点击完成长截图")
      s.menu:setClickCallback(function() self:finish() end)
    end
    -- Scroll events follow the pointer without activating a button underneath it.
    hs.mouse.absolutePosition({x=region.x+region.w/2,y=region.y+region.h/2})
    schedule(s,0.15,function()
      capture(s,frame(s,0),function() completeStep(s) end)
    end)
    return true
  end
  return self
end

return M
