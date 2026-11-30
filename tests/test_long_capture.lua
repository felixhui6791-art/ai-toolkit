local f=assert(io.open("hammerspoon/long_capture.lua"))
local source=f:read("*a"); f:close()

local function fixture()
  local q={tasks={},timers={},files={},scrolls=0,alerts={},copies=0,keys={}}
  local function timer(delay,callback)
    local t={delay=delay,callback=callback,stop=function(self) self.stopped=true end}
    q.timers[#q.timers+1]=t; return t
  end
  local env=setmetatable({},{__index=_G})
  env.os={getenv=function() return "/fixture" end,date=function() return "test" end,
    remove=function(path) q.files[path]=nil; return true end,
    rename=function(a,b) q.files[b]=q.files[a];q.files[a]=nil;return true end}
  env.io={open=function() return {write=function(self) return self end,close=function() return true end} end}
  env.hs={
    timer={absoluteTime=function() return 1000 end,doAfter=timer,
      usleep=function() error("Blocking sleep") end},
    execute=function() error("Blocking process") end,
    task={new=function(path,callback,args)
      local t={path=path,args=args,callback=callback,
        start=function(self) self.started=true;return self end,
        terminate=function(self) self.terminated=true end}
      q.tasks[#q.tasks+1]=t;return t
    end},
    fs={mkdir=function() return true end,attributes=function(path) return q.files[path] end},
    mouse={absolutePosition=function() end},
    eventtap={scrollWheel=function() q.scrolls=q.scrolls+1 end,
      leftClick=function() error("Unexpected click") end},
    alert={closeAll=function() end,show=function(text) q.alerts[#q.alerts+1]=text end},
    hotkey={bind=function(_,key,callback)
      q.keys[key]=callback; return {delete=function() q.keys[key]=nil end}
    end},
    menubar={new=function() return {setTitle=function() end,setTooltip=function() end,
      setClickCallback=function() end,delete=function() end} end},
    image={imageFromPath=function() return {} end},
    pasteboard={writeObjects=function() q.copies=q.copies+1 end},
  }
  local module=assert(load(source,"@long_capture.lua","t",env))()
  local app=module.new("/fixture")
  function q.tick(delay)
    for i,t in ipairs(q.timers) do
      if not t.stopped and (not delay or t.delay==delay) then
        table.remove(q.timers,i);t.callback();return
      end
    end
    error("No pending timer "..tostring(delay))
  end
  function q.finish(task,code,out)
    task=task or q.tasks[#q.tasks]
    if (code or 0)==0 then
      if task.path=="/usr/sbin/screencapture" then q.files[task.args[#task.args]]=true end
      if task.path=="/fixture/screenshot/stitch" and task.args[1]~="--probe" then q.files[task.args[2]]=true end
    end
    task.callback(code or 0,out or "","")
  end
  function q.begin()
    assert(app:start({x=100,y=100,w=800,h=900},2))
    q.tick(0.15);q.finish();q.tick(0.08)
  end
  function q.toProbe()
    q.tick(0.018);q.tick(0.35);q.finish()
    assert(q.tasks[#q.tasks].args[1]=="--probe")
  end
  function q.saved()
    local task=q.tasks[#q.tasks]
    assert(task.path=="/fixture/screenshot/stitch" and task.args[1]~="--probe")
    local out=task.args[2]
    q.finish(task)
    local editor=q.tasks[#q.tasks]
    assert(q.files[out] and not app:active() and q.copies==1)
    assert(editor.path=="/usr/bin/open" and editor.args[#editor.args-1]=="--edit" and editor.args[#editor.args]==out)
    assert(not next(q.keys), "Stop keys must be removed after saving")
    local stitches=0
    for _,t in ipairs(q.tasks) do
      if t.path=="/fixture/screenshot/stitch" and t.args[1]~="--probe" then stitches=stitches+1 end
    end
    assert(stitches==1, "Repeated stop requests must save only once")
  end
  return app,q,module,env
end

local app,q,module=fixture()
assert(not module.validRegion({w=100,h=150},1))
assert(module.validRegion({w=100,h=150},2))
q.begin()
app:pause();app:pause()
assert(q.scrolls==1)
q.toProbe()
app:pause();app:pause()
q.finish(nil,0,"DIFF 1 SHIFT 400 STATE moved")
assert(app.session.count==1 and q.scrolls==2)
local pending=0;for _,t in ipairs(q.timers) do if not t.stopped then pending=pending+1 end end
assert(pending==1)
print("PASS: sparse motion accepted, pause/resume has one pipeline, no click or blocking calls")

app,q=fixture()
assert(app:start({x=0,y=0,w=800,h=900},2))
local oldTimer=q.timers[1]
q.tick(0.15)
local oldTask=q.tasks[#q.tasks]
local oldDir=app.session.dir
app:cancel();assert(oldTask.terminated and not app:active())
assert(app:start({x=0,y=0,w=800,h=900},2))
assert(app.session.dir~=oldDir)
local newSession=app.session
oldTimer.callback();q.finish(oldTask)
assert(app.session==newSession and q.scrolls==0 and #q.tasks==1)
print("PASS: cancel stops tasks/timers; stale callbacks cannot mutate a new session")

app,q=fixture();q.begin();q.toProbe()
app:finish()
q.finish(nil,0,"DIFF 30 SHIFT 200 STATE moved")
assert(app.session.stitching and app:active())
assert(not app:start({x=0,y=0,w=800,h=900},2))
local task=q.tasks[#q.tasks]
assert(task.args[1]==app.session.dir)
q.finish(task)
assert(not app:active() and q.copies==1 and not q.keys.escape)
print("PASS: finish waits for current frame and stays busy until stitch succeeds")

for _,key in ipairs({"escape","return","padenter"}) do
  app,q=fixture()
  assert(app:start({x=0,y=0,w=800,h=900},2))
  local stop=q.keys[key]
  stop();stop()
  assert(app.session.finishRequested and app:active())
  q.tick(0.15);q.finish()
  assert(app.session.stitching and q.scrolls==0)
  stop();q.saved()

  app,q=fixture();q.begin()
  stop=q.keys[key]
  stop();q.tick(0.018)
  assert(q.scrolls==1, "Stop must suppress the remaining automatic scroll")
  q.tick(0.35);q.finish()
  stop();q.finish(nil,0,"DIFF 30 SHIFT 100 STATE moved")
  assert(app.session.stitching and app.session.count==1 and app.session.total==100)
  stop();q.saved()
end
print("PASS: Escape, Return and keypad Enter save once, keep the last frame, and stop further scrolling")

app,q=fixture()
app:start({x=0,y=0,w=800,h=900},2);q.tick(0.15);q.finish()
app:pause();q.keys.escape()
q.finish();q.finish(nil,0,"DIFF 30 SHIFT 100 STATE moved")
assert(app.session.stitching and app.session.count==1 and q.scrolls==0)
q.saved()
print("PASS: stopping a paused capture includes its current visible frame")

local initFile=assert(io.open("hammerspoon/init.lua"))
local initSource=initFile:read("*a");initFile:close()
local captureSource=assert(initSource:match("(local function openCapture%(initial%).-)local bound ="))
for _,trigger in ipairs({"longshot","screenshot","record"}) do
  local env
  app,q,module,env=fixture()
  env.longCapture=app
  env.cfg={tools={}}
  env.shotLog=function() end
  env.gifBusy=function() return false end
  env.longValidRegion=module.validRegion
  local selections=0
  env.selectRegion=function(callback)
    selections=selections+1
    callback({x=0,y=0,w=800,h=900},{x=0,y=0,w=800,h=900},"longshot",
      {currentMode=function() return {scale=2} end})
  end
  local actions=assert(load(captureSource.."\nreturn {longshot=doLongShot,screenshot=doScreenshot,record=toggleRecord}",
    "@capture_entrypoints","t",env))()
  actions[trigger]()
  assert(app:active() and app.session.trigger==trigger and selections==1)
  if trigger=="longshot" then
    actions.screenshot()
    assert(not app.session.finishRequested and selections==1, "Unrelated tools must not stop long capture")
  end
  actions[trigger]();actions.longshot()
  assert(app.session.finishRequested and selections==1)
  q.tick(0.15);q.finish()
  actions[trigger]();q.saved()
end
print("PASS: the configured trigger stops and saves, including screenshot/record entry followed by Tab to long capture")

app,q=fixture();q.begin();q.toProbe()
q.finish(nil,0,"DIFF 2 SHIFT 0 STATE uncertain")
q.tick(0.5);q.finish();q.finish(nil,0,"DIFF 2 SHIFT 0 STATE uncertain")
assert(app.session.paused and not app.session.busy and not app.session.stitching)
assert(#q.alerts==1)
print("PASS: uncertain motion retries without scrolling, then pauses instead of truncating")

app,q=fixture()
app:start({x=0,y=0,w=800,h=900},2);q.tick(0.15);q.finish(nil,1)
assert(not app:active() and q.copies==0)
print("PASS: failed screen capture reports failure, never reports success or copies an image")
