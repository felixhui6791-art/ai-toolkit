local Panel = {}
Panel.__index = Panel

function Panel.new(options)
  return setmetatable({ options = options, generation = 0 }, Panel)
end

function Panel:config()
  local cfg = self.options.config()
  local data = { tools = {}, model = (cfg.models or {}).text, update = self.options.hasUpdate() }
  for _, id in ipairs({ "screenshot", "translate", "longshot", "record", "gif", "dictation", "polish", "summarize" }) do
    local tool = (cfg.tools or {})[id]
    if tool then table.insert(data.tools, { id = id, name = tool.name, icon = tool.icon or "•", hotkey = tool.hotkey, enabled = tool.enabled == true }) end
  end
  return data
end

function Panel:refresh()
  if self.view and self.ready and not self.capture then
    self.view:evaluateJavaScript("renderConfig(" .. hs.json.encode(self:config()) .. ")")
  end
end

function Panel:canQuit(app, entry)
  local protected = { ["org.hammerspoon.Hammerspoon"] = true, ["com.apple.finder"] = true,
    ["com.apple.dock"] = true, ["com.apple.systemuiserver"] = true, ["com.apple.loginwindow"] = true }
  return app and entry and type(entry.bundle) == "string" and entry.bundle ~= ""
    and not protected[entry.bundle] and type(entry.path) == "string"
    and app:isRunning() and app:kind() == 1
    and app:bundleID() == entry.bundle and app:path() == entry.path
end

function Panel:prepareApps(apps)
  self.appTargets = self.appTargets or {}
  for _, entry in ipairs(apps) do
    entry.id, entry.canQuit = entry.path, false
    if entry.bundle and entry.bundle ~= "" then
      local targets = {}
      for _, app in ipairs(hs.application.applicationsForBundleID(entry.bundle)) do
        if self:canQuit(app, entry) then table.insert(targets, app) end
      end
      if #targets > 0 then
        local pids = {}
        for _, app in ipairs(targets) do table.insert(pids, tostring(app:pid())) end
        table.sort(pids)
        entry.id = entry.path .. ":" .. table.concat(pids, ",")
        entry.canQuit = true
        self.appTargets[entry.id] = { entry = entry, apps = targets }
      end
    end
  end
end

function Panel:quitApp(id)
  if type(id) ~= "string" or not self.view then return end
  local target = (self.appTargets or {})[id]
  if not target then return end
  self:close(false)
  hs.timer.doAfter(0.2, function()
    -- Retain the observed application instances so a later restart cannot be quit by a stale click.
    for _, app in ipairs(target.apps) do
      if self:canQuit(app, target.entry) then
        app:activate()
        app:kill() -- Normal macOS quit, including the application's unsaved-document prompts.
      end
    end
  end)
end

function Panel:status()
  if not self.view or not self.ready or self.task or self.capture then return end
  local generation = self.generation
  local task
  task = hs.task.new("/usr/bin/python3", function(code, output)
    if self.task == task then self.task = nil end
    if not self.view or generation ~= self.generation or self.capture then return end
    local ok, data = pcall(hs.json.decode, output or "")
    if code ~= 0 or not ok or type(data) ~= "table" then data = { apps = {} } end
    self:prepareApps(data.apps or {})
    for _, app in ipairs(data.apps or {}) do
      if app.bundle and app.bundle ~= "" then
        local icon = hs.image.imageFromAppBundle(app.bundle)
        if icon then app.icon = icon:setSize({ w = 20, h = 20 }):encodeAsURLString() end
      end
    end
    self.view:evaluateJavaScript("renderStatus(" .. hs.json.encode(data) .. ")")
  end, { self.options.project .. "/ui/menu_status.py" })
  self.task = task
  if task then task:start() end
end

function Panel:volumeJS(name, data)
  if self.view and self.ready and not self.capture then
    self.view:evaluateJavaScript(name .. "(" .. hs.json.encode(data) .. ")")
  end
end

