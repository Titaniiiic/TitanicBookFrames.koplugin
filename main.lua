local Blitbuffer = require("ffi/blitbuffer")
local ffi = require("ffi")
local ButtonTable = require("ui/widget/buttontable")
local FrameContainer = require("ui/widget/container/framecontainer")
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local RenderImage = require("ui/renderimage")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")
local Screen = Device.screen

local SIDES = { "left", "right", "top", "bottom" }
local SIDE_NAMES = { left = _("Left"), right = _("Right"), top = _("Top"), bottom = _("Bottom") }
local MM_STEPS = { 0.1, 0.5, 1, 5 }

-- screen pixels in one millimetre
local function pxPerMm()
    return (Device.display_dpi or Screen:getDPI()) / 25.4
end

local function round(v) return math.floor(v + 0.5) end

local function exists(path) return lfs.attributes(path, "mode") == "file" end

local function copy(t)
    local c = {}
    for k, v in pairs(t or {}) do c[k] = v end
    return c
end

-- adjust: left/right/top/bottom = pull that side in (negative = stretch out),
-- zoom = percent, dx/dy = move, text = extra text margin (screen px)
local function frameBox(adjust)
    local a = adjust or {}
    local W, H = Screen:getWidth(), Screen:getHeight()
    -- sides can hold fractions of a pixel (millimetre steps), so round here
    local l, r = round(a.left or a.sx or 0), round(a.right or a.sx or 0)
    local t, b = round(a.top or a.sy or 0), round(a.bottom or a.sy or 0)
    local z = (a.zoom or 100) / 100
    local w, h = W - l - r, H - t - b
    local zw, zh = math.floor(w * z), math.floor(h * z)
    return math.floor(l + (w - zw) / 2) + (a.dx or 0), math.floor(t + (h - zh) / 2) + (a.dy or 0), zw, zh
end

-- List every non-white area of the image as x, y, w, h.
-- Returns a compact int16 array, its length, and whether the image has alpha.
local function inkRects(img)
    local w, h = img:getWidth(), img:getHeight()
    local kind = img:getType()
    local alpha = kind == Blitbuffer.TYPE_BB8A or kind == Blitbuffer.TYPE_BBRGB32
    -- read grayscale bytes directly: far less CPU and garbage than getPixel()
    local data, stride, bpp
    if (kind == Blitbuffer.TYPE_BB8 or kind == Blitbuffer.TYPE_BB8A)
            and img:getRotation() == 0 and img:getInverse() == 0 then
        data, stride = ffi.cast("const uint8_t*", img.data), tonumber(img.stride)
        bpp = kind == Blitbuffer.TYPE_BB8A and 2 or 1
    end
    local rects, n, open = {}, 0, {}
    local function close(key, last_row)
        local o = open[key]
        rects[n+1], rects[n+2], rects[n+3], rects[n+4] = o.x, o.y, o.w, last_row - o.y
        n = n + 4
        open[key] = nil
    end
    for y = 0, h - 1 do
        local start
        local row = data and data + y * stride
        for x = 0, w do
            local ink = false
            if x < w then
                if bpp == 1 then
                    ink = row[x] < 250
                elseif bpp == 2 then
                    ink = row[2*x] < 250 and row[2*x+1] > 16
                else
                    local px = img:getPixel(x, y)
                    ink = (not alpha or px.alpha > 16) and px:getColor8().a < 250
                end
            end
            if ink and not start then
                start = x
            elseif not ink and start then
                local key = start * 65536 + x - start -- same span on following rows is merged
                local o = open[key]
                if o then o.seen = y else open[key] = { x = start, y = y, w = x - start, seen = y } end
                start = nil
            end
        end
        for key, o in pairs(open) do
            if o.seen ~= y then close(key, y) end
        end
    end
    for key in pairs(open) do close(key, h) end
    local packed = ffi.new("int16_t[?]", n)
    for i = 1, n do packed[i-1] = rects[i] end
    return packed, n, alpha
end

local function loadFrame(path, w, h)
    local img = RenderImage:renderImageFile(path, false, w, h)
    if not img then return end
    local rects, n, alpha = inkRects(img)
    collectgarbage() -- drop the temporary scan tables right away
    return { img = img, rects = rects, n = n, alpha = alpha }
