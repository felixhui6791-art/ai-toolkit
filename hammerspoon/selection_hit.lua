local Hit = {}
Hit.__index = Hit

function Hit.contains(rect, x, y, padding)
  padding = padding or 0
  return rect and x >= rect.x - padding and x < rect.x + rect.w + padding
    and y >= rect.y - padding and y < rect.y + rect.h + padding
end

function Hit.stableElement(current, candidate, x, y)
  if not Hit.contains(current, x, y, 4) then return candidate end
  if not Hit.contains(current, x, y) then return current end
  if not candidate then return current end
  local same = math.abs(current.x-candidate.x) <= 2 and math.abs(current.y-candidate.y) <= 2
    and math.abs(current.w-candidate.w) <= 2 and math.abs(current.h-candidate.h) <= 2
  local ancestor = candidate.x <= current.x + 2 and candidate.y <= current.y + 2
    and candidate.x + candidate.w >= current.x + current.w - 2
    and candidate.y + candidate.h >= current.y + current.h - 2
  -- AX may alternate between a child and its parent, or briefly return no frame.
  if same or ancestor then return current end
  return candidate
end

function Hit.new(screen)
  return setmetatable({screen=screen, windows={}, expires=0}, Hit)
end

function Hit:clip(rect)
  local screen = self.screen
  local x = math.max(rect.x, screen.x)
  local y = math.max(rect.y, screen.y)
  local w = math.min(rect.x + rect.w, screen.x + screen.w) - x
  local h = math.min(rect.y + rect.h, screen.y + screen.h) - y
  if w >= 8 and h >= 8 then return {x=x, y=y, w=w, h=h} end
end

function Hit:windowAt(x, y, now)
  if now >= self.expires then
    self.expires = now + 0.35
    local ok, windows = pcall(hs.window.list, true)
    self.windows = {}
    if ok and type(windows) == "table" then
      for _, window in ipairs(windows) do
        local bounds = window.kCGWindowBounds
        local layer = window.kCGWindowLayer
        if bounds and (layer == 0 or layer == hs.canvas.windowLevels.floating) and (window.kCGWindowAlpha or 1) > 0
            and bounds.Width >= 40 and bounds.Height >= 40 then
          local rect = self:clip({x=bounds.X, y=bounds.Y, w=bounds.Width, h=bounds.Height})
          if rect then
            table.insert(self.windows, {rect=rect, id=window.kCGWindowNumber,
              pid=window.kCGWindowOwnerPID, owner=window.kCGWindowOwnerName})
          end
        end
      end
    end
  end
  for _, window in ipairs(self.windows) do
    if Hit.contains(window.rect, x, y) then return window end
  end
end

function Hit:elementAt(window, x, y, timeout)
  if not window or not window.pid or window.owner == "Hammerspoon" then return end
  -- Moving probes have a small frame budget; an idle retry can wait a little longer.
  -- Keep the deadline shared by all AX calls, without changing the global timeout.
  local ok, frame = pcall(function()
    local deadline = hs.timer.absoluteTime() + math.min(timeout or 0.025, 0.025) * 1e9
    local function budget(element)
      local seconds = (deadline - hs.timer.absoluteTime()) / 1e9
      return seconds > 0.001 and element:setTimeout(seconds)
    end
    local app = hs.axuielement.applicationElementForPID(window.pid)
    if not app or not budget(app) then return end
    local element = app:elementAtPosition(x, y)
    if not element or not budget(element) then return end
    local rect = element:attributeValue("AXFrame")
    if not rect and budget(element) then
      local pos = element:attributeValue("AXPosition")
      if pos and budget(element) then
        local size = element:attributeValue("AXSize")
        if size then rect = {x=pos.x, y=pos.y, w=size.w, h=size.h} end
      end
    end
    return rect
  end)
  if ok and frame and frame.w and Hit.contains(frame, x, y) then return self:clip(frame) end
end

return Hit