function Panel:refreshVolumes()
  if not self.options.volumes or not self.view or not self.ready then return end
  if self.capture or self.volumeTask then self.volumesDirty = true; return end
  self.volumesDirty = nil
  local task
  task = self.options.volumes.task(function(data)
    if self.volumeTask ~= task then return end
    self.volumeTask = nil
    if self.volumesDirty then self:refreshVolumes(); return end
    self.volumeTargets = type(data.volumes) == "table" and data.volumes or {}
    local mounted, rows = hs.fs.volume.allVolumes() or {}, {}
    for path, volume in pairs(self.volumeTargets) do
      local info = mounted[path]
      if info then
        table.insert(rows, {id=path, name=info.NSURLVolumeLocalizedNameKey or volume.label,
          free=info.NSURLVolumeAvailableCapacityKey, total=info.NSURLVolumeTotalCapacityKey})
      end
    end
    table.sort(rows, function(a, b) return a.name:lower() < b.name:lower() end)
    self:volumeJS("renderVolumes", {rows=rows, busy=self.volumeEjecting == true})
  end)
  self.volumeTask = task
  if not task or not task:start() then self.volumeTask = nil end
end

function Panel:cancelVolumeReview()
  if not self.volumeReview then return end
  self.volumeReview = nil
  self:volumeJS("closeVolumeReview", {})
end

function Panel:volumeAction(body)
  if not self.options.volumes or self.capture or self.volumeEjecting then return end
  local action, targets = body.action, self.volumeTargets or {}
  if action == "volumeCancel" then
    if self.volumeReview and self.volumeReview.token == body.id then self.volumeReview = nil end
  elseif action == "volumeConfirm" then
    local review = self.volumeReview
    if not review or review.token ~= body.id then return end
    review.closeFiles = body.closeFiles == true
    self.volumeReview, self.volumeEjecting = nil, true
    self:volumeJS("setVolumeBusy", {busy=true})
    self.options.volumes.eject(review, function(data)
      self.volumeEjecting = nil
      self:volumeJS("setVolumeBusy", {busy=false})
      self:volumeJS("volumeFeedback", {text=data.ejected and ("已弹出 " .. review.volume.label) or data.error,
        ok=data.ejected == true})
      self:refreshVolumes()
    end)
  elseif type(body.id) == "string" and targets[body.id] then
    if action == "volumeOpen" and (hs.fs.volume.allVolumes() or {})[body.id] then
      self:close(true)
      hs.task.new("/usr/bin/open", nil, {body.id}):start()
    elseif action == "volumeReview" then
      local review, err = self.options.volumes.review(targets, body.id)
      if not review then self:volumeJS("volumeFeedback", {text=err}); return end
      self.volumeReview = review
      self:volumeJS("showVolumeReview", {token=review.token, name=review.volume.label, labels=review.labels, closeFiles=review.closeFiles})
    end
  end
end

function Panel:close(restore)
  self.generation = self.generation + 1
  self.capture = nil
  if self.poll then self.poll:stop(); self.poll = nil end
  if self.events then self.events:stop(); self.events = nil end
  if self.task then self.task:terminate(); self.task = nil end
  if self.volumeWatcher then self.volumeWatcher:stop(); self.volumeWatcher = nil end
  local volumeTask = self.volumeTask
  self.volumeTask, self.volumesDirty, self.volumeReview, self.volumeTargets = nil, nil, nil, nil
  if volumeTask then volumeTask:terminate() end
  local view = self.view
  self.view, self.ready, self.bridge, self.appTargets = nil, false, nil, nil
  if view then view:delete() end
  local app = self.previousApp
  self.previousApp = nil
  if restore and app then pcall(function() app:activate() end) end
end

function Panel:holdForCapture()
  local view = self.view
  if not view or not view:isVisible() then return end
  local token, frame = {}, view:frame()
  self.capture = token
  return frame, function(captured)
    if self.capture ~= token then return end
    self.capture = nil
    if captured then self:close(false)
    else
      self:refresh(); self:status()
      if self.volumesDirty then
        if not self.volumeReview then self:volumeJS("closeVolumeReview", {}) end
        self:refreshVolumes()
      end
    end
  end