end

-- name, "#RRGGBB"
local COLORS = {
    { _("Red"), "#C62828" }, { _("Orange"), "#EF6C00" }, { _("Gold"), "#B8860B" }, { _("Green"), "#2E7D32" },
    { _("Teal"), "#00838F" }, { _("Blue"), "#1565C0" }, { _("Purple"), "#6A1B9A" }, { _("Pink"), "#D81B60" },
    { _("Brown"), "#6D4C41" }, { _("Navy"), "#1A237E" }, { _("Maroon"), "#800000" }, { _("Black"), "#000000" },
}
local CHANNELS = { _("Red"), _("Green"), _("Blue") }

local function hexToRgb(hex)
    local r, g, b = tostring(hex or ""):match("^%s*#?(%x%x)(%x%x)(%x%x)%s*$")
    if r then return tonumber(r, 16), tonumber(g, 16), tonumber(b, 16) end
end

local function rgbToHex(r, g, b) return string.format("#%02X%02X%02X", r, g, b) end

-- Colored copy of the frame: black ink becomes the chosen color, grays become lighter shades of it.
-- Only the ink rectangles are filled, because nothing else is ever drawn.
local function tintFrame(frame, hex)
    local r, g, b = hexToRgb(hex)
    if not r then return end
    local src, rects = frame.img, frame.rects
    local out = Blitbuffer.new(src:getWidth(), src:getHeight(), Blitbuffer.TYPE_BBRGB32)
    for i = 0, frame.n - 1, 4 do
        for y = rects[i+1], rects[i+1] + rects[i+3] - 1 do
            for x = rects[i], rects[i] + rects[i+2] - 1 do
                local px = src:getPixel(x, y)
                local v = px:getColor8().a / 255
                local q = out:getPixelP(x, y)
                q[0].r = round(r + (255 - r) * v)
                q[0].g = round(g + (255 - g) * v)
                q[0].b = round(b + (255 - b) * v)
                q[0].alpha = frame.alpha and px:getAlpha() or 255
            end
        end
    end
    return out
end

-- White and transparent pixels are skipped, so the text underneath stays visible
local function paintFrame(bb, x, y, frame, adjust, img)
    local fx, fy = frameBox(adjust)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local blit = frame.alpha and bb.alphablitFrom or bb.blitFrom
    local rects = frame.rects
    for i = 0, frame.n - 1, 4 do
        local rx, ry, rw, rh = rects[i], rects[i+1], rects[i+2], rects[i+3]
        local dx, dy = fx + rx, fy + ry
        if dx < 0 then rx, rw, dx = rx - dx, rw + dx, 0 end
        if dy < 0 then ry, rh, dy = ry - dy, rh + dy, 0 end
        rw, rh = math.min(rw, sw - dx), math.min(rh, sh - dy)
        if rw > 0 and rh > 0 then blit(bb, img, x + dx, y + dy, rx, ry, rw, rh) end
    end
end

-- Control panel shown on top of the open book
local Panel = InputContainer:extend{ plugin = nil, files = nil, index = 1, adjusting = false, stretching = false, coloring = false,
    step_mm = 0.5, at_top = false }

