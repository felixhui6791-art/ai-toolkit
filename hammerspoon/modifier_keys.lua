-- Start an isolated speech modifier early, but commit it only on an unchorded release.
return function(bindings, dictation, capturingShortcut)
  local active, types = {}, hs.eventtap.event.types
  local function cancel(press)
    press.valid = false
    if press.timer then press.timer:stop(); press.timer = nil end
    if press.guard then press.guard:stop(); press.guard = nil end
    if press.session then dictation:cancelPress(press.session); press.session = nil end
  end
  local function cancelAll()
    for _, press in pairs(active) do cancel(press) end
  end
  local tap = hs.eventtap.new({types.flagsChanged, types.keyDown, types.leftMouseDown, types.rightMouseDown,
    types.otherMouseDown, types.scrollWheel}, function(event)
    if event:getType() == types.scrollWheel or event:getType() == types.otherMouseDown then
      for code, press in pairs(active) do if bindings[code].speech then cancel(press) end end
      return false
    end
    if event:getType() ~= types.flagsChanged then cancelAll(); return false end
    local code = event:getKeyCode()
    local binding = bindings[code]
    if not binding then
      cancelAll()
      return false
    end
    local flags = event:getFlags()
    if flags[binding.flag] then
      if active[code] then return false end
      local plain = not capturingShortcut()
      for _, other in pairs(active) do plain = false; cancel(other) end
      for _, flag in ipairs({"cmd", "ctrl", "alt", "shift", "fn"}) do
        if flag ~= binding.flag and flags[flag] then plain = false end
      end
      local press = {valid=plain}
      active[code] = press
      if plain and binding.speech and dictation.state == "idle" then
        press.timer = hs.timer.doAfter(0, function()
          if active[code] == press and press.valid and not capturingShortcut() and dictation:start(true) then
            press.session = dictation.session
            -- A missed flagsChanged on sleep/rebind must not leave unconfirmed audio recording.
            press.guard = hs.timer.doEvery(0.35, function()
              if not hs.eventtap.checkKeyboardModifiers()[binding.flag] then
                cancel(press)
                if active[code] == press then active[code] = nil end
              end
            end)
          end
        end)
      end
    else
      local press = active[code]
      active[code] = nil
      if press then
        if press.timer then press.timer:stop() end
        if press.guard then press.guard:stop(); press.guard = nil end
        if not press.valid or capturingShortcut() then cancel(press)
        elseif not press.session or not dictation:confirmPress(press.session) then
          hs.timer.doAfter(0, binding.action)
        end
      end
    end
    return false
  end)
  tap:start()
  return {
    stop=function() tap:stop(); cancelAll() end,
    isEnabled=function() return tap:isEnabled() end,
    start=function() cancelAll(); tap:start() end,
  }
end
