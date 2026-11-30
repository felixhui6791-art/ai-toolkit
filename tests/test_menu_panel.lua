local Panel = dofile("hammerspoon/menu_panel.lua")
local events, delayed = {}, nil
hs = { timer = { doAfter = function(_, fn) delayed = fn end } }
local cfg = { tools = { screenshot = { name = "Screenshot", enabled = true }, record = { name = "Record", enabled = false } } }
local panel = Panel.new({ config = function() return cfg end, hasUpdate = function() return false end,
  toolAction = function(tool) return function() table.insert(events, tool.name) end end, actions = {} })
panel.view = { delete = function() table.insert(events, "hide") end }
panel.previousApp = { activate = function() table.insert(events, "restore") end }
panel.poll = { stop = function() table.insert(events, "stop polling") end }
panel.events = { stop = function() table.insert(events, "stop listener") end }
panel:activate("tool:screenshot")
assert(panel.view == nil and delayed ~= nil)
assert(table.concat(events, ",") == "stop polling,stop listener,hide,restore")
delayed()
assert(events[#events] == "Screenshot")
delayed = nil
panel:activate("tool:record")
panel:activate("tool:missing")
panel:activate("untrusted-action")
assert(delayed == nil)
local data = panel:config()
assert(#data.tools == 2 and data.tools[1].id == "screenshot" and data.tools[2].enabled == false)
print("PASS: menu dispatch restores source app after closing; disabled/unknown actions rejected; settings preserved")

local frame = { x=120, y=35, w=320, h=624 }
local hidden = 0
panel.view = { isVisible = function() return true end, frame = function() return frame end,
  delete = function() hidden = hidden + 1 end }
local bounds, cancelCapture = panel:holdForCapture()
assert(bounds == frame and panel.capture and hidden == 0)
cancelCapture(false)
assert(panel.view and not panel.capture and hidden == 0)
local _, oldRelease = panel:holdForCapture()
local _, release = panel:holdForCapture()
oldRelease(true)
assert(panel.view and panel.capture and hidden == 0)
release(true)
assert(not panel.view and not panel.capture and hidden == 1)
assert(panel:holdForCapture() == nil)
print("PASS: capture holds the popup until success and cancellation leaves it open")

local device = {path="/Volumes/USB", label="USB"}
local ejections, finishEject, lastVolumeEvent = 0
panel.options.volumes = {
  review = function(targets, path)
    assert(targets[path] == device)
    return {token="one-time", volume=device, paths={path}, labels={"USB"}}
  end,
  eject = function(review, callback)
    assert(review.volume == device and review.closeFiles == true)
    ejections, finishEject = ejections + 1, callback
  end,
}
panel.volumeTargets = {[device.path]=device}
panel.volumeJS = function(_, name) lastVolumeEvent = name end
panel:volumeAction({action="volumeReview",id="/"})
assert(not panel.volumeReview)
panel:volumeAction({action="volumeReview",id=device.path})
assert(lastVolumeEvent == "showVolumeReview" and ejections == 0)
panel:volumeAction({action="volumeCancel",id="one-time"})
panel:volumeAction({action="volumeConfirm",id="one-time"})
assert(ejections == 0)
panel:volumeAction({action="volumeReview",id=device.path})
panel:volumeAction({action="volumeConfirm",id="one-time",closeFiles=true})
panel:volumeAction({action="volumeConfirm",id="one-time"})
assert(ejections == 1 and panel.volumeEjecting)
finishEject({ejected=true})
assert(not panel.volumeEjecting and lastVolumeEvent == "volumeFeedback")
panel.options.volumes, panel.volumeJS, panel.volumeTargets = nil, nil, nil
print("PASS: only confirmed external disks can be ejected from the popup")

local running = {}
hs.application = { applicationsForBundleID = function(bundle) return running[bundle] or {} end }
local function application(bundle, path, pid, kind)
  return { live = true, bundle = bundle, location = path,
    isRunning = function(self) return self.live end,
    kind = function() return kind or 1 end,
    bundleID = function(self) return self.bundle end,
    path = function(self) return self.location end,
    pid = function() return pid end,
    activate = function() table.insert(events, "activate:" .. pid) end,
    kill = function() table.insert(events, "quit:" .. pid) end,
    kill9 = function() error("must never force quit") end }
end
local function entry(bundle, path)
  return { bundle = bundle, path = path, name = bundle, bytes = 1024 }
end
local function openPanel()
  events, delayed = {}, nil
  panel.view = { delete = function() table.insert(events, "hide") end }
end
local app = application("test.browser", "/Applications/Browser.app", 101)
running["test.browser"] = { app, application("test.browser", "/Elsewhere/Browser.app", 102),
  application("test.browser", "/Applications/Browser.app/Contents/Helper.app", 103, 0) }
local item = entry("test.browser", app:path())
openPanel()
panel:prepareApps({ item })
assert(item.canQuit and item.id:find("101", 1, true))
panel:quitApp("not-listed")
panel:quitApp({})
assert(panel.view and delayed == nil)
panel:quitApp(item.id)
assert(panel.view == nil and panel.appTargets == nil and table.concat(events, ",") == "hide")
delayed()
assert(table.concat(events, ",") == "hide,activate:101,quit:101")
print("PASS: quits only the selected app instance, after hiding the panel, without force termination")

openPanel()
local protected = entry("com.apple.finder", "/System/Library/CoreServices/Finder.app")
running[protected.bundle] = { application(protected.bundle, protected.path, 200) }
local host = entry("org.hammerspoon.Hammerspoon", "/Applications/Hammerspoon.app")
running[host.bundle] = { application(host.bundle, host.path, 201) }
local helper = entry("test.helper", "/Applications/Helper.app")
running[helper.bundle] = { application(helper.bundle, helper.path, 202, 0) }
local mismatch = entry("test.browser", "/Applications/NotBrowser.app")
local missing = entry("", "/Applications/Unknown.app")
panel:prepareApps({ protected, host, helper, mismatch, missing })
for _, blocked in ipairs({ protected, host, helper, mismatch, missing }) do
  assert(not blocked.canQuit)
  panel:quitApp(blocked.id)
end
assert(panel.view and delayed == nil)
print("PASS: protects Finder, toolkit, background helpers, missing identities, and wrong paths")

openPanel()
panel:prepareApps({ item })
local oldID = item.id
app.live = false
local restarted = application("test.browser", "/Applications/Browser.app", 301)
running["test.browser"] = { restarted }
local newItem = entry("test.browser", restarted:path())
panel:prepareApps({ newItem })
assert(newItem.id ~= oldID)
panel:quitApp(oldID)
delayed()
assert(table.concat(events, ",") == "hide")
print("PASS: a stale click cannot close a restarted application")

openPanel()
panel:prepareApps({ newItem })
panel:prepareApps({})
panel:quitApp(newItem.id)
delayed()
assert(table.concat(events, ",") == "hide,activate:301,quit:301")
print("PASS: displayed app remains actionable when polling changes the top-five ranking")

openPanel()
panel:prepareApps({ newItem })
panel:quitApp(newItem.id)
restarted.live = false
delayed()
assert(table.concat(events, ",") == "hide")
print("PASS: application identity is revalidated after the close delay")