function Panel:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.ges_events = {
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    self:build()
end

function Panel:build()
    local plugin = self.plugin
    local function b(text, fn) return { text = text, callback = fn } end
    local function nudge(key, step) return function() self:change(key, step) end end
    local where = b(self.at_top and _("Panel to bottom") or _("Panel to top"), function()
        self.at_top = not self.at_top
        self:refresh()
    end)
    local cancel = b(_("Cancel"), function() self:finish(false) end)
    local rows
    if self.coloring then
        rows = self:colorRows(where, cancel)
    elseif self.stretching then
        rows = self:stretchRows(where, cancel)
    elseif self.adjusting then
        rows = {
            { b("←", nudge("dx", -5)), b("↑", nudge("dy", -5)), b("↓", nudge("dy", 5)), b("→", nudge("dx", 5)) },
            { b(_("Stretch sides (mm)…"), function() self.stretching = true; self:refresh() end) },
            { b(_("Zoom −"), nudge("zoom", -2)), b(_("Zoom +"), nudge("zoom", 2)) },
            { b(_("Text margin −"), nudge("text", -10)), b(_("Text margin +"), nudge("text", 10)) },
            { cancel, b(_("Reset"), function() plugin.adjust = {}; plugin:refit(); self:refresh() end), where,
              b(_("Done"), function() self.adjusting = false; plugin:refit(); self:refresh() end) },
        }
    else
        local name = self.files[self.index]:match("([^/]+)%.%w+$"):gsub("_", " ")
        rows = {
            { b(_("◀ Previous"), function() self:step(-1) end), b(_("Next ▶"), function() self:step(1) end) },
            { b(string.format("%s  (%d/%d)", name, self.index, #self.files), function() end) },
            { b(_("Adjust"), function() self.adjusting = true; self:refresh() end),
              b(_("Color"), function() self.coloring = true; self:refresh() end), where },
            { cancel, b(_("Apply"), function() self:finish(true) end) },
        }
    end
    local width = math.floor(self.dimen.w * 0.92)
    self.box = FrameContainer:new{ background = Blitbuffer.COLOR_WHITE, bordersize = 3,
        padding = 8, ButtonTable:new{ width = width, buttons = rows, show_parent = self } }
    self[1] = self.box
end

-- the separate "Stretch sides" dialog: + moves a side outwards, - inwards
function Panel:stretchRows(where, cancel)
    local plugin = self.plugin
    local function b(text, fn) return { text = text, callback = fn or function() end } end
    local function stretch(sides, sign)
        return function()
            local px = self.step_mm * pxPerMm()
            for _, side in ipairs(sides) do self:change(side, -sign * px) end
            self:refresh()
        end
    end
    local rows = { { b(_("Stretch sides  (+ out, − in)")) } }
    for _, side in ipairs(SIDES) do
        local a = plugin.adjust
        local px = a[side] or ((side == "left" or side == "right") and a.sx or a.sy) or 0
        local mm = -px / pxPerMm()
        if math.abs(mm) < 0.05 then mm = 0 end
        rows[#rows+1] = { b("−", stretch({ side }, -1)),
            b(string.format("%s: %+.1f mm", SIDE_NAMES[side], mm)),
            b("+", stretch({ side }, 1)) }
    end
    rows[#rows+1] = { b("−", stretch(SIDES, -1)), b(_("All sides")), b("+", stretch(SIDES, 1)) }
    local steps = {}
    for i, mm in ipairs(MM_STEPS) do
        local text = string.format("%g mm", mm)
        if mm == self.step_mm then text = "● " .. text end
        steps[i] = b(text, function() self.step_mm = mm; self:refresh() end)
    end
    rows[#rows+1] = steps
    rows[#rows+1] = {
        cancel,
        b(_("Reset sides"), function()
            local a = plugin.adjust
            a.left, a.right, a.top, a.bottom, a.sx, a.sy = nil, nil, nil, nil, nil, nil
            self:refresh()
        end),
        where,
        b(_("Back"), function()
            self.stretching, self.adjusting = false, true
            plugin:refit()
            self:refresh()
        end),
    }
    return rows
end

-- preset colors, fine tuning of red/green/blue, or any hex code
function Panel:colorRows(where, cancel)
    local plugin = self.plugin
    local function b(text, fn) return { text = text, callback = fn or function() end } end
    local function set(hex)
        return function() plugin.color = hex; self:refresh() end
    end
    local title = _("Frame color: ") .. (plugin.color or _("original"))
    if not Screen:isColorEnabled() then title = title .. _(" (color rendering is off)") end
    local rows = { { b(title) } }
    for i = 1, #COLORS, 4 do
        local row = {}
        for j = i, i + 3 do
            local name, hex = COLORS[j][1], COLORS[j][2]
            row[#row+1] = b(plugin.color == hex and "● " .. name or name, set(hex))
        end
        rows[#rows+1] = row
    end
    local r, g, bl = hexToRgb(plugin.color or "#000000")
    for i, name in ipairs(CHANNELS) do
        local function shift(by)
            return function()
                local c = { r, g, bl }
                c[i] = math.max(0, math.min(255, c[i] + by))
                set(rgbToHex(c[1], c[2], c[3]))()
            end
        end
        rows[#rows+1] = { b("−", shift(-17)), b(string.format("%s: %d", name, ({ r, g, bl })[i])),
            b("+", shift(17)) }
    end
    rows[#rows+1] = { b(_("Original"), set(nil)), b(_("Hex code…"), function() self:hexDialog() end) }
    rows[#rows+1] = { cancel, where, b(_("Back"), function() self.coloring = false; self:refresh() end) }
    return rows
end

function Panel:hexDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Color code, for example #1565C0"),
        input = self.plugin.color or "#",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("OK"), is_enter_default = true, callback = function()
                local r, g, b = hexToRgb(dialog:getInputText())
                if not r then
                    UIManager:show(InfoMessage:new{ text = _("Enter 6 characters, 0-9 or A-F."), timeout = 2 })
                    return
                end
                UIManager:close(dialog)
                self.plugin.color = rgbToHex(r, g, b)
                self:refresh()
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Panel:paintTo(bb, x, y)
    local size = self.box:getSize()
    local top = self.at_top and math.floor(self.dimen.h * 0.07)
        or self.dimen.h - size.h - math.floor(self.dimen.h * 0.07)
    self.box:paintTo(bb, x + math.floor((self.dimen.w - size.w) / 2), y + top)
end

function Panel:refresh()
    self:build()
    self.dithered = self.plugin.color ~= nil -- asks color e-ink for a color refresh
    UIManager:setDirty("all", "ui")
end

function Panel:step(by)
    self.index = (self.index - 1 + by) % #self.files + 1
    self.plugin.current = self.files[self.index]:sub(#self.plugin.root + 2)
    self.plugin:refit()
    self:refresh()
end

-- moving and resizing only redraws the frame; text is re-laid out on Done/Apply
function Panel:change(key, step)
    local a = self.plugin.adjust
    local value = a[key]
    if not value then
        if key == "zoom" then value = 100
        elseif key == "left" or key == "right" then value = a.sx or 0
        elseif key == "top" or key == "bottom" then value = a.sy or 0
        else value = 0 end
    end
    value = value + step
    if key == "zoom" then value = math.max(50, math.min(150, value))
    elseif key == "text" then value = math.max(-100, math.min(250, value))
    elseif key ~= "dx" and key ~= "dy" then value = math.max(-200, math.min(400, value)) end
    a[key] = value
    if key == "text" then self.plugin:refit() end
    UIManager:setDirty("all", "ui")
end

function Panel:onSwipe(_, ges)
    if self.stretching or self.coloring then return true end -- no accidental moves while fine-tuning
    if not self.adjusting then
        if ges.direction == "west" then self:step(1) elseif ges.direction == "east" then self:step(-1) end
        return true
    end
    -- swipe anywhere to drag the frame that far
    local d, a = ges.direction, self.plugin.adjust
    local dist = math.floor(ges.distance or 40)
    if d:match("east") then a.dx = (a.dx or 0) + dist elseif d:match("west") then a.dx = (a.dx or 0) - dist end
    if d:match("south") then a.dy = (a.dy or 0) + dist elseif d:match("north") then a.dy = (a.dy or 0) - dist end
    UIManager:setDirty("all", "ui")
    return true
end

-- keep page turns and menus from reacting while the panel is open
function Panel:onGesture(ev)
    InputContainer.onGesture(self, ev)
    return true
end

function Panel:finish(keep)
    UIManager:close(self)
    self.plugin:endPreview(keep)
end

local BookFrames = InputContainer:extend{ name = "titanicbookframes", is_doc_only = true }

function BookFrames:init()
    self.root = self.path .. "/frames"
    local ok, insets = pcall(dofile, self.path .. "/insets.lua")
    self.insets = ok and insets or {}
    local ok2, renamed = pcall(dofile, self.path .. "/renamed.lua")
    self.renamed = ok2 and renamed or {}
    self.ui.menu:registerToMainMenu(self)
    self.ui.view:registerViewModule("titanicbookframes", self)
end

function BookFrames:onReaderReady()
    self.current = self.ui.doc_settings:readSetting("bookframe")
    self.color = self.ui.doc_settings:readSetting("bookframe_color")
    self.adjust = copy(self.ui.doc_settings:readSetting("bookframe_adjust"))
    if self.current then
        self.current = self:resolve(self.current)
        if not self.current then self:setMargins(nil) end -- file gone: restore old margins
    end
end

-- screen rotated or resized: recalculate the text margins for the new shape
function BookFrames:onSetDimensions()
    if not self.current then return end
    UIManager:nextTick(function()
        if self.current and self.ui.document then self:refit() end
    end)
end

-- books and presets saved before the PNG conversion still point at .svg files
function BookFrames:resolve(rel)
    if exists(self.root .. "/" .. rel) then return rel end
    local png = rel:gsub("%.[sS][vV][gG]$", ".png")
    if exists(self.root .. "/" .. png) then return png end
    local new = self.renamed[png]
    if new and exists(self.root .. "/" .. new) then return new end
end

-- called by ReaderView on every page repaint
function BookFrames:paintTo(bb, x, y)
    if not self.current then return end
    local _, _, fw, fh = frameBox(self.adjust)
    local key = self.current .. fw .. "x" .. fh
    if self.key ~= key then
        self:freeFrame()
        self.frame, self.key = loadFrame(self.root .. "/" .. self.current, fw, fh), key
    end
    if not self.frame then return end
    if self.color ~= self.tint_color then
        self:freeTint()
        if self.color then self.tint = tintFrame(self.frame, self.color) end
        self.tint_color = self.color
    end
    if self.tint and self.ui.view.dialog then self.ui.view.dialog.dithered = true end
    paintFrame(bb, x, y, self.frame, self.adjust, self.tint or self.frame.img)
end

function BookFrames:freeTint()
    if self.tint then self.tint:free() end
    self.tint, self.tint_color = nil, nil
end

function BookFrames:freeFrame()
    self:freeTint()
    if self.frame then self.frame.img:free() end
    self.frame, self.key = nil, nil
end

-- widen the margins of reflowable books (EPUB, MOBI...) so text clears the frame
function BookFrames:setMargins(rel, margins)
    if not self.ui.rolling then return end
    local conf, settings = self.ui.document.configurable, self.ui.doc_settings
    local old = settings:readSetting("bookframe_old_margins")
    if not old then
        old = { h = { unpack(conf.h_page_margins) }, t = conf.t_page_margin, b = conf.b_page_margin }
        settings:saveSetting("bookframe_old_margins", old)
    end
    local h, t, b = old.h, old.t, old.b
    if rel and margins then
        h, t, b = { unpack(margins.h) }, margins.t, margins.b
    elseif rel then
        local i = self.insets[rel] or { 80, 80, 80, 80 }
        local unit = Screen:scaleBySize(1000) / 1000
        local extra = self.adjust and self.adjust.text or 0
        local fx, fy, fw, fh = frameBox(self.adjust)
        local W, H = Screen:getWidth(), Screen:getHeight()
        local function m(px) return math.max(0, math.ceil(px / unit)) end
        local kx, ky = fw / 1264, fh / 1680
        h = { m(i[1] * kx + fx + extra), m(i[2] * kx + W - fx - fw + extra) }
        t = m(i[3] * ky + fy + extra)
        b = m(i[4] * ky + H - fy - fh + extra)
    else
        settings:delSetting("bookframe_old_margins")
    end
    local now = conf.h_page_margins
    if now[1] == h[1] and now[2] == h[2] and conf.t_page_margin == t and conf.b_page_margin == b then return end
    conf.h_page_margins, conf.t_page_margin, conf.b_page_margin = h, t, b
    self.ui:handleEvent(Event:new("SetPageHorizMargins", h))
    self.ui:handleEvent(Event:new("SetPageTopMargin", t))
    self.ui:handleEvent(Event:new("SetPageBottomMargin", b))
end

function BookFrames:apply(rel, margins, adjust)
    self.current = rel
    if not rel then self:freeFrame() end -- release the image memory
    if adjust then self.adjust = copy(adjust) end
    self.ui.doc_settings:saveSetting("bookframe", rel)
    self.ui.doc_settings:saveSetting("bookframe_adjust", self.adjust)
    self.ui.doc_settings:saveSetting("bookframe_color", self.color)
    self:setMargins(rel, margins)
    UIManager:setDirty("all", "full")
end

-- update text margins to match the frame being shown
function BookFrames:refit()
    self:setMargins(self.current)
end

function BookFrames:startPreview(files, index, adjusting, stretching, coloring)
    self:closeMenus()
    local conf = self.ui.rolling and self.ui.document.configurable
    self.before = { frame = self.current, color = self.color, adjust = copy(self.adjust),
        margins = conf and { h = { unpack(conf.h_page_margins) }, t = conf.t_page_margin, b = conf.b_page_margin },
        had_old = self.ui.doc_settings:readSetting("bookframe_old_margins") ~= nil }
    self.current = files[index]:sub(#self.root + 2)
    self:refit()
    UIManager:show(Panel:new{ plugin = self, files = files, index = index,
        adjusting = adjusting, stretching = stretching,
        coloring = coloring, dithered = self.color ~= nil })
    UIManager:setDirty("all", "full")
end

function BookFrames:endPreview(keep)
    local before = self.before
    if keep then return self:apply(self.current) end
    self.current, self.adjust, self.color = before.frame, before.adjust, before.color
    if not self.current then self:freeFrame() end
    if before.margins then
        self:setMargins("restore", before.margins)
        if not before.had_old then self.ui.doc_settings:delSetting("bookframe_old_margins") end
    end
    UIManager:setDirty("all", "full")
end

-- every frame in the same folder as the current one, and where the current one is
function BookFrames:siblings()
    local path = self.root .. "/" .. self.current
    local dir = path:match("^(.*)/")
    local _, files = self:list(dir)
    local paths, index = {}, nil
    for i, name in ipairs(files) do
        paths[i] = dir .. "/" .. name
        if paths[i] == path then index = i end
    end
    if not index then return { path }, 1 end
    return paths, index
end

function BookFrames:previewCurrent(adjusting, stretching, coloring)
    local paths, index = self:siblings()
    self:startPreview(paths, index, adjusting, stretching, coloring)
end

function BookFrames:previewFolder(dir)
    local _, files = self:list(dir)
    if #files == 0 then
        UIManager:show(InfoMessage:new{ text = _("Open the folder to reach its sub-folders.") })
        return
    end
    local paths, index = {}, 1
    for i, name in ipairs(files) do
        paths[i] = dir .. "/" .. name
        if self.current and paths[i] == self.root .. "/" .. self.current then index = i end
    end
    self:startPreview(paths, index)
end

function BookFrames:list(dir)
    local folders, files = {}, {}
    if lfs.attributes(dir, "mode") == "directory" then
        for name in lfs.dir(dir) do
            local path = dir .. "/" .. name
            if name:sub(1, 1) ~= "." then
                if lfs.attributes(path, "mode") == "directory" then
                    table.insert(folders, name)
                elseif name:lower():match("%.png$") or name:lower():match("%.svg$") then
                    table.insert(files, name)
                end
            end
        end
    end
    -- sort numbers by value, so that 2 comes before 10
    local function key(s) return (s:lower():gsub("%d+", function(d) return string.format("%08d", tonumber(d)) end)) end
    local function natural(a, b) return key(a) < key(b) end
    table.sort(folders, natural)
    table.sort(files, natural)
    return folders, files
end

function BookFrames:browse(dir)
    local folders, files = self:list(dir)
    if #folders + #files == 0 then
        UIManager:show(InfoMessage:new{ text = _("No frames found in ") .. dir })
        return
    end
    local items, paths, menu = {}, {}, nil
    for _, name in ipairs(folders) do
        table.insert(items, { text = name:gsub("_", " ") .. "  ›",
            callback = function() self:browse(dir .. "/" .. name) end,
            hold = function() self:previewFolder(dir .. "/" .. name) end })
    end
    for _, name in ipairs(files) do table.insert(paths, dir .. "/" .. name) end
    for index, name in ipairs(files) do
        table.insert(items, { text = name:gsub("%.%w+$", ""):gsub("_", " "),
            callback = function() self:startPreview(paths, index) end,
            hold = function() self:startPreview(paths, index) end })
    end
    menu = Menu:new{ title = dir == self.root and _("Frame folders") or dir:match("[^/]+$"),
        item_table = items, is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight() }
    menu.onMenuHold = function(_, item)
        if item.hold then item.hold() end
        return true
    end
    menu.close_callback = function()
        UIManager:close(menu)
        for i = #(self.menus or {}), 1, -1 do
            if self.menus[i] == menu then table.remove(self.menus, i) end
        end
    end
    self.menus = self.menus or {}
    table.insert(self.menus, menu)
    UIManager:show(menu)
end

function BookFrames:closeMenus()
    for _, menu in ipairs(self.menus or {}) do UIManager:close(menu) end
    self.menus = {}
end

-- presets are shared by all books
function BookFrames:presets()
    return G_reader_settings:readSetting("bookframes_presets") or {}
end

function BookFrames:storePreset(name, preset)
    local presets = self:presets()
    presets[name] = preset -- nil deletes it
    G_reader_settings:saveSetting("bookframes_presets", presets)
    G_reader_settings:flush()
end

function BookFrames:savePresetDialog()
    local preset = { frame = self.current, adjust = copy(self.adjust), color = self.color }
    local dialog
    local function save(name)
        UIManager:close(dialog)
        self:storePreset(name, preset)
        UIManager:show(InfoMessage:new{ text = _("Preset saved: ") .. name, timeout = 2 })
    end
    dialog = InputDialog:new{
        title = _("Preset name"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local name = dialog:getInputText()
                if name == "" then return end
                if not self:presets()[name] then return save(name) end
                UIManager:show(ConfirmBox:new{ text = _("Replace the preset with this name?"),
                    ok_text = _("Replace"), ok_callback = function() save(name) end })
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function BookFrames:presetItems()
    local items = {
        { text = _("Save current frame as preset"),
          enabled_func = function() return self.current ~= nil end,
          callback = function() self:savePresetDialog() end,
          separator = true },
    }
    local names = {}
    for name in pairs(self:presets()) do table.insert(names, name) end
    table.sort(names)
    for _, name in ipairs(names) do
        table.insert(items, { text = name,
            callback = function()
                local preset = self:presets()[name]
                if not preset then return end
                local frame = self:resolve(preset.frame)
                if not frame then
                    UIManager:show(InfoMessage:new{ text = _("The frame file for this preset is missing.") })
                    return
                end
                self.color = preset.color
                self:apply(frame, not preset.adjust and preset.margins or nil, preset.adjust or {})
            end,
            hold_callback = function(touchmenu)
                UIManager:show(ConfirmBox:new{ text = _("Delete preset: ") .. name,
                    ok_text = _("Delete"), ok_callback = function()
                        self:storePreset(name, nil)
                        if touchmenu then
                            touchmenu.item_table = self:presetItems()
                            touchmenu:updateItems()
                        end
                    end })
            end })
    end
    return items
end

function BookFrames:addToMainMenu(menu_items)
    menu_items.titanicbookframes = {
        text = _("Titanic Book Frames"),
        sorting_hint = "typeset",
        sub_item_table = {
            { text = _("Choose a frame"), callback = function() self:browse(self.root) end },
            { text = _("Browse frames in current folder"),
              enabled_func = function() return self.current ~= nil end,
              callback = function() self:previewCurrent() end },
            { text = _("Move, resize and margins"),
              enabled_func = function() return self.current ~= nil end,
              callback = function() self:previewCurrent(true) end },
            { text = _("Stretch sides (mm)"),
              enabled_func = function() return self.current ~= nil end,
              callback = function() self:previewCurrent(false, true) end },
            { text = _("Frame color (color e-ink)"),
              enabled_func = function() return self.current ~= nil end,
              callback = function() self:previewCurrent(false, false, true) end },
            { text = _("Presets"), sub_item_table_func = function() return self:presetItems() end },
            { text = _("Remove frame from this book"),
              enabled_func = function() return self.current ~= nil end,
              callback = function() self.adjust, self.color = {}, nil; self:apply(nil) end },
        },
    }
end

function BookFrames:onCloseDocument()
    self:freeFrame()
end

return BookFrames
