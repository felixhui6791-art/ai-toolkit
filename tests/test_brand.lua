local Brand = dofile("hammerspoon/brand.lua")
local icon, title, template
local mark = {}
function mark:copy() return self end
function mark:size(size)
  assert(size.w == 18 and size.h == 18)
  return self
end

hs = {
  image={imageFromPath=function(path) assert(path == "./assets/menu-icon.png"); return mark end},
  base64={encode=function(svg) assert(svg:find("fill-rule=\"evenodd\"", 1, true)); return "logo-data" end},
}
local menu = {
  setIcon=function(self, data, isTemplate)
    icon, template = data, isTemplate
    return self
  end,
  setTitle=function(_, value) title = value end,
}
local brand = Brand.new(".")
brand:applyMenu(menu, false)
assert(icon == mark and template and title == "")
brand:applyMenu(menu, true)
assert(icon == mark and template and title ~= "" and title ~= "AI")
local html = brand:html("<header><!-- product-icon -->Title</header>")
assert(html:find("data:image/svg+xml;base64,logo-data", 1, true))
assert(not html:find("<!-- product-icon -->", 1, true))
hs.image.imageFromPath = function() return nil end
Brand.new("."):applyMenu(menu, false)
assert(title == "AI")
print("PASS: template menu icon, update indicator, embedded logo and missing-icon fallback")
