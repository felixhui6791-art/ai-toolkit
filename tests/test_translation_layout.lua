local file = assert(io.open("hammerspoon/init.lua"))
local source = file:read("*a")
file:close()
assert(load(source, "@hammerspoon/init.lua"))
local helpers = source:match("(local function liveEndsSentence.-)local function liveSegmentsFromItems")
local ends, join, split = assert(load(helpers .. "\nreturn liveEndsSentence, liveJoinOCRLine, liveSplitSentences"))()
local layout = dofile("hammerspoon/translation_layout.lua")
local function line(text, x, y, w)
  return { text = text, x = x or 0.1, y = y, w = w or 0.7, h = 0.03 }
end
local function segments(items)
  return layout.segments(items, ends, join, split)
end

local wrapped = segments({ line("A sentence that wraps", nil, 0.1), line("onto the next line. Another sentence.", nil, 0.14) })
assert(#wrapped == 2 and wrapped[1].text == "A sentence that wraps onto the next line.")
assert(#wrapped[1].rects == 2 and #wrapped[2].rects == 1)
assert(wrapped[2].rects[1].y == 0.14)

local paragraphs = segments({ line("First paragraph without punctuation", nil, 0.1), line("Second paragraph", nil, 0.20) })
assert(#paragraphs == 2 and paragraphs[2].rects[1].y == 0.20)
local columns = segments({ line("Left column", 0.05, 0.1, 0.35), line("Right column", 0.6, 0.1, 0.35) })
assert(#columns == 2 and columns[2].text == "Right column")
local repeated = segments({ line("Same. Same.", nil, 0.1) })
assert(#repeated == 2 and #repeated[2].rects == 1)
local hyphen = segments({ line("Transla-", nil, 0.1), line("tion works.", nil, 0.14) })
assert(#hyphen == 1 and hyphen[1].text == "Translation works." and #hyphen[1].rects == 2)
local chinese = segments({ line("这里是没有句号的文字", nil, 0.1), line("接着上一行。下一句。", nil, 0.14) })
assert(#chinese == 2 and #chinese[1].rects == 2)
assert(not ends("普通文字") and ends("完整句子。"))
assert(#segments({}) == 0)

local region = { x = -900, y = 100, w = 600, h = 400 }
local screen = { x = -1000, y = 0, w = 1000, h = 800 }
local elements = layout.highlightElements(wrapped[1], region, screen, 1)
assert(#elements == 4 and elements[1].action == "stroke" and elements[2].action == "stroke")
assert(elements[1].frame.x == 158 and elements[1].frame.y == 138)
assert(elements[3].frame.x + elements[3].frame.w < region.x - screen.x)
local edge = layout.highlightElements(wrapped[1], { x = -1000, y = 0, w = 1000, h = 800 }, screen, 1)
assert(#edge == 2, "No numbered badge may cover a full-screen selection")
print("PASS: wrapped sentences, paragraph gaps, columns, repeats, hyphenation, Chinese, empty OCR, multi-monitor geometry, unobstructed highlights")
