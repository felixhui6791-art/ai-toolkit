local layout = {}

function layout.segments(items, endsSentence, joinLine, splitSentences)
  local blocks, current, previous = {}, nil, nil
  for _, item in ipairs(items or {}) do
    local text = tostring(item.text or ""):match("^%s*(.-)%s*$")
    if text ~= "" then
      local split = not current
      if current then
        local ph, h = tonumber(previous.h) or 0.04, tonumber(item.h) or 0.04
        local gap = (tonumber(item.y) or 0) - ((tonumber(previous.y) or 0) + ph)
        local average = math.max(0.008, (ph + h) / 2)
        local x, px = tonumber(item.x) or 0, tonumber(previous.x) or 0
        local overlap = math.min(x + (tonumber(item.w) or 0), px + (tonumber(previous.w) or 0)) - math.max(x, px)
        local indent = math.abs(x - current.firstX) > 0.075
        split = gap > average * 0.9 or gap < -average * 0.6 or overlap <= 0
          or (endsSentence(previous.text) and (gap > average * 0.25 or indent))
      end
      if split then
        if current then table.insert(blocks, current) end
        current = { text = text, firstX = tonumber(item.x) or 0, spans = {} }
      else
        current.text = joinLine(current.text, text)
      end
      table.insert(current.spans, { first = #current.text - #text + 1, last = #current.text, rect = item })
      previous = item
    end
  end
  if current then table.insert(blocks, current) end

  local segments = {}
  for _, block in ipairs(blocks) do
    local cursor = 1
    for _, sentence in ipairs(splitSentences(block.text)) do
      local first, last = block.text:find(sentence, cursor, true)
      if first then
        local rects = {}
        for _, span in ipairs(block.spans) do
          if span.first <= last and span.last >= first then
            table.insert(rects, span.rect)
          end
        end
        table.insert(segments, { text = sentence, rects = rects })
        cursor = last + 1
      end
    end
  end
  return segments
end

function layout.highlightElements(segment, region, screen, index)
  local elements, first = {}, nil
  for _, rect in ipairs(segment.rects or {}) do
    local x = math.max(0, tonumber(rect.x) or 0)
    local y = math.max(0, tonumber(rect.y) or 0)
    local w = math.min(1 - x, tonumber(rect.w) or 0)
    local h = math.min(1 - y, tonumber(rect.h) or 0)
    if w > 0 and h > 0 then
      local frame = { x = region.x - screen.x + x * region.w - 2,
        y = region.y - screen.y + y * region.h - 2, w = w * region.w + 4, h = h * region.h + 4 }
      first = first or frame
      table.insert(elements, { type = "rectangle", action = "stroke", strokeWidth = 2,
        strokeColor = { red = 0.88, green = 0.39, blue = 0.08, alpha = 1 }, frame = frame })
    end
  end
  -- Keep the index outside the captured region, even for tightly cropped text.
  if first then
    local label = string.format("%02d", index)
    local width = math.max(24, #label * 9 + 10)
    local left = region.x - screen.x - width - 6
    local right = region.x - screen.x + region.w + 6
    local x = left >= 0 and left or (right + width <= screen.w and right or nil)
    if x then
      local y = math.max(0, math.min(first.y, screen.h - 24))
      table.insert(elements, { type = "rectangle", action = "fill",
        fillColor = { red = 0.88, green = 0.39, blue = 0.08, alpha = 1 },
        roundedRectRadii = { xRadius = 4, yRadius = 4 }, frame = { x = x, y = y, w = width, h = 24 } })
      table.insert(elements, { type = "text", text = label, textSize = 13,
        textColor = { white = 1 }, textAlignment = "center", frame = { x = x, y = y + 3, w = width, h = 20 } })
    end
  end
  return elements
end

return layout
