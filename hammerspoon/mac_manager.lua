local Manager = {}
Manager.__index = Manager

local modes = { memory=true, junk=true, large=true, duplicates=true, apps=true, privacy=true, startup=true, disk=true }
local scoped = { large=true, duplicates=true, disk=true }
local home = os.getenv("HOME")
local appearanceKey = "aiToolkit.macManager.theme"
local closeBeforeEjectKey = "aiToolkit.volumes.closeBeforeEject"

function Manager.new(project, appPolicy, brand)
  return setmetatable({ project=project, appPolicy=appPolicy, brand=brand, revision=0, mode="memory", scopes={},
    diskRoot="/", diskHistory={"/"}, diskIndex=1, diskNodes={}, diskAnalysis={}, diskAnalysisCache={} }, Manager)
end

function Manager:send(event, data)
  if self.view and self.ready then
    self.view:evaluateJavaScript("receive(" .. hs.json.encode({ event=event, data=data }) .. ")")
  end
end

function Manager:invalidate()
  self:stopPreview()
  self:stopDiskAnalysis("folder")
  self:stopDiskAnalysis("file")
  local pageTask = self.pageTask
  self.pageTask = nil
  if pageTask then pageTask:terminate() end
  self.revision = self.revision + 1
  self.rows, self.review = {}, nil
end

function Manager:stopScan()
  local task = self.scanTask
  self.scanTask = nil
  if task then
    task:terminate()
    if self.mode == "disk" then self:clearDisk() end
  end
end

function Manager:scope()
  local preferred = self.scopes[self.mode] or (self.mode == "disk" and "/" or home .. "/Downloads")
  if self.mode == "disk" then return preferred end
  return hs.fs.pathToAbsolute(preferred) or preferred
end

function Manager:clearDisk()
  if self.diskSnapshot then os.remove(self.diskSnapshot) end
  if self.diskTemp then os.remove(self.diskTemp) end
  self.diskSnapshot, self.diskTemp, self.diskReady, self.diskNextOffset = nil, nil, nil, nil
  self.diskNodes = {}
  self.diskAnalysisCache = {}
end

function Manager:dispose()
  self:stopMemoryMonitor()
  self:stopScan()
  self:invalidate()
  self:clearDisk()
  if self.volumeWatcher then self.volumeWatcher:stop(); self.volumeWatcher = nil end
  local volumeTask = self.volumeTask
  self.volumeTask, self.externalVolumes, self.ejectReview, self.volumeRefreshPending = nil, nil, nil, nil
  if volumeTask then volumeTask:terminate() end
end

local function basename(path)
  return path:match("[^/]+$") or "启动磁盘"
end

function Manager:diskVolumes()
  local volumes = hs.fs.volume.allVolumes() or {}
  local function item(path)
    local info = volumes[path] or {}
    return {path=path, label=info.NSURLVolumeLocalizedNameKey or info.NSURLVolumeNameKey or basename(path),
      external=path ~= "/" and (self.externalVolumes or {})[path] ~= nil,
      total=info.NSURLVolumeTotalCapacityKey, free=info.NSURLVolumeAvailableCapacityKey}
  end
  local choices = {}
  for path in pairs(volumes) do
    if path:match("^/Volumes/[^/]+$") then table.insert(choices, item(path)) end
  end
  table.sort(choices, function(a, b) return a.label:lower() < b.label:lower() end)
  table.insert(choices, 1, item("/"))
  return choices
end

