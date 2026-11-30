local file = assert(io.open("hammerspoon/init.lua"))
local source = file:read("*a")
file:close()
assert(load(source, "@hammerspoon/init.lua"))
local code = assert(source:match("(local selTap, selEsc.-)local recVidTask"))
PROJ = "."
local selectRegion = assert(load(code .. "\nreturn selectRegion"))()

local screen = {x=0, y=0, w=1100, h=800}
local now, inTap, hitCount, moved, scans = 10, false, 0, 0, 0
local tap, tick, finished, stopped, capturedMode, overlay, outline
local elementFrame = {x=260,y=180,w=180,h=90}
local elementProvider, slowAX
local budgets = {}
local keys = {}
local types = {mouseMoved=1,leftMouseDown=2,leftMouseDragged=3,leftMouseUp=4,rightMouseDown=5,rightMouseUp=6}
local function native()
  assert(not inTap, "rendering or detection ran inside the input tap")
end
local function canvas()
  local view = {}
  for _, name in ipairs({"level","show","hide","delete"}) do view[name] = native end
  function view:frame() native(); moved = moved + 1 end
  function view:appendElements(...) native(); for i, item in ipairs({...}) do self[i] = item end end
  return view
end
local function window(layer, name, pid, x, y, w, h)
  return {kCGWindowLayer=layer, kCGWindowOwnerName=name, kCGWindowOwnerPID=pid,
    kCGWindowBounds={X=x, Y=y, Width=w, Height=h}}
