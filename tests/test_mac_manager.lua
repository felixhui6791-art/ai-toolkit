local Manager = dofile("hammerspoon/mac_manager.lua")
local events, request, quit = {}, nil, 0
local app = { activate=function() end, kill=function() quit = quit+1 end }
hs = {
  host={uuid=function() return "review-token" end},
  fs={pathToAbsolute=function(path) return path end},
  dialog={chooseFileOrFolder=function() return {["1"]="/fixture"} end},
  application={applicationsForBundleID=function() return {} end},
}
local manager = Manager.new(".", {canQuit=function(_, _, row) return row.live end})
manager.view, manager.ready = {}, true
manager.send = function(_, event, data) events[#events+1] = {event, data} end
manager.scan = function() end
manager.context = function() end
manager.startMemoryMonitor = function() end
manager.stopMemoryMonitor = function() end
local complete
manager.task = function(_, args, payload, callback)
  request, complete = {args, payload}, callback
  return { start=function() return true end, terminate=function() end }
end
manager:setMode("duplicates")
manager:chooseScope()
assert(manager:scope() == "/fixture")
manager.rows = {
  ["1"]={name="one",path="/fixture/one",group=1,movable=true},
  ["2"]={name="two",path="/fixture/two",group=1,movable=true},
  ["3"]={name="protected",path="/fixture/protected",group=2,movable=false},
}
local revision = manager.revision
manager:prepareReview({revision=revision-1, ids={"1"}})
manager:prepareReview({revision=revision, ids={"3"}})
manager:prepareReview({revision=revision, ids={"1","2"}})
assert(manager.review == nil and events[#events][1] == "notice")
manager:prepareReview({revision=revision, ids={"1"}})
assert(manager.review and #manager.review.keepers == 1)
manager:commit("invalid")
assert(request == nil)
manager:message({action="dismissReview",token="review-token"})
manager:commit("review-token")
assert(request == nil)
manager:prepareReview({revision=revision, ids={"1"}})
manager:commit("review-token")
assert(request[1][1] == "trash" and request[2].scope == "/fixture" and #request[2].rows == 1)
assert(manager.review == nil and manager.rows["1"] == nil)
print("PASS: folder selection, stale revisions, protected rows, duplicate keepers, and single-use confirmation")

manager.actionTask = nil
manager:setMode("memory")
manager.rows["1"] = { name="test", path="/fixture/Test.app", instances={app}, movable=true, live=false }
manager:prepareReview({revision=manager.revision, ids={"1"}})
manager:commit("review-token")
assert(quit == 0)
manager.rows["1"] = { name="test", path="/fixture/Test.app", instances={app}, movable=true, live=true }
manager:prepareReview({revision=manager.revision, ids={"1"}})
manager:commit("review-token")
assert(quit == 1)
print("PASS: normal quit is requested only for the same still-running application")

manager.scan = function() error("navigation must not start a scan") end
manager:setMode("disk")
manager.diskSnapshot, manager.diskReady = "/fixture/index.sqlite", true
manager.diskNodes = { ["/"]=1, ["/Applications"]=2, ["/Users"]=3, ["/Users/home/inside"]=5 }
manager:goDisk("/Applications")
assert(manager:scope() == "/Applications" and manager.diskIndex == 2)
assert(table.concat(request[1], ",") == "diskPage,/fixture/index.sqlite,2,0")
manager:message({action="diskBack"})
assert(manager:scope() == "/" and manager.diskIndex == 1 and request[1][3] == "1")
manager:message({action="diskForward"})
assert(manager:scope() == "/Applications" and request[1][3] == "2")
manager:message({action="diskBack"})
manager:goDisk("/Users")
assert(#manager.diskHistory == 2 and manager.diskHistory[2] == "/Users")

complete({rows={}})
manager.rows["1"] = { name="home", path="/Users/home", drill=true, bytes=16, folders=1, files=0, node=4 }
manager:message({action="diskPreview",id="1",revision=manager.revision})
assert(table.concat(request[1], ",") == "diskPage,/fixture/index.sqlite,4,0,36")
complete({rows={{ name="inside", path="/Users/home/inside", drill=true, bytes=16, node=5 }}})
assert(manager.previewRows["5"].path == "/Users/home/inside")
manager:message({action="drill",id="5",parent="invalid",revision=manager.revision})
assert(manager:scope() == "/Users")
manager:message({action="drill",id="5",parent="1",revision=manager.revision})
assert(manager:scope() == "/Users/home/inside" and manager.previewRows == nil)
assert(request[1][1] == "diskPage" and request[1][3] == "5")
complete({rows={},nextOffset=400})
manager:message({action="diskMore",revision=manager.revision})
assert(table.concat(request[1], ",") == "diskPage,/fixture/index.sqlite,5,400")
print("PASS: disk preview, navigation, history and pagination only query the snapshot")

local opened
hs.host.operatingSystemVersion = function() return { major=27 } end
hs.task = { new=function(command, _, args)
  assert(command == "/usr/bin/open" and #args == 1)
  return { start=function() opened=args[1]; return true end }
end }
manager.scan = function() end
manager:setMode("memory")
manager:message({action="diskPermissionSettings"})
assert(opened == nil)
manager:setMode("disk")
manager:message({action="diskPermissionSettings"})
assert(opened == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")
print("PASS: the disk permission button only opens the macOS settings pane")

manager.scan = Manager.scan
hs.execute = function(cmd)
  assert(cmd == "/usr/bin/mktemp -d -t ai-toolkit-disk")
  return "/fixture/new-index\n", true
end
manager:message({action="scan"})
assert(table.concat(request[1], ",") == "diskScan,/,/fixture/new-index/index.sqlite")
manager:message({action="cancelScan"})
assert(manager.scanTask == nil and manager.diskSnapshot == nil)
print("PASS: explicit rescan starts at the selected root and cancellation discards the index")

local saved, dark
hs.settings = { set=function(key, value) assert(key == "aiToolkit.macManager.theme"); saved = value end }
manager.view.darkMode = function(_, value) dark = value end
manager:message({action="appearance", theme="invalid"})
assert(saved == nil and dark == nil)
manager:message({action="appearance", theme="white"})
assert(saved == "white" and dark == false and events[#events][1] == "appearance")
manager:message({action="appearance", theme="gray"})
assert(saved == "gray" and dark == true and events[#events][2].theme == "gray")
print("PASS: only supported Mac Manager themes are stored and applied")
local closePref
hs.settings.get = function(key) assert(key == "aiToolkit.volumes.closeBeforeEject"); return closePref end
hs.settings.set = function(key, value) assert(key == "aiToolkit.volumes.closeBeforeEject"); closePref = value end

manager:stopScan()
manager.scan = function() end
hs.fs.volume = { allVolumes=function() return {
  ["/"]={NSURLVolumeLocalizedNameKey="Startup"},
  ["/Volumes/External"]={NSURLVolumeNameKey="External"},
  ["/System/Volumes/Data"]={NSURLVolumeNameKey="Internal"},
} end }
manager:message({action="diskVolume", path="/System/Volumes/Data"})
assert(manager:scope() == "/")
manager:message({action="diskVolume", path="/Volumes/External"})
local location = manager:diskLocation()
assert(manager:scope() == "/Volumes/External" and location.label == "External")
assert(not location.back and not location.forward and #location.volumes == 2)
manager:message({action="diskVolume", path="/"})
assert(manager:scope() == "/" and manager:diskLocation().label == "Startup")
print("PASS: disk targets are restricted to mounted volumes and reset browsing history")

manager:selectDiskRoot("/Volumes/External/subfolder")
assert(manager.diskMount == "/Volumes/External")
local selected = {path="/Volumes/External", label="External", disk="disk5", uuid="test-uuid"}
manager.externalVolumes = {
  [selected.path]=selected,
  ["/Volumes/Backup"]={path="/Volumes/Backup", label="Backup", disk="disk5"}
}
manager:message({action="reviewEject"})
assert(events[#events][1] == "diskEjectReview" and #events[#events][2].labels == 2)
assert(events[#events][2].closeFiles == false)
manager:message({action="dismissEject", token="review-token"})
assert(manager.ejectReview == nil)
local previous = request
manager:message({action="commitEject", token="review-token"})
assert(request == previous, "dismissing confirmation must not eject")
manager:message({action="reviewEject"})
manager:message({action="commitEject", token="review-token", closeFiles=true})
assert(request[1][1] == "ejectVolume" and request[2].volume == selected and #request[2].paths == 2)
assert(request[2].closeFiles and closePref == true)
complete({error="device busy"})
assert(manager:scope() == "/Volumes/External/subfolder" and events[#events][2].message == "device busy")
manager:message({action="reviewEject"})
assert(events[#events][2].closeFiles == true)
manager:message({action="commitEject", token="review-token"})
assert(request[2].closeFiles == false and closePref == false)
complete({ejected=true})
assert(manager:scope() == "/" and manager.externalVolumes[selected.path] == nil)
manager:message({action="reviewEject"})
assert(manager.ejectReview == nil, "the startup disk must not be ejectable")
print("PASS: eject confirmation is single-use and preserves state when macOS refuses")

local runTimer, terminated = nil, 0
hs.timer = {doAfter=function(_, run) runTimer=run; return {stop=function() end} end}
manager.task = function(_, args, payload, callback)
  request, complete = {args, payload}, callback
  return {start=function() return true end, terminate=function() terminated=terminated+1 end}
end
manager.diskReady, manager.diskSnapshot = true, "/fixture/index.sqlite"
manager.diskNodes[manager:scope()] = 1
manager.rows = { ["2"]={node=2,path="/fixture/a.txt",bytes=4}, ["3"]={node=3,path="/fixture/b.txt",bytes=8} }
local function analyze(slot, id, serial, rev, parent)
  manager:message({action="diskAnalyze",slot=slot,id=id,request=serial,revision=rev or manager.revision,parent=parent})
end
analyze("folder", nil, 1)
runTimer()
assert(request[1][3] == "folder" and request[2].node == 1)
local folderComplete = complete
analyze("file", "2", 2)
runTimer()
local stale = complete
analyze("file", "3", 3)
assert(terminated == 1)
runTimer()
local count = #events
stale({summary="old file"})
assert(#events == count)
analyze("file", "2", 4, manager.revision - 1)
analyze("file", "2", 4, nil, "invalid parent")
assert(request[2].node == 3)
folderComplete({summary="folder"})
assert(events[#events][2].slot == "folder" and events[#events][2].summary == "folder")
complete({summary="file"})
assert(events[#events][2].slot == "file" and events[#events][2].request == 3)
analyze("file", "3", 5)
assert(events[#events][2].summary == "file" and events[#events][2].request == 5)
analyze("file", "2", 6)
runTimer()
complete({error="offline"})
manager:message({action="diskAnalyzeRetry",slot="file",request=6,revision=manager.revision})
runTimer()
local pending = complete
manager:invalidate()
count = #events
pending({summary="wrong directory"})
assert(terminated == 2 and #events == count)
print("PASS: disk analysis keeps independent slots, rejects stale selections, caches and retries")

local webview = {}
for _, method in ipairs({"windowStyle", "windowTitle", "darkMode", "allowTextEntry", "allowNewWindows",
    "deleteOnClose", "navigationCallback", "windowCallback", "show"}) do
  webview[method] = function(self) return self end
end
function webview:hswindow() return nil end
function webview:policyCallback(callback) self.policy = callback; return self end
function webview:html(html) assert(html:find("Mac 管理", 1, true)); self.loaded = true; return self end
hs.settings.get = function() return "gray" end
hs.mouse = {getCurrentScreen=function() return {frame=function() return {x=0,y=0,w=1200,h=800} end} end}
hs.webview = {new=function() return webview end, usercontent={new=function()
  return {setCallback=function(self) return self end}
end}}
Manager.new("."):open("memory")
assert(webview.loaded)
local function allowed(url)
  return webview.policy("navigationAction", webview, {request={URL=url}})
end
assert(allowed("about:blank"))
assert(allowed({__luaSkinType="NSURL", url="about:blank"}))
assert(not allowed("https://example.com/"))
assert(not allowed({__luaSkinType="NSURL", url="https://example.com/"}))
assert(not allowed({}) and not allowed(nil))
print("PASS: inline Mac Manager HTML loads with both NSURL tables and strings; external URLs stay blocked")

local poll, pollStopped, callbacks, tasks = nil, 0, {}, {}
hs.timer.doEvery = function(seconds, callback)
  assert(seconds == 2); poll = callback
  return {stop=function() pollStopped = pollStopped + 1 end}
end
local monitor = Manager.new(".")
local visible = true
monitor.view, monitor.ready = {isVisible=function() return visible end}, true
monitor.rows = {preserved={name="selected application"}}
monitor.scan = function() error("periodic system metrics must not rescan apps or reset selection") end
monitor.context = function() end
monitor.refreshVolumes = function() end
monitor.send = function(_, event, data) events[#events+1] = {event, data} end
monitor.task = function(_, args, payload, callback)
  assert(#args == 1 and args[1] == "memoryStatus" and payload == nil)
  callbacks[#callbacks+1] = callback
  local task = {start=function() return true end, terminate=function() terminated=terminated+1 end}
  tasks[#tasks+1] = task
  return task
end
monitor:startMemoryMonitor()
monitor:startMemoryMonitor()
visible = false; poll(); assert(#tasks == 0)
visible = true; poll(); poll(); assert(#tasks == 1)
callbacks[1]({memory={total=100,used=70}})
assert(events[#events][1] == "memoryStats" and monitor.rows.preserved and monitor.revision == 0)
poll(); assert(#tasks == 2)
local eventCount = #events
monitor:setMode("disk")
callbacks[2]({memory={total=100,used=80}})
assert(#events == eventCount and pollStopped == 1 and monitor.memoryTask == nil and monitor.memoryPoll == nil)
print("PASS: live system memory polling is bounded, skips hidden windows, preserves rows, and stops on navigation")

manager.mode, manager.rows = "memory", {}
local readonly = manager:publicRows({{pid=123,name="model service",path="/usr/local/bin/ollama",bytes=4096,cpu=12}}, {}, true)
assert(readonly[1].id == "process:123" and readonly[1].pid == 123 and readonly[1].readOnly and not readonly[1].movable)
manager:prepareReview({revision=manager.revision,ids={"process:123"}})
assert(manager.review == nil)
local details = {{pid=42,name="main",bytes=4096,main=true}}
local parent = manager:publicRows({{name="app",path="/app",processes=details}}, {})
assert(parent[1].processes == details)
hs.application.runningApplications = function()
  return {
    {isRunning=function() return true end,kind=function() return 1 end,path=function() return '/Apps/Editor.app' end},
    {isRunning=function() return true end,kind=function() return 1 end,path=function() return '/Apps/Finder.app' end},
  }
end
hs.image = {imageFromAppBundle=function() return nil end}
local classified = manager:memoryRows({apps={
  {name='Editor',path='/Apps/Editor.app',bundle='',live=true,processes={{pid=10,main=true},{pid=11,ownerSource='parent'}}},
  {name='Finder',path='/Apps/Finder.app',bundle='',live=false},
  {name='BackgroundAgent',path='/Apps/Agent.app',bundle='',live=false},
}})
local byPath = {}; for _, row in ipairs(classified) do byPath[row.path] = row end
assert(#classified == 3 and byPath['/Apps/Editor.app'].movable)
assert(not byPath['/Apps/Finder.app'].movable and not byPath['/Apps/Agent.app'].movable)
local identity = manager:publicRows({{pid=11,app='/Apps/Editor.app',ppid=10,uid=501,ownerSource='parent',memoryClass='apps'}}, {}, true)[1]
assert(identity.app == '/Apps/Editor.app' and identity.ppid == 10 and identity.readOnly and not identity.movable)
assert(identity.ownerSource == 'parent' and identity.memoryClass == 'apps')
print('PASS: all application groups remain visible, only allowed regular apps can quit, process ownership stays read-only')
print("PASS: individual process details are read-only and cannot be used to quit or trash a process")

local cleaner = Manager.new(".")
local running = true
hs.application.applicationsForBundleID = function(bundle)
  return running and bundle == "com.google.Chrome" and {app} or {}
end
cleaner.mode, cleaner.view, cleaner.ready, cleaner.rows = "junk", {}, true, {}
cleaner.send = manager.send
cleaner.task = manager.task
local caches = {{name="Cache",path="/fixture/Cache",bundle="com.google.Chrome",movable=true,
  junkGroup="web",detail="browser cache"}, {name="report.ips",path="/fixture/report.ips",movable=true,junkGroup="system"}}
local published = cleaner:publicRows(caches, cleaner.rows)
assert(published[1].busy and not published[1].movable and published[1].junkGroup == "web" and published[1].detail == "browser cache")
assert(published[2].movable and not published[2].busy)
cleaner:prepareReview({revision=cleaner.revision,ids={"1"}})
assert(cleaner.review == nil)
running = false
cleaner:prepareReview({revision=cleaner.revision,ids={"1"}})
assert(cleaner.review ~= nil)
local previousRequest = request
running = true
cleaner:commit("review-token")
assert(cleaner.review == nil and request == previousRequest)
print("PASS: junk categories retain metadata and reject active caches both at review and confirmation")

running = false
cleaner.rows = {}
local allIds = {}
for index = 1, 505 do
  local id = tostring(index)
  cleaner.rows[id] = {name="cache-" .. id,path="/fixture/cache-" .. id,movable=true,bytes=4096}
  allIds[index] = id
end
cleaner:prepareReview({revision=cleaner.revision,ids=allIds})
assert(cleaner.review and #cleaner.review.rows == 505 and #events[#events][2].names == 505)
cleaner:message({action="dismissReview",token="review-token"})
assert(cleaner.review == nil)
cleaner.mode = "memory"
cleaner:prepareReview({revision=cleaner.revision,ids=allIds})
assert(cleaner.review == nil)
print("PASS: junk reviews accept all selected items without changing other tools' confirmation limits")

cleaner.mode = "junk"
local scanDone, scanProgress, stopped = nil, nil, false
cleaner.task = function(_, args, input, callback, progress)
  assert(args[1] == "scan" and args[2] == "junk" and input == nil and type(progress) == "function")
  scanDone, scanProgress = callback, progress
  return {start=function() return true end,terminate=function() stopped=true end}
end
cleaner:scan()
scanProgress({seen=200000,denied=2})
assert(events[#events][1] == "scanProgress" and events[#events][2].seen == 200000)
cleaner:message({action="cancelScan"})
assert(stopped and cleaner.scanTask == nil and events[#events][1] == "cancelled")
local beforeLate = #events
scanDone({rows={{name="late"}}})
scanProgress({seen=300000})
assert(#events == beforeLate)
print("PASS: unlimited junk scanning reports progress, stays cancellable, and ignores late results")

for _, mode in ipairs({"large", "duplicates", "apps", "privacy", "startup"}) do
  local scanner = Manager.new(".")
  scanner.mode, scanner.view, scanner.ready = mode, {}, true
  scanner.send = manager.send
  local done, progress
  scanner.task = function(_, args, _, callback, onProgress)
    assert(args[1] == "scan" and args[2] == mode and type(onProgress) == "function")
    done, progress = callback, onProgress
    return {start=function() return true end,terminate=function() end}
  end
  scanner:scan()
  progress({seen=200000,hashed=8*1024^3})
  assert(events[#events][1] == "scanProgress" and events[#events][2].hashed == 8*1024^3)
  local all = {}
  for index = 1, 505 do all[index] = {name="file-" .. index,path="/fixture/" .. index,bytes=4096} end
  done({rows=all,count=505,partial=false})
  assert(scanner.scanTask == nil and events[#events][1] == "results" and #events[#events][2].rows == 505)
end
print("PASS: every file scan forwards progress and all results without truncation")

local toggler = Manager.new(".")
toggler.mode, toggler.view, toggler.ready = "startup", {}, true
toggler.send = manager.send
local toggleRequest, toggleDone, rescans = nil, nil, 0
toggler.scan = function() rescans = rescans + 1 end
toggler.task = function(_, args, payload, callback)
  toggleRequest, toggleDone = {args, payload}, callback
  return {start=function() return true end, terminate=function() end}
end
toggler.rows = { ["1"]={name="a",enabled=true,editable=true}, ["2"]={name="b",enabled=false,editable=true},
  ["3"]={name="locked",enabled=true,editable=false} }
local rev = toggler.revision
toggler:message({action="startupToggle", ids={"1","3"}, enabled=false, revision=rev})
assert(toggleRequest == nil, "a protected row must reject the whole request")
toggler:message({action="startupToggle", ids={"1"}, enabled=false, revision=rev + 1})
assert(toggleRequest == nil, "a stale revision must be ignored")
toggler:message({action="startupToggle", ids={"1","2"}, enabled=false, revision=rev})
assert(toggleRequest[1][1] == "startup" and #toggleRequest[2].rows == 1 and toggleRequest[2].rows[1].name == "a")
assert(toggleRequest[2].enabled == false and toggler.actionTask ~= nil and toggler.revision == rev + 1)
toggleDone({results={{ok=true}}, enabled=false})
assert(toggler.actionTask == nil and rescans == 1 and events[#events][1] == "operation")
print("PASS: startup toggles only change editable rows of the current revision, then rescan")

local streamedFinish, streamedData
hs.task.new = function(command, finish, stream, args)
  assert(command == "/usr/bin/python3" and type(stream) == "function" and args[2] == "scan")
  streamedFinish, streamedData = finish, stream
  return {}
end
hs.json = {decode=function(value)
  if value == "progress" then return {seen=210000} end
  assert(#value == 140000)
  return {count=505}
end}
local transport = Manager.new(".")
local fullResult, fullProgress
for _, mode in ipairs({"junk", "large", "duplicates", "apps", "privacy", "startup"}) do
  fullResult, fullProgress = nil, nil
  transport:task({"scan",mode}, nil, function(data) fullResult=data end, function(data) fullProgress=data end)
  streamedData(nil,string.rep("x",70000),"progress\n")
  streamedData(nil,string.rep("y",70000),"")
  streamedFinish(0,"")
  assert(fullResult.count == 505 and fullProgress.seen == 210000)
end
print("PASS: every file scan streams large JSON payloads without truncation")