function Manager:findDiskMount(path)
  for _, volume in ipairs(self:diskVolumes()) do
    if volume.path ~= "/" and (path == volume.path or path:sub(1, #volume.path + 1) == volume.path .. "/") then
      return volume.path
    end
  end
end

function Manager:diskLocation()
  local path, root = self:scope(), self.diskRoot
  local volumes = self:diskVolumes()
  local label = basename(root)
  for _, volume in ipairs(volumes) do if volume.path == root then label = volume.label; break end end
  local labels, paths = {label}, {root}
  local relative = root == "/" and path:sub(2) or path:sub(#root+2)
  local current = root
  for part in relative:gmatch("[^/]+") do
    current = (current == "/" and "" or current) .. "/" .. part
    table.insert(labels, part)
    table.insert(paths, current)
  end
  self.diskCrumbs = paths
  return { labels=labels, label=labels[#labels], volumes=volumes, root=root, rootLabel=label, mount=self.diskMount,
    back=self.diskIndex > 1, forward=self.diskIndex < #self.diskHistory }
end

function Manager:context()
  self:send("context", { mode=self.mode, scope=scoped[self.mode] and self:scope() or nil,
    diskLocation=self.mode == "disk" and self:diskLocation() or nil,
    indexed=self.mode == "disk" and self.diskReady or false,
    trash=hs.fs.attributes("/usr/bin/trash") ~= nil, busy=self.actionTask ~= nil })
end

function Manager:setMode(mode)
  if not modes[mode] or self.actionTask then return end
  self:stopMemoryMonitor()
  self:stopScan()
  self:invalidate()
  self.ejectReview = nil
  self.mode = mode
  self:context()
  if mode == "memory" then self:scan(); self:startMemoryMonitor() end
  if mode == "startup" then self:scan() end
  if mode == "disk" and self.diskReady then self:loadDiskPage(self:scope()) end
  if mode == "disk" then self:refreshVolumes() end
end

function Manager:resetDiskRoot(path)
  self:clearDisk()
  self.scopes.disk = path
  self.diskRoot, self.diskHistory, self.diskIndex = path, {path}, 1
  self.diskMount = self:findDiskMount(path)
end

function Manager:selectDiskRoot(path)
  self:stopScan()
  self:resetDiskRoot(path)
  self:setMode("disk")
end

function Manager:chooseScope()
  if not scoped[self.mode] then return end
  local mode, view = self.mode, self.view
  local selected = hs.dialog.chooseFileOrFolder("选择扫描目录", self:scope(), false, true, false)
  local path = type(selected) == "table" and (selected["1"] or selected[1]) or nil
  path = path and hs.fs.pathToAbsolute(path)
  if not path or self.view ~= view or self.mode ~= mode then return end
  if mode == "disk" then
    self:selectDiskRoot(path)
  else
    self.scopes[mode] = path
    self:setMode(mode)
  end
end

function Manager:task(args, input, callback, progress)
  local streamed = progress ~= nil or args[1] == "diskPage" or args[1] == "scan"
    or (args[1] == "trash" and input and input.mode == "junk")
  table.insert(args, 1, self.project .. "/ui/mac_manager.py")
  local chunks, pending = {}, ""
  local function finish(code, out)
    local function decode()
      local ok, result = pcall(hs.json.decode, table.concat(chunks) .. (out or ""))
      return code == 0 and ok and type(result) == "table" and result or nil
    end
    local result = decode()
    if not result and streamed and code == 0 then
      -- A final streaming notification can follow the termination callback.
      hs.timer.doAfter(0.05, function() callback(decode() or {error="无法读取扫描结果，请重试。"}) end)
    else
      callback(result or {error="操作未完成，请重试。"})
    end
  end
  local task
  if streamed then
    task = hs.task.new("/usr/bin/python3", finish, function(_, out, err)
      if out and out ~= "" then table.insert(chunks, out) end
      if not progress then return true end
      pending = pending .. (err or "")
      while true do
        local line, rest = pending:match("^([^\n]*)\n(.*)$")
        if not line then break end
        pending = rest
        local ok, data = pcall(hs.json.decode, line)
        if ok and type(data) == "table" and type(data.seen) == "number" then progress(data) end
      end
      if #pending > 4096 then pending = "" end
      return true
    end, args)
  else
    task = hs.task.new("/usr/bin/python3", finish, args)
  end
  if task and input then task:setInput(hs.json.encode(input)) end
  return task
end

function Manager:refreshVolumes()
  if not self.view or not self.ready or not self.volumeWatcher or self.mode ~= "disk" then return end
  if self.volumeTask or self.actionTask then self.volumeRefreshPending = true; return end
  self.volumeRefreshPending = nil
  local task
  task = self:task({"listExternalVolumes"}, nil, function(data)
    if self.volumeTask ~= task then return end
    self.volumeTask = nil
    if self.volumeRefreshPending or self.actionTask then self:refreshVolumes(); return end
    self.externalVolumes = type(data.volumes) == "table" and data.volumes or {}
    if self.mode ~= "disk" then return end
    local choices, mounted = self:diskVolumes(), false
    for _, volume in ipairs(choices) do if volume.path == self.diskMount then mounted = true; break end end
    if self.diskMount and not mounted then
      self:selectDiskRoot("/")
      self:send("diskDeviceStatus", {message="所选磁盘已断开，已切回启动磁盘。"})
    else
      self:send("diskVolumes", {volumes=choices})
    end
  end)
  self.volumeTask = task
  if not task or not task:start() then self.volumeTask = nil end
end

function Manager:volumeReview(volumes, path)
  local volume = path and volumes[path]
  if not volume then return nil, "外接设备已断开，请重新选择。" end
  if self.scanTask or self.actionTask then return nil, "请先完成或取消 Mac 管理中的操作。" end
  local paths, labels, devices = {}, {}, {}
  for path, item in pairs(volumes) do
    if item.disk == volume.disk then
      table.insert(paths, path)
      table.insert(labels, item.label)
      devices[path] = item
    end
  end
  table.sort(paths)
  table.sort(labels)
  return {token=hs.host.uuid(), volume=volume, paths=paths, labels=labels, devices=devices,
    closeFiles=hs.settings.get(closeBeforeEjectKey) == true}
end

function Manager:requestEject()
  local review, err = self:volumeReview(self.externalVolumes or {}, self.diskMount)
  if not review then self:send("diskDeviceStatus", {message=err}); return end
  self.ejectReview = review
  self:send("diskEjectReview", {token=review.token, label=review.volume.label, labels=review.labels, closeFiles=review.closeFiles})
end

function Manager:performEject(review, callback)
  if self.scanTask or self.actionTask then
    callback({error="请先完成或取消 Mac 管理中的操作。"}); return
  end
  local task
  local function finish(data)
    if self.actionTask ~= task then return end
    self.actionTask = nil
    self:send("working", {active=false})
    if data.ejected then
      local selected = false
      for _, path in ipairs(review.paths) do
        if self.externalVolumes then self.externalVolumes[path] = nil end
        if path == self.diskMount then selected = true end
      end
      if selected and self.mode == "disk" then self:selectDiskRoot("/")
      elseif selected then self:resetDiskRoot("/")
      else self:refreshVolumes() end
    else
      self:refreshVolumes()
    end
    callback(data)
  end
  hs.settings.set(closeBeforeEjectKey, review.closeFiles == true)
  task = self:task({"ejectVolume"}, {volume=review.volume, paths=review.paths, devices=review.devices,
    closeFiles=review.closeFiles == true}, finish)
  self.actionTask = task
  self:send("working", {active=true})
  if not task or not task:start() then finish({error="无法启动弹出操作，请重试。"}) end
end

function Manager:ejectVolume(token, closeFiles)
  local review = self.ejectReview
  if not review or review.token ~= token or review.volume.path ~= self.diskMount then
    self:send("diskDeviceStatus", {message="设备状态已变化，请重新选择。"})
    return
  end
  self.ejectReview = nil
  review.closeFiles = closeFiles == true
  self:performEject(review, function(data)
    self:send("diskDeviceStatus", {
      message=data.ejected and ("已弹出 " .. review.volume.label .. "，现在可以拔出设备。") or data.error,
      ok=data.ejected == true
    })
  end)
end

function Manager:memoryRows(data)
  local samples, entries = {}, {}
  for _, row in ipairs(data.apps or {}) do
    row.instances = {}
    row.memoryClass, row.quitReason = "apps", "后台应用，不支持在此单独退出"
    samples[row.path], entries[row.path] = row, row
  end
  for _, app in ipairs(hs.application.runningApplications()) do
    local ok, path
    if app:isRunning() and app:kind() == 1 then ok, path = pcall(app.path, app) end
    if ok and path then
      local row = entries[path] or samples[path] or { name=app:name() or path, path=path, bundle=app:bundleID() or "" }
      if not entries[path] then
        row.instances = {}
        entries[path] = row
      end
      row.memoryClass, row.quitReason = "apps", "受保护应用"
      if self:canQuit(app, row) then table.insert(row.instances, app) end
    end
  end
  local rows = {}
  for _, row in pairs(entries) do
    row.movable = #row.instances > 0
    if row.movable then row.quitReason = "可请求正常退出，应用仍可提示保存" end
    if row.bundle ~= "" then
      local icon = hs.image.imageFromAppBundle(row.bundle)
      if icon then row.icon = icon:setSize({w=28,h=28}):encodeAsURLString() end
    end
    table.insert(rows, row)
  end
  table.sort(rows, function(a,b)
    if (a.bytes or 0) == (b.bytes or 0) then return a.path < b.path end
    return (a.bytes or 0) > (b.bytes or 0)
  end)
  return rows
end

function Manager:canQuit(app, row)
  local ok, allowed = pcall(self.appPolicy.canQuit, self.appPolicy, app, row)
  return ok and allowed
end

function Manager:startupIdentity(row, cache)
  local app = type(row.app) == "string" and row.app ~= "" and row.app or nil
  local key = app or row.path
  if cache[key] == nil then
    local name = row.appName
    local exists = app and hs.fs.attributes and hs.fs.attributes(app, "mode") == "directory"
    if exists and not row.appLabel and hs.fs.displayName then
      local display = hs.fs.displayName(app)
      if type(display) == "string" and display ~= "" then name = display:gsub("%.app$", "") end
    end
    local image = hs.image and hs.image.iconForFile and hs.image.iconForFile(exists and app or row.path)
    cache[key] = { icon=image and image:setSize({w=32,h=32}):encodeAsURLString() or false, name=name }
  end
  return cache[key].icon or nil, cache[key].name or row.appName
end

function Manager:publicRows(rows, bucket, preview)
  local result = {}
  local icons = {}
  for index, row in ipairs(rows) do
    local id = row.pid and ("process:" .. tostring(row.pid)) or tostring(row.node or index)
    bucket[id] = row
    if self.mode == "disk" and row.drill and row.node then self.diskNodes[row.path] = row.node end
    local busy = false
    if (self.mode == "apps" or self.mode == "privacy" or self.mode == "junk") and row.bundle and row.bundle ~= "" then
      busy = #(hs.application.applicationsForBundleID(row.bundle) or {}) > 0
    end
    local icon = row.icon
    if self.mode == "startup" then icon, row.appName = self:startupIdentity(row, icons) end
    if self.mode == "disk" and row.package and index <= 36 then
      local appIcon = hs.image.iconForFile(row.path)
      if appIcon then icon = appIcon:setSize({w=36,h=36}):encodeAsURLString() end
    end
    result[index] = { id=id, name=row.name, path=row.path, icon=icon, bytes=row.bytes, cpu=row.cpu,
      directory=row.directory, drill=row.drill, group=row.group, category=row.category,
      folders=row.folders, files=row.files, incomplete=row.incomplete,
      groupBytes=row.groupBytes, groupCPU=row.groupCPU, processCount=row.processCount, mainCount=row.mainCount,
      groupPartial=row.groupPartial, memoryMetric=row.memoryMetric,
      junkGroup=row.junkGroup, detail=row.detail,
      processes=row.processes, pid=row.pid, readOnly=row.pid ~= nil,
      app=row.app, ppid=row.ppid, uid=row.uid, main=row.main, ownerSource=row.ownerSource,
      memoryClass=row.memoryClass, quitReason=row.quitReason,
      enabled=row.enabled, editable=row.editable, movable=not preview and row.movable and not busy, busy=busy,
      kind=row.kind, label=row.label, location=row.location, reason=row.reason, app=row.app ~= "" and row.app or nil,
      appName=row.appName, program=row.program }
  end
  return result
end

function Manager:publish(data, append)
  local rows = self.mode == "memory" and self:memoryRows(data) or (data.rows or {})
  local result = self:publicRows(rows, self.rows)
  local processes = self.mode == "memory" and self:publicRows(data.processes or {}, {}, true) or nil
  if self.mode == "disk" then
    self.diskNextOffset = data.nextOffset
  end
  self:send(append and "diskMore" or "results", { rows=result, revision=self.revision, count=data.count or #result, folders=data.folders,
    bytes=data.bytes, memory=data.memory, disk=data.disk, scanned=data.scanned, partial=data.partial,
    skipped=data.skipped, denied=data.denied, nextOffset=data.nextOffset, processes=processes, loginError=data.loginError })
end

function Manager:stopMemoryMonitor()
  if self.memoryPoll then self.memoryPoll:stop(); self.memoryPoll = nil end
  local task = self.memoryTask
  self.memoryTask = nil
  if task then task:terminate() end
end

function Manager:startMemoryMonitor()
  if self.memoryPoll then return end
  self.memoryPoll = hs.timer.doEvery(2, function()
    if self.mode ~= "memory" or not self.ready or not self.view or not self.view:isVisible()
        or self.memoryTask or self.scanTask or self.actionTask then return end
    local view, task = self.view, nil
    task = self:task({"memoryStatus"}, nil, function(data)
      if self.memoryTask ~= task then return end
      self.memoryTask = nil
      if self.view == view and self.mode == "memory" then
        self:send("memoryStats", {memory=data.memory, error=data.error})
      end
    end)
    self.memoryTask = task
    if not task or not task:start() then
      self.memoryTask = nil
      self:send("memoryStats", {error="系统内存更新失败"})
    end
  end)
end

function Manager:scan()
  if not self.view or not self.ready or self.scanTask or self.actionTask then return end
  local disk, files = self.mode == "disk", self.mode ~= "memory"
  self:invalidate()
  local args = { "scan", self.mode }
  if scoped[self.mode] then args[3] = self:scope() end
  if disk then
    self:clearDisk()
    self.scopes.disk, self.diskHistory, self.diskIndex = self.diskRoot, {self.diskRoot}, 1
    self:context()
    local output, ok = hs.execute("/usr/bin/mktemp -d -t ai-toolkit-disk")
    if not ok then self:send("error", {message="无法创建磁盘索引。"}); return end
    self.diskTemp = output:gsub("\n$", "")
    self.diskSnapshot = self.diskTemp .. "/index.sqlite"
    args = {"diskScan", self.diskRoot, self.diskSnapshot}
  end
  self:send("scanning", {})
  local task
  task = self:task(args, nil, function(data)
    if self.scanTask ~= task then return end
    self.scanTask = nil
    if data.error then
      if disk then self:clearDisk() end
      self:send("error", { message=data.error, denied=data.denied })
      return
    end
    if disk then self.diskReady, self.diskNodes[self.diskRoot] = true, 1 end
    local ok, err = pcall(self.publish, self, data)
    if not ok then
      print("[Mac 管理] " .. tostring(err))
      self:invalidate()
      if disk then self:clearDisk() end
      self:send("error", { message="无法读取扫描结果，请重试。" })
    end
  end, files and function(data)
    if self.scanTask == task then self:send(disk and "diskProgress" or "scanProgress", data) end
  end or nil)
  self.scanTask = task
  if not task or not task:start() then
    self.scanTask = nil
    if disk then self:clearDisk() end
    self:send("error", { message="无法启动扫描。" })
  end
end

function Manager:stopPreview()
  local task = self.previewTask
  self.previewTask, self.previewParent, self.previewRows = nil, nil, nil
  if task then task:terminate() end
end

function Manager:previewDisk(id, row)
  if not self.diskReady or not row.node then return end
  self:stopPreview()
  self.previewParent, self.previewRows = id, {}
  local revision = self.revision
  local function publish(data)
    if self.revision ~= revision or self.previewParent ~= id then return end
    local rows = self:publicRows(data.rows or {}, self.previewRows, true)
    self:send("diskPreview", { parent=id, name=row.name, bytes=data.bytes, rows=rows, folders=data.folders,
      count=data.count, partial=data.partial, skipped=data.skipped, denied=data.denied, error=data.error })
  end
  self:send("diskPreview", { parent=id, name=row.name, loading=true })
  local task
  task = self:task({"diskPage", self.diskSnapshot, tostring(row.node), "0", "36"}, nil, function(data)
    if self.previewTask ~= task then return end
    self.previewTask = nil
    publish(data)
  end)
  self.previewTask = task
  if not task or not task:start() then
    self.previewTask = nil
    publish({error="无法读取目录。"})
  end
end

function Manager:loadDiskPage(path, offset, onDone)
  local node = self.diskReady and self.diskNodes[path]
  if not node or self.pageTask then return end
  local append = type(offset) == "number" and offset > 0
  local function done(data)
    if data.error then
      self:send("diskPageError", {message=data.error})
    else
      if not append then self.rows = {} end
      self:publish(data, append)
    end
    if onDone then onDone() end
  end
  local task
  task = self:task({"diskPage", self.diskSnapshot, tostring(node), tostring(offset or 0)}, nil, function(data)
    if self.pageTask ~= task then return end
    self.pageTask = nil
    done(data)
  end)
  self.pageTask = task
  if not task or not task:start() then
    self.pageTask = nil
    done({error="无法读取本次磁盘索引，请重新扫描。"})
  end
end

function Manager:goDisk(path, index)
  if not path or not self.diskReady or not self.diskNodes[path] then return end
  if not index then
    if self:scope() == path then return end
    for i = #self.diskHistory, self.diskIndex+1, -1 do self.diskHistory[i] = nil end
    table.insert(self.diskHistory, path)
    index = #self.diskHistory
  end
  self.diskIndex, self.scopes.disk = index, path
  self:invalidate()
  self:context()
  self:loadDiskPage(path)
end

function Manager:stopDiskAnalysis(slot)
  local job = self.diskAnalysis[slot]
  self.diskAnalysis[slot] = nil
  if not job then return end
  if job.timer then job.timer:stop() end
  if job.task then job.task:terminate() end
end

function Manager:analyzeDisk(slot, subject, request)
  self:stopDiskAnalysis(slot)
  local job = { subject=subject, request=request, revision=self.revision }
  self.diskAnalysis[slot] = job
  local cache, key = self.diskAnalysisCache, slot .. ":" .. tostring(subject.node)
  local function finish(data)
    if self.diskAnalysis[slot] ~= job or self.revision ~= job.revision then return end
    job.task = nil
    job.failed = data.error ~= nil
    if data.summary and not cache[key] then
      if #cache >= 120 then cache[table.remove(cache, 1)] = nil end
      table.insert(cache, key)
      cache[key] = data
    end
    self:send("diskAnalysis", {slot=slot, request=request, revision=job.revision,
      summary=data.summary, source=data.source, error=data.error})
  end
  if cache[key] then finish(cache[key]); return end
  job.timer = hs.timer.doAfter(0.2, function()
    if self.diskAnalysis[slot] ~= job then return end
    job.timer = nil
    job.task = self:task({"diskAnalyze", self.diskSnapshot, slot}, subject, finish)
    if not job.task or not job.task:start() then finish({error="无法启动模型分析，请重试。"}) end
  end)
end

function Manager:requestDiskAnalysis(body)
  if self.mode ~= "disk" or not self.diskReady or body.revision ~= self.revision
      or type(body.request) ~= "number" then return end
  local slot = body.slot
  if slot ~= "folder" and slot ~= "file" then return end
  if body.action == "diskAnalyzeRetry" then
    local job = self.diskAnalysis[slot]
    if job and job.failed and job.request == body.request then self:analyzeDisk(slot, job.subject, body.request) end
  elseif slot == "folder" then
    local node = self.diskNodes[self:scope()]
    if node then self:analyzeDisk(slot, {node=node}, body.request) end
  else
    local bucket = self.rows
    if body.parent then
      if body.parent ~= self.previewParent then return end
      bucket = self.previewRows
    end
    local row = bucket and type(body.id) == "string" and bucket[body.id]
    if row and row.node and not row.drill then
      self:analyzeDisk(slot, {node=row.node, path=row.path, bytes=row.bytes, signature=row.signature}, body.request)
    end
  end
end

function Manager:prepareReview(message)
  if message.revision ~= self.revision or type(message.ids) ~= "table"
      or #message.ids < 1 or (self.mode ~= "junk" and #message.ids > 30) then return end
  local rows, names, selected, keepers = {}, {}, {}, {}
  local total = 0
  for _, id in ipairs(message.ids) do
    local row = type(id) == "string" and self.rows[id]
    if not row or selected[id] or not row.movable or self.mode == "startup" then return end
    if (self.mode == "apps" or self.mode == "privacy" or self.mode == "junk") and row.bundle and row.bundle ~= ""
        and #hs.application.applicationsForBundleID(row.bundle) > 0 then
      self:send("notice", { message="请先退出正在使用的应用，再重新扫描。" })
      return
    end
    selected[id] = true
    table.insert(rows, row)
    table.insert(names, { name=row.name, path=self.mode ~= "memory" and row.path or nil })
    total = total + (row.bytes or 0)
  end
  if self.mode == "duplicates" then
    local affected, retained = {}, {}
    for _, row in ipairs(rows) do affected[row.group] = true end
    for id, row in pairs(self.rows) do
      if affected[row.group] and not selected[id] then
        retained[row.group] = true
        table.insert(keepers, row)
      end
    end
    for group in pairs(affected) do
      if not retained[group] then
        self:send("notice", { message="每组重复文件至少保留一份。" })
        return
      end
    end
  end
  local token = hs.host.uuid()
  self.review = { token=token, rows=rows, keepers=keepers, mode=self.mode }
  self:send("review", { token=token, names=names, bytes=total })
end

function Manager:commit(token)
  local review = self.review
  if not review or type(token) ~= "string" or token ~= review.token then return end
  self.review = nil
  if review.mode == "memory" then
    local apps = {}
    for _, row in ipairs(review.rows) do
      for _, app in ipairs(row.instances) do
        if self:canQuit(app, row) then table.insert(apps, app) end
      end
    end
    self:invalidate()
    if #apps == 1 then apps[1]:activate() end
    for _, app in ipairs(apps) do app:kill() end
    self:scan()
    self:send("notice", { message=#apps > 0 and "已请求正常退出。未保存内容仍由应用处理。" or "所选应用已退出。" })
    return
  end
  if review.mode == "apps" or review.mode == "privacy" or review.mode == "junk" then
    for _, row in ipairs(review.rows) do
      if row.bundle and row.bundle ~= "" and #hs.application.applicationsForBundleID(row.bundle) > 0 then
        self:send("notice", { message="所选应用正在运行，请先退出再重新扫描。" })
        return
      end
    end
  end
  local payload = { mode=review.mode, rows=review.rows, keepers=review.keepers, scope=self:scope() }
  if review.mode == "disk" then
    payload.index = self.diskSnapshot
    self.diskAnalysisCache = {}
  end
  self:invalidate()
  local task
  task = self:task({"trash"}, payload, function(data)
    if self.actionTask ~= task then return end
    self.actionTask = nil
    self:send("working", { active=false })
    if review.mode == "disk" then
      self:loadDiskPage(self:scope(), 0, function() self:send("operation", data) end)
      if self.volumeRefreshPending then self:refreshVolumes() end
    else
      self:scan()
      self:send("operation", data)
    end
  end)
  self.actionTask = task
  self:send("working", { active=true })
  if not task or not task:start() then
    self.actionTask = nil
    self:send("working", { active=false })
    self:send("error", { message="无法启动操作，请重新扫描。" })
  end
end

function Manager:toggleStartup(body)
  if self.mode ~= "startup" or body.revision ~= self.revision or type(body.ids) ~= "table"
      or #body.ids < 1 or #body.ids > 50 or type(body.enabled) ~= "boolean" then return end
  local rows, seen = {}, {}
  for _, id in ipairs(body.ids) do
    local row = type(id) == "string" and self.rows[id]
    if not row or seen[id] or not row.editable or type(row.enabled) ~= "boolean" then return end
    seen[id] = true
    if row.enabled ~= body.enabled then table.insert(rows, row) end
  end
  if #rows == 0 then return end
  self:invalidate()
  local task
  task = self:task({"startup"}, { rows=rows, enabled=body.enabled }, function(data)
    if self.actionTask ~= task then return end
    self.actionTask = nil
    self:send("working", { active=false })
    self:scan()
    self:send("operation", data)
  end)
  self.actionTask = task
  self:send("working", { active=true })
  if not task or not task:start() then
    self.actionTask = nil
    self:send("working", { active=false })
    self:send("error", { message="无法启动操作，请重新扫描。" })
  end
end

function Manager:message(body)
  if type(body) ~= "table" or not self.ready then return end
  local action = body.action
  if action == "appearance" then
    if body.theme == "gray" or body.theme == "white" then
      hs.settings.set(appearanceKey, body.theme)
      self.view:darkMode(body.theme == "gray")
      self:send("appearance", { theme=body.theme })
    end
    return
  end
  if action == "cancelScan" then
    if not self.scanTask then return end
    self:stopScan()
    self:invalidate()
    self:send("cancelled", {})
  end
  if self.actionTask then return end
  if action == "tab" then self:setMode(body.mode)
  elseif action == "scan" then self:scan()
  elseif action == "diskMore" and self.mode == "disk" and body.revision == self.revision
      and type(self.diskNextOffset) == "number" then
    self:loadDiskPage(self:scope(), self.diskNextOffset)
  elseif action == "scope" then self:chooseScope()
  elseif action == "diskVolume" and self.mode == "disk" and not self.scanTask then
    for _, volume in ipairs(self:diskVolumes()) do
      if volume.path == body.path and hs.fs.pathToAbsolute(volume.path) == volume.path then
        self:selectDiskRoot(volume.path)
        break
      end
    end
  elseif action == "reviewEject" and self.mode == "disk" then self:requestEject()
  elseif action == "commitEject" and self.mode == "disk" then self:ejectVolume(body.token, body.closeFiles)
  elseif action == "dismissEject" and self.ejectReview and body.token == self.ejectReview.token then self.ejectReview = nil
  elseif action == "openDiskVolume" and self.mode == "disk" and self.diskMount and not self.scanTask then
    for _, volume in ipairs(self:diskVolumes()) do
      if volume.path == self.diskMount and volume.external then
        hs.task.new("/usr/bin/open", nil, {volume.path}):start()
        break
      end
    end
  elseif action == "review" then self:prepareReview(body)
  elseif action == "dismissReview" and self.review and body.token == self.review.token then self.review = nil
  elseif action == "commit" then self:commit(body.token)
  elseif action == "startupToggle" then self:toggleStartup(body)
  elseif action == "automationSettings" and self.mode == "startup" then
    hs.urlevent.openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
  elseif action == "loginSettings" and self.mode == "startup" then
    hs.urlevent.openURL("x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
  elseif action == "monitor" and self.mode == "memory" then
    hs.application.launchOrFocusByBundleID("com.apple.ActivityMonitor")
  elseif action == "diskPermissionSettings" and self.mode == "disk" then
    local current = hs.host.operatingSystemVersion().major >= 13
    local pane = current and "com.apple.settings.PrivacySecurity.extension" or "com.apple.preference.security"
    hs.task.new("/usr/bin/open", nil, {"x-apple.systempreferences:" .. pane .. "?Privacy_AllFiles"}):start()
  elseif action == "diskOverview" and self.mode == "disk" then self:stopPreview()
  elseif action == "diskAnalyze" or action == "diskAnalyzeRetry" then self:requestDiskAnalysis(body)
  elseif (action == "reveal" or action == "drill" or action == "diskPreview") and body.revision == self.revision then
    local bucket = self.rows
    if body.parent then
      if self.mode ~= "disk" or body.parent ~= self.previewParent or action == "diskPreview" then return end
      bucket = self.previewRows
    end
    local row = bucket and type(body.id) == "string" and bucket[body.id]
    if not row then return end
    if action == "reveal" then
      if hs.fs.pathToAbsolute(row.path) ~= row.path then return end
      hs.task.new("/usr/bin/open", nil, {"-R", row.path}):start()
    elseif self.mode == "disk" and row.drill then
      if action == "diskPreview" then self:previewDisk(body.id, row)
      else self:goDisk(row.path) end
    end
  elseif self.mode == "disk" and (action == "diskBack" or action == "diskForward") then
    local index = self.diskIndex + (action == "diskBack" and -1 or 1)
    self:goDisk(self.diskHistory[index], index)
  elseif action == "diskCrumb" and self.mode == "disk" and type(body.index) == "number" then
    self:goDisk(self.diskCrumbs[body.index])
  end
end

local function focus(view)
  view:show()
  local window = view:hswindow()
  if window then window:focus() end
end

function Manager:open(mode)
  mode = modes[mode] and mode or "memory"
  if self.view then
    focus(self.view)
    if self.ready and self.mode ~= mode then self:setMode(mode) end
    return
  end
  local file = io.open(self.project .. "/ui/mac_manager.html", "r")
  if not file then hs.alert.show("找不到 Mac 管理界面"); return end
  local html = file:read("*a"); file:close()
  if self.brand then html = self.brand:html(html) end
  local theme = hs.settings.get(appearanceKey) == "white" and "white" or "gray"
  if theme == "white" then html = html:gsub('data%-theme="gray"', 'data-theme="white"', 1) end
  self.mode = mode
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local sf = screen:frame()
  local w, h = math.min(1040, sf.w - 40), math.min(670, sf.h - 50)
  local bridge
  bridge = hs.webview.usercontent.new("aiToolkitMac"):setCallback(function(message)
    if self.bridge == bridge then self:message(message.body) end
  end)
  local view = hs.webview.new({ x=sf.x+(sf.w-w)/2, y=sf.y+(sf.h-h)/2, w=w, h=h }, {}, bridge)
    :windowStyle({"titled", "closable", "resizable", "miniaturizable", "fullSizeContentView"})
    :windowTitle("Mac 管理")
    :darkMode(theme == "gray"):allowTextEntry(true):allowNewWindows(false):deleteOnClose(true)
  self.view, self.bridge = view, bridge
  view:policyCallback(function(action, _, detail)
    if action ~= "navigationAction" then return true end
    local url = detail and detail.request and detail.request.URL
    -- LuaSkin can return an NSURL table for the inline page's about:blank URL.
    if type(url) == "table" then url = url.url end
    return url == "about:blank"
  end)
  view:navigationCallback(function(action, current)
    if action == "didFinishNavigation" and self.view == current then
      self.ready = true
      if not self.volumeWatcher then
        self.volumeWatcher = hs.fs.volume.new(function(event)
          if event == hs.fs.volume.didMount or event == hs.fs.volume.didUnmount or event == hs.fs.volume.didRename then
            self.ejectReview = nil
            self:refreshVolumes()
          end
        end):start()
      end
      self:context()
      if self.mode == "memory" then self:scan(); self:startMemoryMonitor() end
      if self.mode == "startup" then self:scan() end
      if self.mode == "disk" then self:refreshVolumes() end
    end
  end)
  view:windowCallback(function(action, current)
    if action == "closing" and self.view == current then
      self:dispose()
      self.view, self.bridge, self.ready = nil, nil, false
    end
  end)
  view:html(html)
  focus(view)
end

return Manager
