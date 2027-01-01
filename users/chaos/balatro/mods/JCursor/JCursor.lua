--- STEAMODDED HEADER
--- MOD_NAME: J Cursor
--- MOD_ID: JCursor
--- MOD_AUTHOR: [Jie65535, MarioMak967]
--- MOD_DESCRIPTION: Custom cursor, kmsdrm-friendly (hardware + software fallback)
------------MOD CODE -------------------------

-- ===== config =====
local HOT_X, HOT_Y = 30, 6 -- hotspot inside the 80x88 PNGs
local FORCE_SOFTWARE = nil -- nil = autodetect, true = always draw it, false = hardware only
local SOFTWARE_SCALE = 1 -- size of the drawn cursor (try 0.5 if it's huge)
local HW_MAX = 64 -- DRM cursor planes are usually 64x64
local TOGGLE_KEY = "f10"

local NAMES = { "Cursor", "CursorHover", "CursorDrag" }
local function log(m)
	sendDebugMessage("[JCursor] " .. tostring(m))
end

local dir = SMODS.current_mod.path
if dir:sub(-1) ~= "/" then
	dir = dir .. "/"
end

-- ===== loading: bypass the love.filesystem sandbox =====
local function readBytes(path)
	if NFS and NFS.read then -- nativefs, shipped with Steamodded
		local ok, data = pcall(NFS.read, path)
		if ok and type(data) == "string" and #data > 0 then
			return data, "NFS"
		end
	end
	local tries = { path }
	if path:sub(1, 1) ~= "/" then
		tries[#tries + 1] = love.filesystem.getSaveDirectory() .. "/" .. path
	end
	for _, p in ipairs(tries) do
		local f = io.open(p, "rb") -- io is NOT sandboxed
		if f then
			local d = f:read("*a")
			f:close()
			if d and #d > 0 then
				return d, "io"
			end
		end
	end
end

local function loadImageData(path)
	-- works only if the file happens to live inside the sandbox
	if love.filesystem.getInfo and love.filesystem.getInfo(path) then
		local ok, id = pcall(love.image.newImageData, path)
		if ok then
			return id, "love.filesystem"
		end
	end
	local bytes, how = readBytes(path)
	if bytes then
		local ok, fd = pcall(love.filesystem.newFileData, bytes, path:match("[^/]+$") or "c.png")
		if ok then
			local ok2, id = pcall(love.image.newImageData, fd)
			if ok2 then
				return id, how
			end
		end
	end
end

local sprites, hw = {}, {}

-- ===== hardware cursor (with 64x64 downscale) =====
local function hardwareCursor(name)
	if hw[name] ~= nil then
		return hw[name] or nil
	end
	local s = sprites[name]
	if not s then
		hw[name] = false
		return nil
	end
	local data, w, h, hx, hy = s.data, s.w, s.h, HOT_X, HOT_Y
	if w > HW_MAX or h > HW_MAX then
		local sc = math.min(HW_MAX / w, HW_MAX / h)
		local nw, nh = math.max(1, math.floor(w * sc + 0.5)), math.max(1, math.floor(h * sc + 0.5))
		local out = love.image.newImageData(nw, nh)
		out:mapPixel(function(x, y)
			return data:getPixel(math.min(w - 1, math.floor(x / sc)), math.min(h - 1, math.floor(y / sc)))
		end)
		data, hx, hy = out, math.floor(HOT_X * sc), math.floor(HOT_Y * sc)
		log(("scaled %s to %dx%d for hardware cursor"):format(name, nw, nh))
	end
	local ok, cur = pcall(love.mouse.newCursor, data, hx, hy)
	if not ok then
		log("newCursor failed: " .. tostring(cur))
	end
	hw[name] = (ok and cur) or false
	return hw[name] or nil
end

-- ===== state =====
local mode, state = "software", "Cursor"

local function apply()
	if mode == "hardware" then
		local cur = hardwareCursor(state)
		if cur then
			love.mouse.setVisible(true)
			love.mouse.setCursor(cur)
			return
		end
		log("no usable hardware cursor -> software mode")
		mode = "software"
	end
	love.mouse.setCursor()
	love.mouse.setVisible(false) -- we draw it ourselves
end

local function setState(s)
	if state ~= s then
		state = s
		apply()
	end
end

for _, n in ipairs(NAMES) do
	local id, how = loadImageData(dir .. n .. ".png")
	if id then
		sprites[n] = { data = id, w = id:getWidth(), h = id:getHeight() }
		log(("loaded %s.png %dx%d via %s"):format(n, id:getWidth(), id:getHeight(), how))
	else
		log("FAILED to load " .. dir .. n .. ".png")
	end
end

if FORCE_SOFTWARE == true then
	mode = "software"
elseif FORCE_SOFTWARE == false then
	mode = "hardware"
else
	local drv = (os.getenv("SDL_VIDEODRIVER") or ""):lower()
	if drv:find("kmsdrm") or drv:find("dummy") or drv:find("directfb") or drv:find("offscreen") then
		mode = "software"
	end
end
log("mode = " .. mode)
apply()

-- ===== software cursor: draw last, right before present =====
local drawBroken = false
local function drawCursor()
	if mode ~= "software" or drawBroken then
		return
	end
	local s = sprites[state] or sprites.Cursor
	if not s then
		return
	end
	if love.mouse.isVisible() then
		love.mouse.setVisible(false)
	end
	if not s.img then
		local ok, img = pcall(love.graphics.newImage, s.data)
		if not ok then
			drawBroken = true
			return
		end
		img:setFilter("linear", "linear")
		s.img = img
	end
	local mx, my = love.mouse.getPosition()
	local ww, wh = love.window.getMode()
	local pw, ph
	if love.graphics.getPixelDimensions then
		pw, ph = love.graphics.getPixelDimensions()
	else
		pw, ph = love.graphics.getWidth(), love.graphics.getHeight()
	end
	local sx = (ww and ww > 0) and pw / ww or 1
	local sy = (wh and wh > 0) and ph / wh or 1
	local k = SOFTWARE_SCALE
	love.graphics.push("all")
	love.graphics.setCanvas()
	love.graphics.setShader()
	love.graphics.setScissor()
	love.graphics.setBlendMode("alpha")
	love.graphics.origin()
	love.graphics.setColor(1, 1, 1, 1)
	love.graphics.draw(s.img, mx * sx - HOT_X * k * sx, my * sy - HOT_Y * k * sy, 0, k * sx, k * sy)
	love.graphics.pop()
end

local present = love.graphics.present
love.graphics.present = function(...)
	local ok, err = pcall(drawCursor)
	if not ok then
		drawBroken = true
		log("draw error: " .. tostring(err))
	end
	return present(...)
end

-- ===== hover / drag state machine =====
local hoverLevel, dragging = 0, false
local function refresh()
	setState(dragging and "CursorDrag" or (hoverLevel > 0 and "CursorHover" or "Cursor"))
end

local function injectBefore(orig, code)
	return function(...)
		code(...)
		return orig(...)
	end
end

Node.drag = injectBefore(Node.drag, function()
	dragging = true
	refresh()
end)
Node.stop_drag = injectBefore(Node.stop_drag, function()
	dragging = false
	refresh()
end)
Card.hover = injectBefore(Card.hover, function()
	hoverLevel = hoverLevel + 1
	refresh()
end)
Card.stop_hover = injectBefore(Card.stop_hover, function()
	hoverLevel = math.max(0, hoverLevel - 1)
	refresh()
end)

local keypressed = love.keypressed
love.keypressed = function(key, ...)
	if key == TOGGLE_KEY then
		mode = (mode == "software") and "hardware" or "software"
		log("mode -> " .. mode)
		apply()
	end
	if keypressed then
		return keypressed(key, ...)
	end
end

log("JCursor loaded!")
------------MOD CODE END----------------------
