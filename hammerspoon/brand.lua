local Brand = {}
Brand.__index = Brand

function Brand.new(project)
  local icon = hs.image.imageFromPath(project .. "/assets/menu-icon.png")
  local file = io.open(project .. "/assets/product-logo.svg", "rb")
  local logo
  if file then
    logo = "data:image/svg+xml;base64," .. hs.base64.encode(file:read("*a"))
    file:close()
  end
  return setmetatable({icon=icon and icon:copy():size({w=18,h=18}), logo=logo}, Brand)
end

function Brand:applyMenu(menu, hasUpdate)
  local branded = self.icon and menu:setIcon(self.icon, true)
  if not branded then menu:setIcon(nil) end
  menu:setTitle((branded and "" or "AI") .. (hasUpdate and "🔴" or ""))
end

function Brand:html(html)
  local mark = self.logo and ('<img class="product-icon" src="' .. self.logo .. '" alt="">') or ""
  return (html:gsub("<!%-%- product%-icon %-%->", function() return mark end))
end

return Brand