end

function Panel:activate(action)
  local callback
  if type(action) ~= "string" then return end
  if action:sub(1, 5) == "tool:" then
    local tool = (self.options.config().tools or {})[action:sub(6)]
    if tool and tool.enabled then callback = self.options.toolAction(tool) end
  else
    callback = self.options.actions[action]
  end
  if not callback then return end
  self:close(true)
  -- Let the popover disappear and the original app regain focus before capture/paste.
  hs.timer.doAfter(0.2, callback)
end

function Panel:toggle()
  if self.view then self:close(true); return end
  self.previousApp = hs.application.frontmostApplication()
  local anchor = self.options.menu:frame()
  local screen = (anchor and hs.screen.find(anchor)) or hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local sf = screen:frame()
  local width, height = math.min(320, sf.w - 16), math.min(656, sf.h - 16)
  local x = anchor and anchor.x + anchor.w / 2 - width / 2 or sf.x + sf.w - width - 8
  local y = anchor and anchor.y + anchor.h + 5 or sf.y + 5
  local frame = { x = math.max(sf.x + 8, math.min(x, sf.x + sf.w - width - 8)),
    y = math.max(sf.y + 4, math.min(y, sf.y + sf.h - height - 8)), w = width, h = height }
  local file = io.open(self.options.project .. "/ui/menubar.html", "r")
  if not file then self.previousApp = nil; return end
  local html = file:read("*a"); file:close()
  if self.options.brand then html = self.options.brand:html(html) end
  self.bridge = hs.webview.usercontent.new("aiToolkitMenu"):setCallback(function(message)
    if self.view and type(message.body) == "table" then
      local action = message.body.action
      if action == "quitApp" then self:quitApp(message.body.id)
      elseif type(action) == "string" and action:sub(1, 6) == "volume" then self:volumeAction(message.body)
      else self:activate(action) end
    end
  end)
  local view = hs.webview.new(frame, {}, self.bridge)
    :windowStyle({ "borderless" }):allowTextEntry(true):closeOnEscape(false)
    :transparent(true):shadow(true)
    :level(hs.drawing.windowLevels.popUpMenu):windowTitle("嗷嗷小盒 · 快捷菜单")
  self.view = view
  view:behavior(hs.drawing.windowBehaviors.canJoinAllSpaces + hs.drawing.windowBehaviors.fullScreenAuxiliary)
  view:navigationCallback(function(action, current)
    if action == "didFinishNavigation" and self.view == current then
      self.ready = true; self:refresh(); self:status(); self:refreshVolumes()
    end
  end)
  view:windowCallback(function(action, current, state)
    if self.view ~= current then return end
    if action == "closing" or (not self.capture and action == "focusChange" and state == false) then self:close(false) end
  end)
  view:html(html):show():bringToFront(true)
  if self.options.volumes then
    self.volumeWatcher = hs.fs.volume.new(function(event)
      if event == hs.fs.volume.didMount or event == hs.fs.volume.didUnmount or event == hs.fs.volume.didRename then
        self:cancelVolumeReview()
        self:refreshVolumes()
      end
    end):start()
  end
  self.poll = hs.timer.doEvery(5, function() self:status() end)
  local types = hs.eventtap.event.types
  self.events = hs.eventtap.new({ types.leftMouseDown, types.rightMouseDown, types.keyDown }, function(event)
    if self.capture then return false end
    if event:getType() == types.keyDown then
      if event:getKeyCode() == 53 then
        if self.volumeReview then self:cancelVolumeReview() else self:close(true) end
        return true
      end
      return false
    end
    local point = event:location()
    local function contains(rect)
      return rect and point.x >= rect.x and point.x <= rect.x + rect.w and point.y >= rect.y and point.y <= rect.y + rect.h
    end
    if not contains(frame) and not contains(self.options.menu:frame()) then self:close(false) end
    return false
  end):start()
end

return Panel
