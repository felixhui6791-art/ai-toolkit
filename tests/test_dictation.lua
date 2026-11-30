local sourceFile = assert(io.open("hammerspoon/dictation.lua"))
local source = sourceFile:read("*a"); sourceFile:close()
local function fixture()
  local q = {tasks={},timers={},files={},pastes={},alerts={},pid=42}
  local env = setmetatable({}, {__index=_G})
  env.os = {remove=function(path) q.files[path]=nil end}
  local device = {name=function() return "Test Mic" end}
  env.hs = {
    alert={show=function(text) q.alerts[#q.alerts+1]=text;return tostring(#q.alerts) end,closeSpecific=function() end},
    fs={mkdir=function() end,attributes=function(path) return q.files[path] end},
    json={write=function(cfg,path) q.files[path]={size=100};return true end},
    audiodevice={defaultInputDevice=function() return q.noDevice and nil or device end,
      findInputByName=function(name) if name=="Test Mic" then return device end end},
    application={frontmostApplication=function() local pid=q.pid;return {pid=function() return pid end} end},
    pasteboard={setContents=function(text) q.clipboard=text end},
    timer={absoluteTime=function() return q.now or 12345 end,doAfter=function(delay,fn)
      local t={callback=fn,stop=function(self) self.stopped=true end};q.timers[#q.timers+1]=t;return t
    end},
    task={new=function(path,callback,stream,args)
      if not args then args=stream end
      local t={path=path,callback=callback,args=args,
        start=function(self) return not q.failStart and self or false end,
        setInput=function(self,s) self.input=s end,
        terminate=function(self) self.terminated=true end,
        interrupt=function(self) self.interrupted=true end}
      q.tasks[#q.tasks+1]=t;return t
    end}
  }
  env.hs.timer.doEvery=env.hs.timer.doAfter
  q.cfg={speech={}}
  local app=assert(load(source,"@dictation.lua","t",env))().new({
    project="/fixture",python="/fixture/python",ffmpeg="/fixture/ffmpeg",
    config=function() return q.cfg end,paste=function(text) q.pastes[#q.pastes+1]=text end})
  function q.recorded(code)
    q.files[app.session.path]={size=64044}
    q.tasks[1].callback(code or 0,"","")
  end
  return app,q
end

local app,q=fixture()
assert(app:toggle() and app.state=="starting")
local first=app.session.path
local readiness=q.timers[1]
q.files[first]={size=78};readiness.callback()
assert(app.state=="starting" and not readiness.stopped)
q.files[first]={size=1024};readiness.callback()
assert(app.state=="recording" and readiness.stopped and q.alerts[#q.alerts]=="录音中，可以说话")
assert(not app:start() and #q.tasks==1)
assert(app:toggle() and app.state=="stopping")
assert(q.tasks[1].input=="q\n" and #q.tasks==1)
assert(not app:toggle() and #q.tasks==1)
q.recorded();assert(app.state=="transcribing" and #q.tasks==2)
assert(q.timers[2].stopped and not app:toggle())
q.tasks[2].callback(0," test text \n","")
assert(app.state=="idle" and q.pastes[1]=="test text" and not next(q.files))
q.tasks[2].callback(0,"duplicate","");assert(#q.pastes==1)
assert(app:start() and app.session.path~=first)
print("PASS: unique recordings, completion-gated decode, repeat protection, cleanup")

app,q=fixture();app:start();app:stop();q.recorded()
q.tasks[2].callback(1,"partial result","error detail")
assert(#q.pastes==0 and app.state=="idle")
app,q=fixture();app:start();app:stop();q.recorded();q.pid=99
q.tasks[2].callback(0,"valid result","")
assert(#q.pastes==0 and q.clipboard=="valid result")
print("PASS: failed transcriptions never paste; app switches keep result on clipboard")

app,q=fixture();q.failStart=true;assert(not app:start() and app.state=="idle")
app,q=fixture();q.cfg.speech.microphone="Missing Mic";assert(not app:start() and #q.tasks==0)
app,q=fixture();app:start();q.tasks[1].callback(1,"","microphone denied")
assert(app.state=="idle" and #q.tasks==1)
app,q=fixture();app:start();app:stop();assert(q.timers[1].stopped)
q.timers[1].callback();assert(app.state=="stopping");q.timers[2].callback()
assert(q.tasks[1].interrupted and #q.tasks==1)
q.recorded(255);assert(#q.tasks==2)
print("PASS: microphone/start failures recover; stop fallback still waits for recorder exit")

app,q=fixture();app:start();app:stop();local recorder=q.tasks[1];app:dispose()
assert(recorder.terminated and not next(q.files) and app.state=="idle")
recorder.callback(0,"","");assert(#q.tasks==1)
print("PASS: reload cleanup terminates owned tasks and ignores late callbacks")

app,q=fixture();app:start();q.now=13e9;q.timers[1].callback()
assert(app.state=="idle" and q.tasks[1].terminated and q.timers[1].stopped and not next(q.files))
print("PASS: no ready cue before audio arrives; startup timeout and early stop clean up")

local function shortcuts()
  local app,q=fixture()
  local env=setmetatable({}, {__index=_G})
  local fire, pending, other = nil, {}, 0
  env.hs={timer={doAfter=function(_,cb)
    local t={cb=cb,stop=function(self) self.stopped=true end}
    pending[#pending+1]=t;return t
  end},eventtap={event={types={flagsChanged=1,keyDown=2,leftMouseDown=3,rightMouseDown=4,
    otherMouseDown=5,scrollWheel=6}},new=function(_,fn) fire=fn;return {start=function() end,stop=function() end} end}}
  env.hs.timer.doEvery=function(_,fn)
    q.guard={callback=fn,stop=function(self) self.stopped=true end};return q.guard
  end
  env.hs.eventtap.checkKeyboardModifiers=function()return {} end
  local tap=assert(loadfile("hammerspoon/modifier_keys.lua","t",env))()({
    [54]={flag="cmd",speech=true,action=function() app:toggle() end},
    [61]={flag="alt",action=function() other=other+1 end}},app,function() return q.capturing end)
  local function event(kind,code,flags)
    assert(fire({getType=function()return kind end,getKeyCode=function()return code end,getFlags=function()return flags end})==false)
  end
  local function tick()
    local batch=pending;pending={}
    for _,t in ipairs(batch) do if not t.stopped then t.cb() end end
  end
  return app,q,event,tick,tap,function()return other end
end
local fire,tick,tap,other
app,q,fire,tick,tap,other=shortcuts()
fire(1,54,{cmd=true});tick();assert(app.session.provisional and #q.alerts==0)
fire(1,54,{});tick();assert(not app.session.provisional and #q.tasks==1)
fire(1,54,{cmd=true});tick();fire(1,54,{});tick();assert(app.state=="stopping")
print("PASS: keydown captures before release; releasing confirms, second solo tap stops")

app,q,fire,tick,tap,other=shortcuts()
fire(1,54,{cmd=true});tick();local temp=app.session.path
fire(2,8,{});assert(app.state=="idle" and q.tasks[1].terminated)
q.files[temp]={size=1024};q.tasks[1].callback(255,"","")
fire(1,54,{});tick();assert(not next(q.files) and #q.tasks==1 and #q.pastes==0)
q.capturing=true;fire(1,54,{cmd=true});tick();fire(1,54,{});tick();assert(#q.tasks==1)
q.capturing=false;fire(1,61,{alt=true});tick();assert(other()==0)
fire(1,61,{});tick();assert(other()==1 and #q.tasks==1)
fire(1,54,{cmd=true});fire(1,54,{});tick();assert(#q.tasks==2 and not app.session.provisional)
print("PASS: chords discard even late files; shortcut editing and other modifiers never prime the mic")
app,q,fire,tick=shortcuts();fire(1,54,{cmd=true});tick();q.guard.callback()
assert(q.guard.stopped and app.state=="idle" and q.tasks[1].terminated)
print("PASS: missed release cannot leave a speculative recording open")