end
local function timeout(self, seconds)
  native(); assert(seconds > 0 and seconds <= 0.025)
  self.timeout=seconds
  budgets[#budgets+1]=seconds
  return self
end
hs = {
  canvas={new=function(frame)
    local view = canvas()
    if frame == screen then overlay = view else outline = view end
    return view
  end, windowLevels={overlay=100}},
  screen={mainScreen=function() return {fullFrame=function() return screen end} end},
  mouse={getCurrentScreen=function() return nil end, absolutePosition=function() return {x=300,y=200} end},
  alert={show=function() error("unexpected alert") end},
  eventtap={event={types=types},new=function(_, handler)
    tap=handler
    return {start=function() end, stop=function() end, isEnabled=function() return true end}
  end},
  timer={
    absoluteTime=function() return math.floor(now*1e9) end,
    doEvery=function(interval, handler)
      assert(interval == 1/60); tick=handler; stopped=false
      return {stop=function() stopped=true end}
    end,
  },
  hotkey={bind=function(mods, key, callback)
    if mods[1] then key = mods[1] .. "+" .. key end
    keys[key]=callback
    return {delete=function() keys[key]=nil end}
  end},
  window={list=function()
    native(); scans=scans+1
    return {window(101, "Hammerspoon", 1, 0, 0, 1100, 800), window(0, "Browser", 2, 100, 80, 700, 600)}
  end},
  axuielement={applicationElementForPID=function(pid)
    native(); assert(pid==2); hitCount=hitCount+1
    return {setTimeout=timeout, elementAtPosition=function(app, x, y)
      native()
      if slowAX then now=now+app.timeout; return end
      return {setTimeout=timeout, attributeValue=function(_, attr)
        native()
        if attr=="AXFrame" then return elementProvider and elementProvider(x, y) or elementFrame end
      end}
    end}
  end},
}

local function begin(panel, capture)
  finished, capturedMode = nil, nil
  selectRegion(function(region, frame, mode)
    assert(frame==screen); finished=region or "cancelled"; capturedMode=mode
  end, true, nil, nil, panel, capture)
end
local function mouse(kind, x, y)
  inTap=true
  assert(tap({getType=function() return types[kind] end, location=function() return {x=x,y=y} end}))
  inTap=false
end

begin()
tick()
assert(scans==1 and hitCount==1 and moved==1, "The first frame should identify content without flashing the window")
now=now+0.17; tick(); assert(hitCount==1)
now=now+0.4; tick(); assert(hitCount==1)
mouse("leftMouseDown",300,200); mouse("leftMouseUp",300,200)
assert(not finished); tick()
assert(finished.x==260 and finished.w==180 and stopped)

begin()
mouse("leftMouseDown",300,200)
local before=moved
for i=1,100 do mouse("leftMouseDragged",300+i,200+i) end
assert(moved==before and hitCount==1)
tick(); assert(moved==before+1 and hitCount==1)
mouse("leftMouseUp",400,300); tick()
assert(finished.x==300 and finished.y==200 and finished.w==100 and finished.h==100)

begin()
keys.space(); now=now+0.2; tick()
mouse("leftMouseDown",300,200); mouse("leftMouseUp",300,200); tick()
assert(finished.x==100 and finished.w==700 and hitCount==1)

begin({x=270,y=160,w=320,h=624})
local windowScans=scans
mouse("mouseMoved",300,200); tick()
mouse("leftMouseDown",300,200); mouse("leftMouseUp",300,200); tick()
assert(finished.x==270 and finished.h==624 and scans==windowScans and hitCount==1)

begin()
local stale=tap
keys.escape(); assert(finished=="cancelled" and stopped)
assert(stale({})==false)
print("PASS: input-only tap, coalesced drag, bounded hover, window and popup clicks, cancellation")

local function capture()
  return {index=1,keys={},modes={{id="screenshot",label="截屏",full=true},
    {id="record",label="录屏",full=true},{id="longshot",label="长截屏"}},
    problem=function(mode, region)
      if mode == "longshot" and region.h < 150 then return "选区太小" end
    end}
end

local session = capture()
begin(nil, session)
mouse("leftMouseDown",300,200)
mouse("leftMouseDragged",450,390)
tick()
before = moved
keys.tab(); keys.tab(); keys["shift+tab"]()
assert(session.index==2 and moved==before and overlay[4].text:find("【录屏】",1,true))
mouse("leftMouseUp",450,390); tick()
assert(finished.x==300 and finished.y==200 and finished.w==150 and finished.h==190 and capturedMode=="record")
assert(not keys.tab and not keys["shift+tab"] and not keys["return"] and stopped)

session = capture()
begin(nil, session)
keys["shift+tab"]()
assert(session.index==3)
keys["return"](); assert(not finished)
mouse("leftMouseDown",300,200); mouse("leftMouseUp",400,300); tick()
assert(not finished and overlay[4].text:find("选区太小",1,true))
mouse("leftMouseDown",300,200); mouse("leftMouseUp",480,480); tick()
assert(capturedMode=="longshot" and finished.h==280)

begin(nil, capture())
keys.tab(); keys.tab(); keys.tab(); keys["return"]()
assert(finished.full and capturedMode=="screenshot")
begin(nil, capture())
keys.escape(); assert(finished=="cancelled" and not keys.tab)
begin(); assert(not keys.tab and keys["return"])
keys.escape()
print("PASS: shared capture modes keep the drag, respect per-mode full screen, and release Tab on exit")

local function settle()
  now=now+0.17; tick()
end
local function selectedElement()
  elementFrame={x=260,y=180,w=180,h=90}
  begin(); tick(); settle()
  assert(outline[1].frame.w==180)
end

selectedElement()
before=moved
local probes=hitCount
for i=1,6 do
  mouse("mouseMoved",300+i*5,200); now=now+0.02; tick()
  assert(outline[1].frame.w==180, "Moving inside an element must not flash the whole window")
end
assert(moved==before and hitCount-probes<=4, "Movement probes are bounded and stable targets are not repainted")
mouse("leftMouseDown",330,200); mouse("leftMouseUp",330,200); tick()
assert(finished.x==260 and finished.w==180, "A click must capture the visible element after cursor movement")

selectedElement()
before=moved
elementFrame={x=460,y=180,w=160,h=90}
mouse("mouseMoved",480,200); tick()
assert(outline[1].frame.w==160, "Moving to new content must not require waiting for the cursor to stop")
settle()
assert(outline[1].frame.w==160 and moved==before+1, "Switch directly between settled elements")
keys.escape()

selectedElement()
before=moved
elementFrame={x=259,y=181,w=182,h=89}
mouse("mouseMoved",320,205); tick(); settle()
assert(moved==before, "Ignore subpixel AX frame jitter")
elementFrame={x=100,y=80,w=700,h=600}
mouse("mouseMoved",330,205); tick(); settle()
assert(outline[1].frame.w==180 and moved==before, "Do not oscillate from a child back to its ancestor")
mouse("mouseMoved",441,205); tick(); settle()
assert(outline[1].frame.w==180, "Small boundary jitter must not expand the selection")
elementFrame=nil; mouse("mouseMoved",320,205); tick(); settle()
assert(outline[1].frame.w==180, "A transient AX miss must preserve the hovered target")
mouse("leftMouseDown",320,205); mouse("leftMouseUp",320,205); tick()
assert(finished.w==180)

selectedElement()
elementFrame={x=440,y=180,w=180,h=90}
mouse("mouseMoved",441,205); tick(); settle()
assert(outline[1].frame.w==180 and overlay[5].frame.x==260,
  "Do not flip to a neighboring element for a one-point boundary crossing")
mouse("mouseMoved",446,205); tick(); settle()
assert(overlay[5].frame.x==440, "A deliberate move across the boundary must select the neighbor")
elementFrame={x=450,y=190,w=80,h=50}
mouse("mouseMoved",470,210); tick(); settle()
assert(outline[1].frame.w==80, "Stability must still allow selecting a smaller nested target")
keys.escape()

selectedElement()
elementFrame=nil; mouse("mouseMoved",500,300); tick(); settle()
assert(outline[1].frame.w==700, "After settling outside all content, use the window fallback")
keys.space(); tick()
assert(outline[1].frame.w==700)
elementFrame={x=460,y=280,w=160,h=90}; keys.space(); tick(); settle()
assert(outline[1].frame.w==160, "Explicit mode changes reset element locking")
keys.escape()

selectedElement()
mouse("mouseMoved",900,200); tick()
assert(overlay[5].text=="", "Leaving the window must clear a stale highlight immediately")
keys.escape()
print("PASS: stable content hover, direct sibling changes, boundary/AX jitter, click consistency and mode reset")

elementProvider=function(x) return {x=100+math.floor((x-100)/80)*80,y=180,w=80,h=90} end
begin(); tick()
probes=hitCount
local lateFrames, worstLate = 0, 0
budgets={}
for i=1,60 do
  now=now+1/60
  local x=300+i*5
  mouse("mouseMoved",x,200); tick()
  if math.abs(overlay[5].frame.x-elementProvider(x).x)>2 then
    lateFrames=lateFrames+1; worstLate=math.max(worstLate,lateFrames)
  else lateFrames=0 end
end
assert(hitCount-probes>=15 and hitCount-probes<=30, "Continuous motion must update at a bounded cadence")
assert(worstLate<=3, "The border must follow new content within three frames, without waiting for a stop")
for _, seconds in ipairs(budgets) do assert(seconds<=0.006001, "Moving AX probes must have a 6 ms budget") end
now=now+0.04; tick() -- Flush the final coalesced position before checking idle behavior.
probes=hitCount
for i=1,30 do now=now+1/60; tick() end
assert(hitCount==probes, "A stationary known target must not poll AX")
mouse("leftMouseDown",600,200)
for i=1,30 do mouse("leftMouseDragged",600+i,200+i); now=now+1/60; tick() end
assert(hitCount==probes, "Dragging must never query AX")
keys.escape(); elementProvider=nil

slowAX=true; begin()
local start=now; tick()
assert(now-start<=0.006001, "An unresponsive app must not consume a moving frame")
probes=hitCount; now=now+0.11; start=now; tick()
assert(hitCount==probes+1 and now-start<=0.020001, "Allow only one bounded idle retry")
probes=hitCount
for i=1,30 do now=now+1/60; tick() end
assert(hitCount==probes, "A failed idle retry must not keep blocking the UI")
keys.escape(); slowAX=false
print("PASS: continuous 60 Hz pointer trace, 30 Hz probe limit, 6 ms moving budget, no AX while dragging, bounded idle retry")
