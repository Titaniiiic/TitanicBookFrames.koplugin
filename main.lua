local Blitbuffer = require("ffi/blitbuffer")
local ffi = require("ffi")
local ButtonTable = require("ui/widget/buttontable")
local FrameContainer = require("ui/widget/container/framecontainer")
local Device = require("device")
local ImageWidget = require("ui/widget/imagewidget")
local TextWidget = require("ui/widget/textwidget")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local VerticalGroup = require("ui/widget/verticalgroup")
local Font = require("ui/font")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local RenderImage = require("ui/renderimage")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local ConfirmBox = require("ui/widget/confirmbox")
local ButtonDialog = require("ui/widget/buttondialog")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local _ = dofile(DIR .. "i18n.lua")
local movable = dofile(DIR .. "movable.lua")
local Screen = Device.screen

local SIDES = { "left", "right", "top", "bottom" }
local SIDE_NAMES = { left = "Left", right = "Right", top = "Top", bottom = "Bottom" }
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

-- screen space reserved for status bars (px), set by the clearance option
local clear = { top = 0, bottom = 0 }

-- adjust: left/right/top/bottom = pull that side in (negative = stretch out),
-- zoom = percent, dx/dy = move, text = extra text margin (screen px),
-- text_top/text_bottom = extra on that side only
local function frameBox(adjust)
    local a = adjust or {}
    local W, H = Screen:getWidth(), Screen:getHeight() - clear.top - clear.bottom
    -- sides can hold fractions of a pixel (millimetre steps), so round here
    local l, r = round(a.left or a.sx or 0), round(a.right or a.sx or 0)
    local t, b = round(a.top or a.sy or 0), round(a.bottom or a.sy or 0)
    local z = (a.zoom or 100) / 100
    local w, h = W - l - r, H - t - b
    local zw, zh = math.floor(w * z), math.floor(h * z)
    return math.floor(l + (w - zw) / 2) + (a.dx or 0), math.floor(clear.top + t + (h - zh) / 2) + (a.dy or 0), zw, zh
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
    { "Red", "#C62828" }, { "Orange", "#EF6C00" }, { "Gold", "#B8860B" }, { "Green", "#2E7D32" },
    { "Teal", "#00838F" }, { "Blue", "#1565C0" }, { "Purple", "#6A1B9A" }, { "Pink", "#D81B60" },
    { "Brown", "#6D4C41" }, { "Navy", "#1A237E" }, { "Maroon", "#800000" }, { "Black", "#000000" },
}
local CHANNELS = { "Red", "Green", "Blue" }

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

local function invertFrame(frame, src)
    local out = Blitbuffer.new(src:getWidth(), src:getHeight(), Blitbuffer.TYPE_BBRGB32)
    local rects = frame.rects
    for i = 0, frame.n - 1, 4 do
        for y = rects[i+1], rects[i+1] + rects[i+3] - 1 do
            for x = rects[i], rects[i] + rects[i+2] - 1 do
                local px = src:getPixel(x, y)
                local c, q = px:getColorRGB32(), out:getPixelP(x, y)
                q[0].r, q[0].g, q[0].b = 255 - c.r, 255 - c.g, 255 - c.b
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

local function setting(key) return G_reader_settings:readSetting("bookframes_" .. key) end
local function enabled(key) return G_reader_settings:isTrue("bookframes_" .. key) end
local function store(key, value)
    G_reader_settings:saveSetting("bookframes_" .. key, value)
    G_reader_settings:flush()
end

-- "off", "shrink" (frame around the overlays) or "inside" (overlays inside the frame)
local function clearanceMode()
    return setting("clearance_mode") or (enabled("clearance") and "shrink" or "off")
end

local function frameNight()
    if Screen.night_mode then return not enabled("night_keep") end
    return enabled("night_day")
end

local function toggleFrameNight()
    G_reader_settings:flipNilOrFalse(Screen.night_mode and "bookframes_night_keep" or "bookframes_night_day")
    UIManager:setDirty("all", "full")
end

-- Control panel shown on top of the open book
local Panel = InputContainer:extend{ plugin = nil, files = nil, index = 1, adjusting = false, stretching = false, coloring = false, texting = false, choosing = false,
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
        self.at_top, self.movable = not self.at_top, nil
        self:refresh()
    end)
    local cancel = b(_("Cancel"), function() self:finish(false) end)
    local rows
    if self.choosing then
        local text = b(" " .. _("Text Adjust"), function()
            self.choosing, self.texting = false, true
            plugin:refit()
            self:refresh()
        end)
        text.enabled = plugin.ui.rolling ~= nil -- PDFs and comics have no text margins
        rows = {
            { text, b("\239\129\135 " .. _("Frame Adjust"), function()
                self.choosing, self.adjusting = false, true
                plugin:refit()
                self:refresh()
            end) },
            { b(_("‹ Back"), function() self.choosing = false; self:refresh() end), where },
        }
    elseif self.texting then
        rows = self:textRows(where, cancel)
    elseif self.coloring then
        rows = self:colorRows(where, cancel)
    elseif self.stretching then
        rows = self:stretchRows(where, cancel)
    elseif self.adjusting then
        rows = {
            { b("←", nudge("dx", -5)), b("↑", nudge("dy", -5)), b("↓", nudge("dy", 5)), b("→", nudge("dx", 5)) },
            { b(_("Stretch sides (mm)…"), function() self.stretching = true; self:refresh() end) },
            { b(_("Zoom −"), nudge("zoom", -1)), b(_("Zoom +"), nudge("zoom", 1)) },
            { cancel, b(_("Reset"), function()
                  local a = plugin.adjust -- text margins have their own dialog
                  plugin.adjust = { text = a.text, text_left = a.text_left, text_right = a.text_right,
                      text_top = a.text_top, text_bottom = a.text_bottom }
                  plugin:refit(); self:refresh() end), where,
              b(_("Apply"), function() self:finish(true) end) },
        }
    else
        local name = self.files[self.index]:match("([^/]+)%.%w+$"):gsub("_", " ")
        rows = {
            { b(_("◀ Previous"), function() self:step(-1) end), b(_("Next ▶"), function() self:step(1) end) },
            { b(string.format("%s  (%d/%d)", name, self.index, #self.files), function() end) },
            self:extraRow(),
            -- the folder list, on top of this dialog; closing it comes back here
            { b(plugin:isFavorite(self.files[self.index]) and _("★ Favorite") or _("☆ Add to favorites"),
                  function() plugin:toggleFavorite(self.files[self.index]); self:refresh() end),
              b((enabled("fast_browse") and "☑ " or "☐ ") .. _("Fast Browse"), function() self:toggleFastBrowse() end) },
            { b(" " .. _("Adjust"), function() self.choosing = true; self:refresh() end),
              b(" " .. _("Color"), function() self.coloring = true; self:refresh() end), where },
            { cancel, b(_("Apply"), function() self:finish(true) end) },
        }
    end
    local width = math.floor(self.dimen.w * 0.92)
    movable(self, ButtonTable:new{ width = width, buttons = rows, show_parent = self }, 3, 8)
end

-- text margins in millimetres: + moves the text inwards, - outwards over the frame
function Panel:textRows(where, cancel)
    local plugin = self.plugin
    local function b(text, fn) return { text = text, callback = fn or function() end } end
    local rows = { { b(_("Text margins  (+ in, − out)")) } }
    local function row(key, label)
        local mm = (plugin.adjust[key] or 0) / pxPerMm()
        if math.abs(mm) < 0.05 then mm = 0 end
        local function move(sign)
            return function() self:change(key, sign * self.step_mm * pxPerMm()); self:refresh() end
        end
        rows[#rows+1] = { b("−", move(-1)), b(string.format("%s: %+.1f mm", label, mm)), b("+", move(1)) }
    end
    for _i, side in ipairs(SIDES) do row("text_" .. side, _(SIDE_NAMES[side])) end
    row("text", _("All Text"))
    local steps = {}
    for i, mm in ipairs(MM_STEPS) do
        steps[i] = b((mm == self.step_mm and "● " or "") .. string.format("%g mm", mm),
            function() self.step_mm = mm; self:refresh() end)
    end
    rows[#rows+1] = steps
    rows[#rows+1] = { cancel,
        b(_("Reset"), function()
            local a = plugin.adjust
            a.text, a.text_left, a.text_right, a.text_top, a.text_bottom = nil, nil, nil, nil, nil
            plugin:refit(); self:refresh()
        end),
        where,
        b(_("Apply"), function() self:finish(true) end) }
    return rows
end

-- the frame folders and the frame night mode switch
function Panel:extraRow()
    local plugin, path = self.plugin, self.files[self.index]
    local row = { { text = _("▦ See all frames"), callback = function() plugin:browse(plugin.root) end } }
    row[2] = { text = frameNight() and "☾ " .. _("Frame night mode: on") or "☾ " .. _("Frame night mode: off"),
        callback = function()
            toggleFrameNight()
            self:refresh()
        end }
    return row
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
    for _i, side in ipairs(SIDES) do
        local a = plugin.adjust
        local px = a[side] or ((side == "left" or side == "right") and a.sx or a.sy) or 0
        local mm = -px / pxPerMm()
        if math.abs(mm) < 0.05 then mm = 0 end
        rows[#rows+1] = { b("−", stretch({ side }, -1)),
            b(string.format("%s: %+.1f mm", _(SIDE_NAMES[side]), mm)),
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
        b(_("Apply"), function() self:finish(true) end),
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
            row[#row+1] = b((plugin.color == hex and "● " or "") .. _(name), set(hex))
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
        rows[#rows+1] = { b("−", shift(-17)), b(string.format("%s: %d", _(name), ({ r, g, bl })[i])),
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
            { text = _("‹ Back"), id = "close", callback = function() UIManager:close(dialog) end },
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

-- dotted lines where the text margins are now, drawn like the status bar clearance ones
function Panel:paintMargins(bb, x, y)
    local ui = self.plugin.ui
    if not ui.rolling then return end
    local conf, footer = ui.document.configurable, ui.view.footer
    local W, H = self.dimen.w, self.dimen.h
    -- the same sums KOReader makes when it lays out the page
    local bottom = Screen:scaleBySize(conf.b_page_margin)
        + (footer.reclaim_height and 0 or footer:getHeight())
    local left = Screen:scaleBySize(conf.h_page_margins[1])
    local right = W - Screen:scaleBySize(conf.h_page_margins[2]) - 4
    local top = Screen:scaleBySize(conf.t_page_margin) + self.plugin:zenTop()
    bottom = H - bottom - 4
    for _, at in ipairs({ left, right }) do
        for p = 0, H - 1, 40 do bb:paintRect(x + at, y + p, 4, 24, Blitbuffer.COLOR_BLACK) end
    end
    for _, at in ipairs({ top, bottom }) do
        for p = 0, W - 1, 40 do bb:paintRect(x + p, y + at, 24, 4, Blitbuffer.COLOR_BLACK) end
    end
end

function Panel:paintTo(bb, x, y)
    if self.texting then self:paintMargins(bb, x, y) end
    local size = self.box:getSize()
    local top = self.at_top and math.floor(self.dimen.h * 0.07)
        or self.dimen.h - size.h - math.floor(self.dimen.h * 0.07)
    self.movable:paintTo(bb, x + math.floor((self.dimen.w - size.w) / 2), y + top)
end

function Panel:refresh()
    self:build()
    self.dithered = self.plugin.color ~= nil -- asks color e-ink for a color refresh
    UIManager:setDirty("all", "ui")
end

-- while on, browsing changes the frame only; the text is laid out on Apply
function Panel:toggleFastBrowse()
    G_reader_settings:flipNilOrFalse("bookframes_fast_browse")
    G_reader_settings:flush()
    if not enabled("fast_browse") then self.plugin:refit() end
    self:refresh()
end

function Panel:step(by)
    self.index = (self.index - 1 + by) % #self.files + 1
    self.plugin.current = self.files[self.index]:sub(#self.plugin.root + 2)
    self.plugin:updateClearance()
    if not enabled("fast_browse") then self.plugin:refit() end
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
    elseif key:match("^text") then value = math.max(-400, math.min(400, value))
    elseif key ~= "dx" and key ~= "dy" then value = math.max(-200, math.min(400, value)) end
    a[key] = value
    if key:match("^text") then self.plugin:refit() end
    UIManager:setDirty("all", "ui")
end

function Panel:onSwipe(_, ges)
    -- only browsing reacts to swipes, so fine-tuning can't move anything by accident
    if self.adjusting or self.stretching or self.coloring or self.texting or self.choosing then return true end
    if ges.direction == "west" then self:step(1) elseif ges.direction == "east" then self:step(-1) end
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

local BOOK_TYPES = { epub = true, kepub = true, mobi = true, azw = true, azw3 = true, fb2 = true,
    pdf = true, djvu = true, cbz = true, cbr = true, txt = true }

-- one thumbnail: tap previews it, long-press stars it
local Cell = InputContainer:extend{ grid = nil, path = nil, index = 1, w = 100, h = 100 }

function Cell:init()
    local plugin = self.grid.plugin
    local label = self.path:match("([^/]+)%.%w+$"):gsub("_", " ")
    if plugin:isFavorite(self.path) then label = "★ " .. label end
    local text = TextWidget:new{ text = label, face = Font:getFace("xx_smallinfofont"), max_width = self.w - 12 }
    self[1] = FrameContainer:new{ bordersize = 1, padding = 4, background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            ImageWidget:new{ file = self.path, width = self.w - 10, height = self.h - 10 - text:getSize().h,
                scale_factor = 0, alpha = true,
                file_do_cache = false }, -- freed with the page, not kept in the image cache
            text,
        } }
    self.dimen = Geom:new{ x = 0, y = 0, w = self.w, h = self.h }
    local function range() return self.dimen end
    self.ges_events = {
        TapCell = { GestureRange:new{ ges = "tap", range = range } },
        HoldCell = { GestureRange:new{ ges = "hold", range = range } },
    }
end

function Cell:onTapCell()
    local grid = self.grid
    grid.plugin:startPreview(grid.paths, self.index)
    return true
end

function Cell:onHoldCell()
    self.grid.plugin:toggleFavorite(self.path)
    self.grid:refresh()
    return true
end

local Grid = InputContainer:extend{ plugin = nil, paths = nil, page = 1, cols = 3, rows = 3 }

function Grid:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.ges_events = { Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } } }
    self:build()
end

-- full-size frame images are large: release a page's memory before loading the next one
function Grid:freePage()
    if self[1] then
        self[1]:free()
        self[1] = nil
    end
    collectgarbage()
    collectgarbage()
end

function Grid:onCloseWidget()
    self:freePage()
end

function Grid:build()
    self:freePage()
    local cols, per_page = self.cols, self.cols * self.rows
    local pages = math.ceil(#self.paths / per_page)
    local buttons = {
        { text = "◀", callback = function() self:turn(-1) end },
        { text = string.format("%d / %d", self.page, pages), callback = function() end },
        { text = "▶", callback = function() self:turn(1) end },
        { text = _("‹ Back"), callback = function() self.plugin:closeMenu(self) end },
    }
    -- an owner with closeAll (chapter art): Back goes up one level, Close leaves the browser
    if self.plugin.closeAll then
        buttons[4] = { text = _("‹ Back"), callback = function() self.plugin:back(self) end }
        buttons[5] = { text = _("Close"), callback = function() self.plugin:closeAll() end }
    end
    local nav = ButtonTable:new{ width = self.dimen.w, show_parent = self, buttons = { buttons } }
    local w = math.floor(self.dimen.w / cols)
    local h = math.floor((self.dimen.h - nav:getSize().h) / self.rows)
    local column = VerticalGroup:new{ align = "left" }
    local row
    for i = 1, per_page do
        local index = (self.page - 1) * per_page + i
        if not self.paths[index] then break end
        if (i - 1) % cols == 0 then
            row = HorizontalGroup:new{}
            table.insert(column, row)
        end
        table.insert(row, Cell:new{ grid = self, path = self.paths[index], index = index, w = w, h = h })
    end
    self[1] = FrameContainer:new{ background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0,
        width = self.dimen.w, height = self.dimen.h, VerticalGroup:new{ column, nav } }
end

function Grid:refresh()
    self:build()
    UIManager:setDirty(self, "ui")
end

function Grid:turn(by)
    local pages = math.ceil(#self.paths / (self.cols * self.rows))
    self.page = (self.page - 1 + by) % pages + 1
    self:refresh()
end

function Grid:onSwipe(_, ges)
    if ges.direction == "west" then self:turn(1) elseif ges.direction == "east" then self:turn(-1) end
    return true
end

local BookFrames = InputContainer:extend{ name = "titanicbookframes", is_doc_only = true }

function BookFrames:init()
    self.root = self.path .. "/frames"
    -- chapter art has its own color, picked the same way
    self.palette = { colors = COLORS, channels = CHANNELS, toRgb = hexToRgb, toHex = rgbToHex }
    local ok, insets = pcall(dofile, self.path .. "/insets.lua")
    self.insets = ok and insets or {}
    local ok2, renamed = pcall(dofile, self.path .. "/renamed.lua")
    self.renamed = ok2 and renamed or {}
    clear.top, clear.bottom = 0, 0
    self.bk_top, self.bk_bottom = 0, 0
    local ok3, art = pcall(function()
        local art = dofile(self.path .. "/chapterart.lua").new(self)
        art:hook()
        return art
    end)
    if not ok3 then
        -- keep the frames working and show what went wrong
        local problem = tostring(art)
        require("logger").warn("titanicbookframes: chapter art failed:", problem)
        art = { refresh = function() end, free = function() end,
            customize = function() UIManager:show(InfoMessage:new{ text = problem }) end }
    end
    self.chapter_art = art
    self.ui.menu:registerToMainMenu(self)
    self.ui.view:registerViewModule("titanicbookframes", self)
    self:guardBookmark()
    self.frame_box = frameBox
    self.frame_lock = dofile(self.path .. "/framelock.lua")
    self.frame_lock.attach(self)
end

-- Book Nook Charms frees the bookmark icon before asking KOReader to set it up, but KOReader
-- only builds a new one when the size changes. A new frame changes the margins and often keeps
-- the size, leaving a freed icon behind. So always have it built anew.
function BookFrames:guardBookmark()
    local dogear = self.ui.view.dogear
    if not dogear or not dogear.setupDogear then return end
    local ReaderDogear = require("apps/reader/modules/readerdogear")
    dogear.setupDogear = function(d, size)
        d.dogear_size = nil
        -- looked up on each call, so a charm plugin's patch applies whenever it was made
        return ReaderDogear.setupDogear(d, size)
    end
end

-- KOReader only listens for status bar taps at the very bottom of the screen. When the bar is drawn
-- inside the frame, a tap on it could turn the page, so treat a tap on the bar itself as a status bar tap.
function BookFrames:registerFooterTap()
    if not Device:isTouchDevice() then return end
    self.ui:registerTouchZones({ {
        id = "titanicbookframes_footer_tap",
        ges = "tap",
        screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
        overrides = { "readerfooter_tap", "tap_forward", "tap_backward",
            "readerconfigmenu_ext_tap", "readerconfigmenu_tap" },
        handler = function(ges)
            local footer = self.ui.view.footer
            -- where the bar was last drawn, which also tells where to tap to bring it back
            local d = footer.footer_content and footer.footer_content.dimen
            if not self.shift or not d or d.h == 0 then return end
            local pad = Screen:scaleBySize(10)
            if ges.pos.y >= d.y - pad and ges.pos.y <= d.y + d.h + pad then
                return footer:TapFooter(ges)
            end
        end,
    } })
end

function BookFrames:runUpdate(quiet)
    dofile(self.path .. "/update.lua")(self.path, dofile(self.path .. "/_meta.lua").version, _, quiet)
end

function BookFrames:onReaderReady()
    -- a few seconds after opening, so the page shows first
    self.update_task = function()
        if self.ui.document then self:runUpdate(true) end
    end
    UIManager:scheduleIn(5, self.update_task)
    self:registerFooterTap()
    local ds = self.ui.doc_settings
    local file = self.ui.document.file
    -- start from the Bookends space measured last time, so opening the book doesn't change the margins
    local saved = ds:readSetting("bookframe_bookends")
    if saved and saved.h == Screen:getHeight() then
        self.bk_top, self.bk_bottom = saved.top, saved.bottom
    end
    local assigned = (setting("assigned") or {})[file]
    local choice = assigned
    local inherited
    if not choice and ds:readSetting("bookframe") == nil and ds:readSetting("percent_finished") == nil then
        -- first time this book is opened: series or folder default, then the one for new books
        inherited = self:defaultFor(file)
        choice = inherited or setting("default")
    end
    if choice then
        ds:saveSetting("bookframe", choice.frame)
        ds:saveSetting("bookframe_color", choice.color)
        ds:saveSetting("bookframe_adjust", copy(choice.adjust))
        if (assigned or inherited) and (setting("rotate") or "off") ~= "off" then
            ds:saveSetting("bookframe_pinned", true)
        end
        if assigned then
            local all = setting("assigned")
            all[file] = nil
            store("assigned", all)
        end
    end
    self.color = ds:readSetting("bookframe_color")
    self.adjust = copy(ds:readSetting("bookframe_adjust"))
    self.current = self:savedFrame()
    -- margins left wider by rotation last time need refitting even if rotation is now off
    local was_rotating = ds:readSetting("bookframe_rotated")
    self:startRotation()
    UIManager:nextTick(function()
        if not self.ui.document then return end
        self.chapter_art:refresh()
        if self.current and (choice or self.rotating_insets or was_rotating) then
            self:updateClearance()
            self:refit()
        elseif not self.current and ds:readSetting("bookframe_old_margins") then
            self:setMargins(nil) -- no frame any more: restore old margins
        end
    end)
end

-- the book's own choice; false in the settings means "no frame for this book"
function BookFrames:savedFrame()
    local rel = self.ui.doc_settings:readSetting("bookframe")
    if rel then return self:resolve(rel) end
end

function BookFrames:hidden()
    return self.ui.paging and enabled("skip_fixed") and not self.previewing
end

-- ---------- favorites ----------
function BookFrames:isFavorite(path)
    local favorites, rel = setting("favorites") or {}, path:sub(#self.root + 2)
    if favorites[rel] then return true end
    for old, new in pairs(self.renamed) do
        if new == rel and favorites[old] then return true end
    end
    return false
end

function BookFrames:toggleFavorite(path)
    local favorites = copy(setting("favorites"))
    local rel = path:sub(#self.root + 2)
    local on = not self:isFavorite(path)
    for old, new in pairs(self.renamed) do
        if new == rel then favorites[old] = nil end
    end
    favorites[rel] = on or nil
    store("favorites", favorites)
    -- starred from "Browse Frames": keep the open dialog's star up to date
    if self.previewing and self.panel then self.panel:refresh() end
end

function BookFrames:favoritePaths()
    local paths = {}
    for rel in pairs(setting("favorites") or {}) do
        local found = self:resolve(rel) -- follows renamed frames
        if found then table.insert(paths, self.root .. "/" .. found) end
    end
    table.sort(paths)
    return paths
end

-- owner: who handles taps and stars, the frames by default
function BookFrames:showGrid(paths, owner, cols, rows)
    if #paths == 0 then
        UIManager:show(InfoMessage:new{ text = _("No frames here yet. Long-press a frame to star it.") })
        return
    end
    local grid = Grid:new{ plugin = owner or self, paths = paths, cols = cols, rows = rows }
    self.menus = self.menus or {}
    table.insert(self.menus, grid)
    UIManager:show(grid)
end

function BookFrames:closeMenu(menu)
    UIManager:close(menu)
    for i = #(self.menus or {}), 1, -1 do
        if self.menus[i] == menu then table.remove(self.menus, i) end
    end
end

-- ---------- rotation ----------
-- the ticked sources: "favorites" and/or folder names
function BookFrames:rotationFolders()
    -- older versions saved a single folder name
    return setting("rotate_folders") or { [setting("rotate_folder") or "favorites"] = true }
end

function BookFrames:toggleRotationFolder(name)
    local chosen = copy(self:rotationFolders())
    chosen[name] = not chosen[name] or nil
    if not next(chosen) then
        UIManager:show(InfoMessage:new{ text = _("Keep at least one folder ticked."), timeout = 2 })
        return
    end
    store("rotate_folders", chosen)
    self:restartRotation()
end

-- the frames chosen inside a folder (by file name); nil means all of them
function BookFrames:rotationPicks(folder)
    local all = setting("rotate_picks")
    return all and all[folder]
end

-- tick a folder with all its frames (picks = nil) or only the chosen ones
function BookFrames:useRotationFolder(folder, picks)
    local all = copy(setting("rotate_picks"))
    all[folder] = picks
    store("rotate_picks", all)
    local chosen = copy(self:rotationFolders())
    chosen[folder] = true
    store("rotate_folders", chosen)
    self:restartRotation()
end

function BookFrames:rotationPool()
    local chosen = self:rotationFolders()
    local pool, seen = {}, {}
    local function add(path)
        if not seen[path] then
            seen[path] = true
            table.insert(pool, path)
        end
    end
    if chosen.favorites then
        for _, path in ipairs(self:favoritePaths()) do add(path) end
    end
    for _, folder in ipairs((self:list(self.root))) do
        if chosen[folder] then
            local dir = self.root .. "/" .. folder
            local subfolders, files = self:list(dir)
            local picks = self:rotationPicks(folder)
            for i, name in ipairs(files) do
                if not picks or picks[name] then add(dir .. "/" .. name) end
            end
        end
    end
    return pool
end

function BookFrames:pickFrame()
    local pool = self.pool
    local last = setting("last_rotated")
    local at = 0
    for i, path in ipairs(pool) do
        if path:sub(#self.root + 2) == last then at = i end
    end
    local i = at % #pool + 1
    if enabled("rotate_random") and #pool > 1 then
        i = math.random(#pool - (at > 0 and 1 or 0))
        if at > 0 and i >= at then i = i + 1 end -- never the same one twice in a row
    end
    local rel = pool[i]:sub(#self.root + 2)
    G_reader_settings:saveSetting("bookframes_last_rotated", rel) -- not flushed: spares the battery
    return rel
end

function BookFrames:startRotation()
    self.rotating_insets, self.turn_key = nil, nil
    local ds = self.ui.doc_settings
    if (setting("rotate") or "off") == "off" or ds:readSetting("bookframe_pinned")
            or ds:readSetting("bookframe") == false or self:hidden() then return end
    self.pool = self:rotationPool()
    if #self.pool == 0 then return end
    -- one set of margins that fits every frame in the pool, so changing frame never reflows the text
    local most = { 0, 0, 0, 0 }
    for _, path in ipairs(self.pool) do
        local i = self.insets[path:sub(#self.root + 2)] or { 80, 80, 80, 80 }
        for k = 1, 4 do most[k] = math.max(most[k], i[k]) end
    end
    self.rotating_insets = most
    ds:saveSetting("bookframe_rotated", true)
    self.current = self:pickFrame()
end

function BookFrames:onPageUpdate(pageno)
    if not self.rotating_insets or self.previewing then return end
    local mode, key = setting("rotate"), nil
    if mode == "page" then
        key = pageno
    elseif mode == "chapter" then
        key = self.ui.toc:getTocIndexByPage(pageno)
    else
        return
    end
    if self.turn_key and key ~= self.turn_key then
        self.current = self:pickFrame()
        -- place the status bars for the new frame before the page is painted
        if self:updateClearance() then
            UIManager:nextTick(function()
                if self.current and self.ui.document then self:refit() end
            end)
        end
        -- a new chapter gets a full flash; on every page that would be too much
        if mode == "chapter" then UIManager:setDirty("all", "full") end
    end
    self.turn_key = key
end

-- after a rotation setting changes
function BookFrames:restartRotation()
    self.current = self:savedFrame()
    self:startRotation()
    self:updateClearance()
    if not self.current then self:freeFrame() end
    if self.current or self.ui.doc_settings:readSetting("bookframe_old_margins") then self:refit() end
    UIManager:setDirty("all", "full")
end

-- the frame picker: shows each frame of a folder on the page, from a box mid-screen
local PickPanel = Panel:extend{ folder = nil, picks = nil }

function PickPanel:init()
    self.picks = copy(self.plugin:rotationPicks(self.folder))
    Panel.init(self)
end

function PickPanel:build()
    local file = self.files[self.index]:match("[^/]+$")
    local name = file:gsub("%.%w+$", ""):gsub("_", " ")
    local count = 0
    for _, path in ipairs(self.files) do
        if self.picks[path:match("[^/]+$")] then count = count + 1 end
    end
    local function b(text, fn) return { text = text, callback = fn or function() end } end
    local function all(value)
        return function()
            for _, path in ipairs(self.files) do self.picks[path:match("[^/]+$")] = value end
            self:refresh()
        end
    end
    local rows = {
        { b(string.format("%s  (%d/%d)", name, self.index, #self.files)) },
        { b(self.picks[file] and _("☑ In rotation") or _("☐ Not in rotation"), function()
            self.picks[file] = not self.picks[file] or nil
            self:refresh()
        end) },
        { b(_("◀ Previous"), function() self:step(-1) end), b(_("Next ▶"), function() self:step(1) end) },
        { b(_("Include all"), all(true)), b(_("Include none"), all(nil)) },
        { b(_("Cancel"), function() self:finish(false) end),
          b(string.format("%s (%d)", _("Done"), count), function() self:finish(true) end),
          b(_("‹ Back"), function() self:finish(false); self.plugin:askRotationFolder(self.folder) end) },
    }
    movable(self, ButtonTable:new{ width = math.floor(self.dimen.w * 0.66), buttons = rows, show_parent = self }, 3, 8)
end

function PickPanel:paintTo(bb, x, y)
    local size = self.box:getSize()
    self.movable:paintTo(bb, x + math.floor((self.dimen.w - size.w) / 2),
        y + math.floor((self.dimen.h - size.h) / 2))
end

function PickPanel:finish(keep)
    local plugin, picks = self.plugin, nil
    if keep then
        picks = {}
        for _, path in ipairs(self.files) do
            local file = path:match("[^/]+$")
            if self.picks[file] then picks[file] = true end
        end
        if not next(picks) then
            UIManager:show(InfoMessage:new{ text = _("Include at least one frame."), timeout = 2 })
            return
        end
    end
    UIManager:close(self)
    plugin:endPreview(false) -- back to the page as it was
    if not keep then return end
    plugin:useRotationFolder(self.folder, picks)
    if (setting("rotate") or "off") == "off" then
        UIManager:show(InfoMessage:new{
            text = _("Saved. Now choose when to change the frame under \"Random or rotating frame\".") })
    end
end

function BookFrames:pickRotationFrames(folder)
    local dir = self.root .. "/" .. folder
    local subfolders, files = self:list(dir)
    local paths = {}
    for i, name in ipairs(files) do paths[i] = dir .. "/" .. name end
    self:startPreview(paths, 1, false, false, false, PickPanel:extend{ folder = folder })
end

-- asked when a folder is tapped: all of its frames, or specific ones
function BookFrames:askRotationFolder(folder, touchmenu)
    local subfolders, files = self:list(self.root .. "/" .. folder)
    if #files == 0 then
        UIManager:show(InfoMessage:new{ text = _("This folder has no frames of its own.") })
        return
    end
    local dialog
    local function choice(text, fn)
        return { { text = text, callback = function()
            UIManager:close(dialog)
            fn()
        end } }
    end
    local function update()
        if touchmenu then touchmenu:updateItems() end
    end
    local buttons = {
        choice(_("All frames"), function() self:useRotationFolder(folder, nil); update() end),
        choice(_("Specific frames…"), function()
            if touchmenu then touchmenu:closeMenu() end
            self:pickRotationFrames(folder)
        end),
    }
    if self:rotationFolders()[folder] then
        table.insert(buttons, choice(_("Remove this folder"), function()
            self:toggleRotationFolder(folder); update()
        end))
    end
    table.insert(buttons, choice(_("‹ Back"), function() end))
    dialog = ButtonDialog:new{ title = folder:gsub("_", " "), title_align = "center", buttons = buttons }
    UIManager:show(dialog)
end

function BookFrames:rotationItems()
    local function choose(value, text)
        return { text = text,
            checked_func = function() return (setting("rotate") or "off") == value end,
            callback = function() store("rotate", value); self:restartRotation() end }
    end
    local function source(name, text, separator)
        return { text = text, keep_menu_open = true, separator = separator,
            checked_func = function() return self:rotationFolders()[name] == true end,
            callback = function() self:toggleRotationFolder(name) end }
    end
    local items = {
        choose("off", _("Off")),
        choose("open", _("New frame each time a book opens")),
        choose("chapter", _("New frame at each chapter")),
        choose("page", _("New frame on each page")),
        { text = _("Random order"), checked_func = function() return enabled("rotate_random") end,
          callback = function() G_reader_settings:flipNilOrFalse("bookframes_rotate_random") end },
        { text = _("Keep this book's own frame"), separator = true,
          checked_func = function() return self.ui.doc_settings:readSetting("bookframe_pinned") == true end,
          callback = function()
              local ds = self.ui.doc_settings
              if ds:readSetting("bookframe_pinned") then
                  ds:delSetting("bookframe_pinned")
              else
                  if self.current then ds:saveSetting("bookframe", self.current) end
                  ds:saveSetting("bookframe_pinned", true)
              end
              self:restartRotation()
          end },
        source("favorites", _("From: Favorites")),
    }
    for i, name in ipairs((self:list(self.root))) do
        local label = _("From: ") .. name:gsub("_", " ")
        table.insert(items, { keep_menu_open = true,
            text_func = function()
                local picks = self:rotationFolders()[name] and self:rotationPicks(name)
                if not picks then return label end
                local subfolders, files = self:list(self.root .. "/" .. name)
                local count = 0
                for _, file in ipairs(files) do
                    if picks[file] then count = count + 1 end
                end
                return string.format("%s (%d/%d)", label, count, #files)
            end,
            checked_func = function() return self:rotationFolders()[name] == true end,
            callback = function(touchmenu) self:askRotationFolder(name, touchmenu) end })
    end
    return items
end

-- ---------- same frame for a folder or series ----------
local function booksIn(dir, deep, found)
    found = found or {}
    local ok, iter, obj = pcall(lfs.dir, dir)
    if not ok then return found end
    for name in iter, obj do
        local path = dir .. "/" .. name
        if name:sub(1, 1) ~= "." then
            local mode = lfs.attributes(path, "mode")
            if mode == "file" and BOOK_TYPES[(name:match("%.(%w+)$") or ""):lower()] then
                table.insert(found, path)
            elseif mode == "directory" and deep > 0 and not name:match("%.sdr$") then
                booksIn(path, deep - 1, found)
            end
        end
    end
    return found
end

-- saved defaults are keyed by folder, or by series name and the folder it was set in
local function seriesKey(series, dir) return series .. "\n" .. dir end

function BookFrames:defaultFor(file)
    local dir = file:match("^(.*)/") or ""
    local series = self.ui.doc_props and self.ui.doc_props.series
    local by_series = setting("series_defaults") or {}
    if series and series ~= "" then
        local at = dir
        for _i = 0, 2 do -- the folder and up to two levels of subfolders
            if at and by_series[seriesKey(series, at)] then return by_series[seriesKey(series, at)] end
            at = at and at:match("^(.*)/")
        end
    end
    return (setting("folder_defaults") or {})[dir]
end

function BookFrames:applyToBooks(by_series)
    local file = self.ui.document.file
    local dir = file:match("^(.*)/")
    local series = self.ui.doc_props and self.ui.doc_props.series
    if by_series and (not series or series == "") then
        UIManager:show(InfoMessage:new{ text = _("This book has no series in its metadata.") })
        return
    end
    local scanning = InfoMessage:new{ text = _("Looking for books…") }
    UIManager:show(scanning)
    UIManager:forceRePaint()
    local books = {}
    for _i, path in ipairs(booksIn(dir, by_series and 2 or 0)) do
        if path ~= file then
            local match = not by_series
            if by_series then
                local ok, props = pcall(function() return self.ui.bookinfo:getDocProps(path) end)
                match = ok and props and props.series == series
            end
            if match then table.insert(books, path) end
        end
    end
    UIManager:close(scanning)
    local frame, color, adjust = self.current, self.color, copy(self.adjust)
    local name = by_series and "series_defaults" or "folder_defaults"
    local key = by_series and seriesKey(series, dir) or dir
    UIManager:show(ConfirmBox:new{
        text = _("Use this frame as the default? Other books found: ") .. #books,
        ok_text = _("Apply"),
        ok_callback = function()
            local function choice(from) return { frame = frame, color = color, adjust = copy(adjust), from = from } end
            local defaults = copy(setting(name))
            defaults[key] = choice()
            store(name, defaults) -- for books added later
            local all = copy(setting("assigned"))
            for _i, path in ipairs(books) do all[path] = choice(key) end
            store("assigned", all) -- for the books already there
            self.ui.doc_settings:saveSetting("bookframe", frame)
            self.ui.doc_settings:saveSetting("bookframe_color", color)
            self.ui.doc_settings:saveSetting("bookframe_adjust", copy(adjust))
        end })
end

-- the saved default that covers this book, if any
function BookFrames:defaultKey(by_series)
    local dir = self.ui.document.file:match("^(.*)/")
    if not by_series then return (setting("folder_defaults") or {})[dir] and dir end
    local series = self.ui.doc_props and self.ui.doc_props.series
    if not series or series == "" then return end
    local saved = setting("series_defaults") or {}
    local at = dir
    for _i = 0, 2 do
        if at and saved[seriesKey(series, at)] then return seriesKey(series, at) end
        at = at and at:match("^(.*)/")
    end
end

function BookFrames:clearDefaults(by_series)
    local key = self:defaultKey(by_series)
    if not key then return end
    local name = by_series and "series_defaults" or "folder_defaults"
    local defaults = copy(setting(name))
    defaults[key] = nil
    store(name, defaults)
    local all = copy(setting("assigned"))
    for path, choice in pairs(all) do
        if choice.from == key then all[path] = nil end
    end
    store("assigned", all)
    UIManager:show(InfoMessage:new{ text = _("Default cleared. Books already opened keep their frame.") })
end

function BookFrames:defaultItems()
    local function scope(by_series)
        return {
            { text = _("Use the current frame as default"),
              enabled_func = function() return self.current ~= nil end,
              callback = function() self:applyToBooks(by_series) end },
            { text = _("Clear default options"),
              enabled_func = function() return self:defaultKey(by_series) ~= nil end,
              callback = function() self:clearDefaults(by_series) end },
        }
    end
    return {
        { text = _("New books"), sub_item_table = {
            { text = _("Use the current frame as default"),
              enabled_func = function() return self.current ~= nil end,
              callback = function()
                  store("default", { frame = self.current, color = self.color, adjust = copy(self.adjust) })
                  UIManager:show(InfoMessage:new{ text = _("New books will get this frame."), timeout = 2 })
              end },
            { text = _("Clear default"),
              enabled_func = function() return setting("default") ~= nil end,
              callback = function() store("default", nil) end },
        } },
        { text = _("Every book in this folder"), sub_item_table = scope(false) },
        { text = _("This series (folder and subfolders)"), sub_item_table = scope(true) },
    }
end

-- How far Bookends' text and horizontal bars reach in from the top and bottom.
-- Reads what Bookends drew on its last paint.
function BookFrames:measureBookends()
    local bk = self.ui.view.view_modules.bookends
    if not bk or not bk.enabled or bk._format_hidden then return end
    local H = Screen:getHeight()
    local applied = self.bk_applied or { top = 0, bottom = 0 }
    local top, bottom = 0, 0
    local function add(y, h)
        if h <= 0 or h > H / 2 then return end -- skip side (vertical) bars
        if y + h / 2 < H / 2 then top = math.max(top, y + h - applied.top)
        else bottom = math.max(bottom, H - y - applied.bottom) end
    end
    for _, entry in pairs(bk.widget_cache or {}) do
        add(entry.y, entry.widget:getSize().h)
    end
    for _, r in ipairs(bk._hold_rects or {}) do add(r.y, r.h) end
    return top, bottom
end

-- how far the status bar and overlays may go past a screen edge: 7% of that dimension
local function overEdge(side)
    local size = (side == "left" or side == "right") and Screen:getWidth() or Screen:getHeight()
    return math.floor(size * 0.07)
end

-- Overlay margins follow each frame automatically: the frame's inner edge plus one
-- shared margin used by all frames, unless a frame has its own saved margin.
function BookFrames:overlayPad(rel)
    local pads = setting("overlay_pads")
    return pads and rel and pads[rel] or setting("overlay_pad") or {}
end

function BookFrames:storeOverlayPad(rel, pad)
    if not rel then return end
    local pads = copy(setting("overlay_pads"))
    pads[rel] = pad and copy(pad)
    store("overlay_pads", pads)
end

-- distance from each screen edge to the inner edge of the art, for the given insets
function BookFrames:innerEdges(i)
    i = i or { 80, 80, 80, 80 }
    local fx, fy, fw, fh = frameBox(self.adjust)
    local W, H = Screen:getWidth(), Screen:getHeight()
    local kx, ky = fw / 1264, fh / 1680
    local function d(v) return math.max(0, math.ceil(v)) end
    return { left = d(fx + i[1] * kx), right = d(W - fx - fw + i[2] * kx),
        top = d(fy + i[3] * ky), bottom = d(H - fy - fh + i[4] * ky) }
end

-- Lay KOReader's footer out between the side parts of the frame (full width again when not needed).
-- Returns true when the footer was laid out anew.
function BookFrames:fitFooter()
    local footer = self.ui.view.footer
    if not footer.resetLayout then return false end
    local side = self.side
    if not side and not footer._bookframes_width then return false end
    local width = Screen:getWidth() - (side and side.left + side.right or 0)
    local flush = self.shift ~= nil
    if footer._bookframes_width == width and (footer._bookframes_flush or false) == flush then return false end
    footer._bookframes_width, footer._bookframes_flush = width, flush
    local ok, err = pcall(footer.resetLayout, footer, true)
    if not ok then
        require("logger").warn("titanicbookframes: footer layout failed:", err)
        return false
    end
    if footer.onUpdateFooter then footer:onUpdateFooter() end
    return true
end

-- KOReader pads both ends of the footer. With overlay margins in use, drop that
-- padding so the footer starts exactly on the left and right margins.
local function flushEnds(plugin, f, fn, ...)
    if not (plugin.shift and plugin.side and f.settings) then return fn(f, ...) end
    local margin, bar = rawget(f, "horizontal_margin"), f.settings.progress_margin_width
    f.horizontal_margin, f.settings.progress_margin_width = 0, 0
    local ok, err = pcall(fn, f, ...)
    f.horizontal_margin, f.settings.progress_margin_width = margin, bar
    if not ok then error(err, 0) end
end

-- the two blank spans at the ends of the footer row
local function padEnds(plugin, f)
    local row = f.horizontal_group
    local span = row and row[1]
    if not (span and span.width) then return end
    span.width = plugin.shift and plugin.side and 0 or f.horizontal_margin
    row:resetLayout()
end

-- KOReader rebuilds the footer on its own too, so the narrow width and the
-- position are applied from inside the footer, whoever lays it out or draws it.
function BookFrames:hookFooter()
    local plugin = self
    local footer = self.ui.view.footer
    if footer.resetLayout and not footer._bookframes_layout then
        local layout = footer.resetLayout
        footer._bookframes_layout = true
        footer.resetLayout = function(f, force, ...)
            local side = plugin.side
            -- KOReader leaves this group's old size cached, so the bar would be placed
            -- using its previous width and both ends would move on any margin change
            local function forget() if f.vertical_frame then f.vertical_frame:resetLayout() end end
            if not side then
                layout(f, force, ...)
                padEnds(plugin, f)
                return forget()
            end
            -- the footer takes its width from the screen, so report a narrower one
            local width = Screen:getWidth() - side.left - side.right
            local own = rawget(Screen, "getWidth")
            Screen.getWidth = function() return width end
            local ok, err = pcall(flushEnds, plugin, f, layout, true, ...)
            Screen.getWidth = own
            if not ok then error(err, 0) end
            padEnds(plugin, f)
            forget()
            plugin:hookFooter()
        end
    end
    -- the text and bar widths are worked out again on every update
    if footer._updateFooterText and not rawget(footer, "_bookframes_text") then
        local update = footer._updateFooterText
        footer._bookframes_text = true
        footer._updateFooterText = function(f, ...)
            return flushEnds(plugin, f, update, ...)
        end
        -- KOReader keeps a second name for the same function once the book is open
        if rawget(footer, "updateFooterText") == update then footer.updateFooterText = footer._updateFooterText end
    end
    -- Dynamic filler pads with whole spaces and centres what is left over, which
    -- nudges the far end when one margin changes. Fill the rest with hair spaces.
    if footer.insertDynamicFillers and not rawget(footer, "_bookframes_filler") then
        local insert = footer.insertDynamicFillers
        footer._bookframes_filler = true
        footer.insertDynamicFillers = function(f, info, ...)
            insert(f, info, ...)
            if not plugin.side then return end
            local fillers = {}
            for i, text in ipairs(info) do
                if text:match("^ +$") then table.insert(fillers, i) end
            end
            local hair = "\226\128\138" -- U+200A
            local width = f:getTextWidth(hair:rep(10)) / 10
            if #fillers == 0 or width <= 0 then return end
            local margin = f.settings.disable_progress_bar and f.horizontal_margin
                or Screen:scaleBySize(f.settings.progress_margin_width)
            local left = f._saved_screen_width - 2 * margin - f:getTextWidth(table.concat(info))
            local count = math.max(0, math.floor(left / width / #fillers))
            for _, i in ipairs(fillers) do info[i] = info[i] .. hair:rep(count) end
        end
    end
    -- Hiding the bar: KOReader refreshes only where it would normally be, not where
    -- it was moved to, so refresh the whole screen once the change is done.
    if footer.applyFooterMode and not rawget(footer, "_bookframes_mode") then
        local apply = footer.applyFooterMode
        footer._bookframes_mode = true
        footer.applyFooterMode = function(f, ...)
            local was = f.view.footer_visible
            apply(f, ...)
            if plugin.side and was ~= f.view.footer_visible then
                UIManager:nextTick(function() UIManager:setDirty("all", "ui") end)
            end
        end
    end
    -- Shift the footer widget itself: it is what ReaderView and the footer's own
    -- refresh paint, and it stays the same when KOReader rebuilds its contents.
    if footer.paintTo and not rawget(footer, "_bookframes_paint") then
        local paint = footer.paintTo
        footer._bookframes_paint = true
        footer.paintTo = function(f, bb, x, y)
            local side = plugin.side
            if not side then return paint(f, bb, x, y) end
            return paint(f, bb, x + side.left, y - (plugin.shift and plugin.shift.bottom or 0))
        end
    end
end

-- Wrap Bookends so it can be drawn further in from the edges.
-- Bookends' own settings are changed only while it paints, then put back.
function BookFrames:hookOverlays()
    local plugin = self
    self:hookFooter()
    local bk = self.ui.view.view_modules.bookends
    if not bk or not bk._paintToInner or bk._bookframes_hooked then return end
    local paint = bk._paintToInner
    bk._bookframes_hooked = true
    bk._paintToInner = function(o, bb, x, y)
        local shift = plugin.shift
        if plugin.bk_applied ~= shift then o.dirty = true end -- don't reuse old positions
        plugin.bk_applied = shift
        if not shift then return paint(o, bb, x, y) end
        local saved = {}
        local function add(t, key, by)
            table.insert(saved, { t, key, rawget(t, key) })
            t[key] = (t[key] or 0) + by
        end
        for _, side in ipairs(SIDES) do add(o.defaults, "margin_" .. side, shift[side]) end
        for _, bar in ipairs(o.progress_bars or {}) do
            local anchor = bar.v_anchor or "bottom"
            if anchor == "left" or anchor == "right" then
                add(bar, "margin_v", shift[anchor])
                add(bar, "margin_left", shift.top) -- Bookends uses these as top and bottom here
                add(bar, "margin_right", shift.bottom)
            else
                add(bar, "margin_v", shift[anchor])
                add(bar, "margin_left", shift.left)
                add(bar, "margin_right", shift.right)
            end
        end
        local ok, err = pcall(paint, o, bb, x, y)
        for i = #saved, 1, -1 do saved[i][1][saved[i][2]] = saved[i][3] end
        if not ok then error(err, 0) end
    end
end

-- Returns true when the frame size, overlay position or text margins need updating.
-- Bookends space only grows while a book is open, so that a line which shows on
-- some pages only does not make the text reflow on every page turn.
function BookFrames:updateClearance()
    local mode = clearanceMode()
    local top, bottom = 0, 0
    if mode ~= "off" then
        local bt, bb = self:measureBookends()
        if bt then
            self.bk_top, self.bk_bottom = math.max(self.bk_top, bt), math.max(self.bk_bottom, bb)
            self.ui.doc_settings:saveSetting("bookframe_bookends",
                { top = self.bk_top, bottom = self.bk_bottom, h = Screen:getHeight() })
        else
            self.bk_top, self.bk_bottom = 0, 0 -- Bookends is off or not installed
        end
        local view = self.ui.view
        -- keep the bar's space reserved while it is hidden too, so that showing or hiding it
        -- doesn't change the text area and move the page
        local footer = view.footer:getHeight()
        top, bottom = self.bk_top, math.max(footer, self.bk_bottom)
    end
    local shrink = mode == "shrink"
    clear.top, clear.bottom = shrink and top or 0, shrink and bottom or 0
    local inside = mode == "inside" and self.current and not self:hidden()
    local shift, reserve
    if inside then
        -- the frame's inner edge plus the margins saved for that frame
        local function place(rel)
            local edges, pad = self:innerEdges(self.insets[rel]), self:overlayPad(rel)
            local at = {}
            for _, side in ipairs(SIDES) do at[side] = math.max(-overEdge(side), edges[side] + (pad[side] or 0)) end
            return at
        end
        shift = place(self.current)
        -- the text must clear the overlays. While rotating, allow for the deepest frame
        -- in the pool, so that changing frame never reflows the book.
        local need_top, need_bottom = shift.top, shift.bottom
        if self.rotating_insets then
            for _, path in ipairs(self.pool) do
                local at = place(path:sub(#self.root + 2))
                need_top, need_bottom = math.max(need_top, at.top), math.max(need_bottom, at.bottom)
            end
        end
        local text_edges = self:innerEdges(self.rotating_insets or self.insets[self.current])
        reserve = { top = math.max(0, top + need_top - text_edges.top),
            bottom = math.max(0, bottom + need_bottom - text_edges.bottom) }
    end
    self.shift, self.reserve = shift, reserve
    -- the status bar stays between the frame's side strips, unless margins below zero say otherwise
    local side
    if self.current and not self:hidden() then
        local edges = self:innerEdges(self.insets[self.current])
        -- the user's own margins win, including ones that reach over the frame
        side = shift and { left = shift.left, right = shift.right }
            or { left = edges.left, right = edges.right }
    end
    self.side = side
    local parts = { clear.top, clear.bottom }
    if inside then
        for _, v in ipairs({ shift.left, shift.right, shift.top, shift.bottom, top, bottom }) do
            table.insert(parts, v)
        end
    end
    if side then
        table.insert(parts, side.left)
        table.insert(parts, side.right)
    end
    local state = table.concat(parts, ",")
    if side then self:hookOverlays() end
    local footer_changed = self:fitFooter()
    if state == (self.layout_state or "0,0") then return footer_changed end
    self.layout_state = state
    local bk = self.ui.view.view_modules.bookends
    if bk then bk.dirty = true end -- rebuild its cached positions
    return true
end

-- checked after the repaint, when Bookends has drawn too
function BookFrames:scheduleClearanceCheck()
    if self.check_pending then return end
    self.check_pending = true
    self.check_task = self.check_task or function()
        self.check_pending = false
        if not self.current or not self.ui.document then return end
        if self:updateClearance() then
            if not (self.previewing and enabled("fast_browse")) then self:refit() end
            UIManager:setDirty("all", "ui")
        end
    end
    UIManager:nextTick(self.check_task)
end

function BookFrames:setClearanceMode(mode)
    store("clearance_mode", mode)
    self.ui.doc_settings:delSetting("bookframe_bookends") -- measure again
    self.bk_top, self.bk_bottom = 0, 0
    self:updateClearance()
    if self.current then self:refit() end
    UIManager:setDirty("all", "full")
end

-- small on-page editor; a dashed line marks the side being changed
local PadPanel = InputContainer:extend{ plugin = nil, side = "left" }

function PadPanel:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.frame_rel = self.plugin.current
    local pads = setting("overlay_pads")
    self.before_own = pads and pads[self.frame_rel] -- nil: this frame had none of its own
    self.before_shared = setting("overlay_pad")
    self.this_frame = self.before_own ~= nil
    self:build()
end

-- save what is on screen, either for this frame only or for all frames
function PadPanel:save(pad)
    if self.this_frame then
        store("overlay_pad", self.before_shared and copy(self.before_shared))
        self.plugin:storeOverlayPad(self.frame_rel, pad)
    else
        store("overlay_pad", copy(pad))
        self.plugin:storeOverlayPad(self.frame_rel, nil)
    end
    self.plugin:updateClearance()
    UIManager:setDirty("all", "ui")
end

-- extra space between the frame and the overlays (negative = closer to the edge).
-- The text is laid out again only when the editor is closed.
-- move the chosen side by "by" pixels, or back to zero; "both" moves left and right alike
function PadPanel:setSide(by, reset)
    local pad = copy(self.plugin:overlayPad(self.frame_rel))
    for _, side in ipairs(self.side == "both" and { "left", "right" } or { self.side }) do
        -- the lowest useful value puts this side 7% past the screen edge
        local edges = self.plugin:innerEdges(self.plugin.insets[self.frame_rel])
        local lowest = -(edges[side] + overEdge(side))
        pad[side] = reset and 0 or math.max(lowest, math.min(300, (pad[side] or 0) + by))
    end
    self:save(pad)
    self:refresh()
end

function PadPanel:build()
    local plugin, side = self.plugin, self.side
    local pad = plugin:overlayPad(plugin.current)
    local shown = string.format("%+d px", pad[side] or 0)
    if side == "both" then
        local l, r = pad.left or 0, pad.right or 0
        shown = l == r and string.format("%+d px", l) or string.format("%+d / %+d", l, r)
    end
    local function b(text, fn) return { text = text, callback = fn or function() end } end
    local function step(by)
        return b(string.format("%+d", by), function()
            self:setSide(by)
        end)
    end
    local sides = {}
    for i, name in ipairs(SIDES) do
        sides[i] = b((name == side and "● " or "") .. _(SIDE_NAMES[name]), function()
            self.side = name
            self:refresh()
        end)
    end
    local both = { b((side == "both" and "● " or "") .. _("Left and right together"), function()
        self.side = "both"
        self:refresh()
    end) }
    local bk = plugin.ui.view.view_modules.bookends
    local moving = {}
    if bk and bk.enabled and bk._bookframes_hooked then table.insert(moving, "Bookends") end
    if plugin.ui.view.footer_visible then table.insert(moving, _("footer")) end
    local status = #moving > 0 and _("Moving: ") .. table.concat(moving, ", ") or _("No Bookends or footer found")
    local name = (plugin.current or ""):match("([^/]*)$"):gsub("%.%w+$", ""):gsub("_", " ")
    local rows = {
        { b(status) },
        { b((self.this_frame and "☑ " or "☐ ") .. _("This frame only: ") .. name, function()
            self.this_frame = not self.this_frame
            self:save(copy(plugin:overlayPad(self.frame_rel)))
            self:refresh()
        end) },
        sides,
        both,
        { step(-10), step(-1), b(shown), step(1), step(10) },
        { b(_("Cancel"), function() self:finish(false) end),
          b(_("Reset side"), function() self:setSide(0, true) end),
          b(_("Apply"), function() self:finish(true) end) },
    }
    local pads = setting("overlay_pads")
    if pads and pads[self.frame_rel] then
        table.insert(rows, #rows, { b(_("Use the all-frames margins here"), function()
            self.this_frame = false
            store("overlay_pad", self.before_shared and copy(self.before_shared))
            plugin:storeOverlayPad(self.frame_rel, nil)
            plugin:updateClearance()
            self:refresh()
        end) })
    end
    movable(self, ButtonTable:new{ width = math.floor(self.dimen.w * 0.8), buttons = rows, show_parent = self }, 2, 2)
end

function PadPanel:paintTo(bb, x, y)
    local W, H = self.dimen.w, self.dimen.h
    local shift = self.plugin.shift
    if shift then
        for _, side in ipairs(self.side == "both" and { "left", "right" } or { self.side }) do
            local d = shift[side]
            local upright = side == "left" or side == "right"
            local at = (side == "right" and W - d - 4) or (side == "bottom" and H - d - 4) or d
            for p = 0, (upright and H or W) - 1, 40 do
                if upright then bb:paintRect(x + at, y + p, 4, 24, Blitbuffer.COLOR_BLACK)
                else bb:paintRect(x + p, y + at, 24, 4, Blitbuffer.COLOR_BLACK) end
            end
        end
    end
    -- stay away from the side being edited
    local size = self.box:getSize()
    local top = self.side == "bottom" and math.floor(H * 0.08) or H - size.h - math.floor(H * 0.08)
    self.movable:paintTo(bb, x + math.floor((W - size.w) / 2), y + top)
end

function PadPanel:refresh()
    self:build()
    UIManager:setDirty("all", "ui")
end

function PadPanel:onGesture(ev)
    InputContainer.onGesture(self, ev)
    return true
end

function PadPanel:finish(keep)
    local plugin = self.plugin
    if not keep then
        store("overlay_pad", self.before_shared)
        plugin:storeOverlayPad(self.frame_rel, self.before_own)
    end
    UIManager:close(self)
    plugin:updateClearance()
    if plugin.current then plugin:refit() end
    UIManager:setDirty("all", "full")
end

function BookFrames:editOverlayPad()
    self:updateClearance()
    UIManager:show(PadPanel:new{ plugin = self })
    UIManager:setDirty("all", "ui")
end

function BookFrames:clearanceItems()
    local function choose(mode, text)
        return { text = text, checked_func = function() return clearanceMode() == mode end,
            callback = function() self:setClearanceMode(mode) end }
    end
    return { choose("off", _("Off")),
        choose("shrink", _("Shrink the frame around the overlays")),
        choose("inside", _("Move the overlays inside the frame")),
        { text = _("Adjust overlay margins on the page"),
          enabled_func = function() return clearanceMode() == "inside" and self.current ~= nil end,
          callback = function() self:editOverlayPad() end } }
end

-- screen rotated or resized: recalculate the text margins for the new shape
function BookFrames:onSetDimensions()
    self.bk_top, self.bk_bottom = 0, 0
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
    if self.chapter_art and self.chapter_art.syncNight then self.chapter_art:syncNight() end
    if not self.current or self:hidden() then return end
    self:scheduleClearanceCheck()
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
    local img = self.tint or self.frame.img
    -- night look in day mode: black band behind the frame, white art (a chosen color stays)
    if not Screen.night_mode and frameNight() then
        self:paintBand(bb, x, y)
        if not self.tint then
            if self.night_source ~= img then
                self:freeNight()
                self.night, self.night_source = invertFrame(self.frame, img), img
            end
            img = self.night
        end
    end
    -- night mode inverts the whole screen, so paint an inverted copy to keep the frame's colors
    if Screen.night_mode and enabled("night_keep") then
        if self.night_source ~= img then
            self:freeNight()
            self.night, self.night_source = invertFrame(self.frame, img), img
        end
        img = self.night
    end
    paintFrame(bb, x, y, self.frame, self.adjust, img)
    if not self.other_page then
        -- a faulty bookmark must not take KOReader down with it
        local ok, err = pcall(self.paintBookmark, self, bb, x, y)
        if not ok then require("logger").warn("titanicbookframes: bookmark redraw failed:", err) end
    end
end

-- the frame is drawn after KOReader's bookmark corner, so draw the bookmark (and any
-- charm a plugin puts there) once more on top of it
function BookFrames:paintBookmark(bb, x, y)
    local view = self.ui.view
    if view.dogear_visible and view.dogear then view.dogear:paintTo(bb, x, y) end
    -- charm plugins with a layer of their own
    for name, module in pairs(view.view_modules) do
        local n = tostring(name):lower()
        if module ~= self and (n:find("charm") or n:find("dogear")) and module.paintTo then
            module:paintTo(bb, x, y)
        end
    end
end

-- draws the frame on a page that isn't open yet, for plugins that show one, such as pageturn.koplugin
function BookFrames:paintPageTo(bb, x, y, _page)
    self.other_page = true -- the current page's bookmark doesn't belong on it
    self:paintTo(bb, x, y)
    self.other_page = nil
end

-- black strips as deep as the frame's art
function BookFrames:paintBand(bb, x, y)
    local i = self.insets[self.current] or { 80, 80, 80, 80 }
    local fx, fy, fw, fh = frameBox(self.adjust)
    local kx, ky = fw / 1264, fh / 1680
    local l, r = math.ceil(i[1] * kx), math.ceil(i[2] * kx)
    local t, b = math.ceil(i[3] * ky), math.ceil(i[4] * ky)
    local function fill(px, py, w, h)
        if w > 0 and h > 0 then bb:paintRect(x + px, y + py, w, h, Blitbuffer.COLOR_BLACK) end
    end
    fill(fx, fy, fw, t)
    fill(fx, fy + fh - b, fw, b)
    fill(fx, fy + t, l, fh - t - b)
    fill(fx + fw - r, fy + t, r, fh - t - b)
end

function BookFrames:freeNight()
    if self.night then self.night:free() end
    self.night, self.night_source = nil, nil
end

function BookFrames:freeTint()
    self:freeNight()
    if self.tint then self.tint:free() end
    self.tint, self.tint_color = nil, nil
end

function BookFrames:freeFrame()
    self:freeTint()
    if self.frame then self.frame.img:free() end
    self.frame, self.key = nil, nil
end

-- ZenOS adds the height of its top status bar to the top margin when the page is laid out
function BookFrames:zenTop()
    local doc = self.ui.document
    return doc and tonumber(doc._zen_top_status_bar_reserved_height) or 0
end

-- widen the margins of reflowable books (EPUB, MOBI...) so text clears the frame
function BookFrames:setMargins(rel, margins)
    if not self.ui.rolling then return end
    local conf, settings = self.ui.document.configurable, self.ui.doc_settings
    local old = settings:readSetting("bookframe_old_margins")
    if not old then
        old = { h = { unpack(conf.h_page_margins) }, t = conf.t_page_margin, b = conf.b_page_margin,
            sync = conf.sync_t_b_page_margins }
        settings:saveSetting("bookframe_old_margins", old)
    end
    local h, t, b = old.h, old.t, old.b
    if rel and margins then
        h, t, b = { unpack(margins.h) }, margins.t, margins.b
    elseif rel then
        local i = self.rotating_insets or self.insets[rel] or { 80, 80, 80, 80 }
        local unit = Screen:scaleBySize(1000) / 1000
        local extra = self.adjust and self.adjust.text or 0
        local fx, fy, fw, fh = frameBox(self.adjust)
        local W, H = Screen:getWidth(), Screen:getHeight()
        local function m(px) return math.max(0, math.ceil(px / unit)) end
        local kx, ky = fw / 1264, fh / 1680
        local a = self.adjust or {}
        h = { m(i[1] * kx + fx + extra + (a.text_left or 0)), m(i[2] * kx + W - fx - fw + extra + (a.text_right or 0)) }
        local reserve = self.reserve or { top = 0, bottom = 0 }
        t = m(i[3] * ky + fy + reserve.top + extra + (a.text_top or 0) - self:zenTop())
        -- KOReader adds the footer height to the bottom margin itself, so don't count it twice
        local added = 0
        if clearanceMode() ~= "off" and not self.ui.view.footer.reclaim_height then
            added = self.ui.view.footer:getHeight()
        end
        b = m(i[4] * ky + H - fy - fh + reserve.bottom - added + extra + (a.text_bottom or 0))
    else
        settings:delSetting("bookframe_old_margins")
    end
    local now = conf.h_page_margins
    if now[1] == h[1] and now[2] == h[2] and conf.t_page_margin == t and conf.b_page_margin == b then return end
    conf.h_page_margins, conf.t_page_margin, conf.b_page_margin = h, t, b
    self.ui:handleEvent(Event:new("SetPageHorizMargins", h))
    -- set top and bottom in one go: set one at a time, KOReader's "Sync T/B Margins"
    -- (which ZenOS turns on) copies one over the other. Unequal values turn sync off.
    self.ui:handleEvent(Event:new("SetPageTopAndBottomMargin", { t, b }))
    -- going back to the user's own margins: turn their sync switch back on
    local sync
    if not rel then sync = old.sync elseif margins then sync = margins.sync end
    if sync == 1 and t == b then
        conf.sync_t_b_page_margins = 1
        self.ui:handleEvent(Event:new("SyncPageTopBottomMargins", true))
    end
end

function BookFrames:apply(rel, margins, adjust)
    self.current, self.previewing, self.rotating_insets = rel, false, nil
    -- a frame picked by hand stays on this book even when rotation is on
    if rel and (setting("rotate") or "off") ~= "off" then
        self.ui.doc_settings:saveSetting("bookframe_pinned", true)
    end
    self:updateClearance()
    if not rel then self:freeFrame() end -- release the image memory
    if adjust then self.adjust = copy(adjust) end
    self.ui.doc_settings:saveSetting("bookframe", rel or false)
    self.ui.doc_settings:saveSetting("bookframe_adjust", self.adjust)
    self.ui.doc_settings:saveSetting("bookframe_color", self.color)
    self:setMargins(rel, margins)
    self.chapter_art:refresh()
    UIManager:setDirty("all", "full")
end

-- update text margins to match the frame being shown
function BookFrames:refit()
    self:setMargins(self.current)
end

function BookFrames:startPreview(files, index, adjusting, stretching, coloring, class)
    self:closeMenus()
    if self.previewing then
        -- picked with "Browse Frames": replace the open dialog, Cancel still returns to the first state
        UIManager:close(self.panel)
    else
        local conf = self.ui.rolling and self.ui.document.configurable
        self.before = { frame = self.current, color = self.color, adjust = copy(self.adjust),
            margins = conf and { h = { unpack(conf.h_page_margins) }, t = conf.t_page_margin, b = conf.b_page_margin,
                sync = conf.sync_t_b_page_margins },
            had_old = self.ui.doc_settings:readSetting("bookframe_old_margins") ~= nil }
        self.before.rotating = self.rotating_insets
    end
    self.previewing, self.rotating_insets = true, nil
    self.current = files[index]:sub(#self.root + 2)
    self:updateClearance()
    -- the Adjust, Stretch and Color dialogs need the text fitted from the start
    if adjusting or stretching or coloring or (class and class.texting) or not enabled("fast_browse") then self:refit() end
    self.panel = (class or Panel):new{ plugin = self, files = files, index = index,
        adjusting = adjusting, stretching = stretching,
        coloring = coloring, dithered = self.color ~= nil }
    UIManager:show(self.panel)
    UIManager:setDirty("all", "full")
end

function BookFrames:endPreview(keep)
    local before = self.before
    if keep then return self:apply(self.current) end
    self.previewing, self.rotating_insets = false, before.rotating
    self.current, self.adjust, self.color = before.frame, before.adjust, before.color
    self:updateClearance()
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
    local subfolders, files = self:list(dir)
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
    local subfolders, files = self:list(dir)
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

-- thumbnails opened from the frame folders: Back returns to the list they came from
function BookFrames:browseGrid(paths, dir)
    local plugin = self
    self:showGrid(paths, {
        isFavorite = function(_, path) return plugin:isFavorite(path) end,
        toggleFavorite = function(_, path) plugin:toggleFavorite(path) end,
        startPreview = function(_, list, index) plugin:startPreview(list, index) end,
        closeMenu = function(_, grid) plugin:closeMenu(grid) end,
        back = function() plugin:closeMenus(); plugin:browse(dir) end,
        closeAll = function() plugin:closeMenus(); UIManager:setDirty("all", "full") end,
    })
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
    local function label(index)
        local text = files[index]:gsub("%.%w+$", ""):gsub("_", " ")
        return self:isFavorite(paths[index]) and "★ " .. text or text
    end
    if #files > 0 then
        table.insert(items, { text = _("▦ Thumbnail grid"), callback = function() self:browseGrid(paths, dir) end })
    end
    for index in ipairs(files) do
        local item = { text = label(index), callback = function() self:startPreview(paths, index) end }
        item.hold = function()
            self:toggleFavorite(paths[index])
            item.text = label(index)
            menu:updateItems()
        end
        table.insert(items, item)
    end
    if dir == self.root then
        table.insert(items, { text = _("‹ Back"), callback = function()
            self:closeMenus()
            if not self.previewing then self:backToMenu() end
        end })
        table.insert(items, #folders + 1, { text = _("★ Favorites"), callback = function()
            local favorites = self:favoritePaths()
            if #favorites > 0 then return self:browseGrid(favorites, self.root) end
            self:browse(self.root) -- stay in the browser when nothing is starred
            self:showGrid(favorites) -- says how to star a frame
        end })
        -- Back goes first, above the folders
        for i, item in ipairs(items) do
            if item.text == _("‹ Back") then table.insert(items, 1, table.remove(items, i)); break end
        end
    else
        table.insert(items, 1, { text = _("‹ Back"), callback = function()
            self:closeMenus()
            self:browse(dir:match("^(.*)/[^/]+$"))
        end })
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

-- plugin options shared by all books that a preset also remembers
local PRESET_OPTIONS = { "night_keep", "night_day", "skip_fixed", "rotate", "rotate_random", "rotate_folder", "rotate_folders", "rotate_picks" }

-- everything that decides how the page looks right now
function BookFrames:snapshot()
    local options = { clearance_mode = clearanceMode(), overlay_pad = copy(self:overlayPad(self.current)) }
    local pads = setting("overlay_pads")
    options.overlay_pad_own = (pads and self.current and pads[self.current]) ~= nil
    for _, key in ipairs(PRESET_OPTIONS) do
        local value = setting(key)
        options[key] = type(value) == "table" and copy(value) or value
    end
    local preset = { frame = self.current, adjust = copy(self.adjust), color = self.color, options = options,
        pinned = self.ui.doc_settings:readSetting("bookframe_pinned") == true }
    if self.ui.rolling then
        local conf = self.ui.document.configurable
        preset.margins = { h = { unpack(conf.h_page_margins) }, t = conf.t_page_margin, b = conf.b_page_margin }
    end
    if self.ui.rolling and self.chapter_art.snapshot then preset.art = self.chapter_art:snapshot() end
    return preset
end

function BookFrames:applyPreset(preset)
    local frame = self:resolve(preset.frame)
    if not frame then
        UIManager:show(InfoMessage:new{ text = _("The frame file for this preset is missing.") })
        return
    end
    -- presets saved by older versions have no options or chapter art: those stay as they are
    local options = preset.options
    if options then
        store("clearance_mode", options.clearance_mode)
        if options.overlay_pad_own then
            self:storeOverlayPad(frame, options.overlay_pad)
        else
            store("overlay_pad", copy(options.overlay_pad))
            self:storeOverlayPad(frame, nil)
        end
        for _, key in ipairs(PRESET_OPTIONS) do
            local value = options[key]
            store(key, type(value) == "table" and copy(value) or value)
        end
    end
    if preset.art and self.chapter_art.restore then self.chapter_art:restore(preset.art) end
    -- set before apply(), which sizes the overlays from the frame's position
    self.current, self.color, self.adjust = frame, preset.color, copy(preset.adjust)
    self.rotating_insets = nil
    self:apply(frame, preset.margins, self.adjust)
    -- a book that was rotating when the preset was saved rotates again
    if options and (options.rotate or "off") ~= "off" and not preset.pinned then
        self.ui.doc_settings:delSetting("bookframe_pinned")
        self:restartRotation()
    end
end

function BookFrames:savePresetDialog()
    local preset = self:snapshot()
    local dialog
    local function save(name)
        UIManager:close(dialog)
        self:storePreset(name, preset)
        UIManager:show(InfoMessage:new{ text = _("Preset saved: ") .. name, timeout = 2 })
    end
    dialog = InputDialog:new{
        title = _("Preset name"),
        buttons = {{
            { text = _("‹ Back"), id = "close", callback = function() UIManager:close(dialog) end },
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
    for i, name in ipairs(names) do -- never name a loop variable "_" here: that hides gettext
        table.insert(items, { text = name,
            callback = function()
                local preset = self:presets()[name]
                if preset then self:applyPreset(preset) end
            end,
            hold_callback = function(touchmenu)
                UIManager:show(ConfirmBox:new{
                    text = _("Do you want to delete this preset?") .. "\n\n" .. name,
                    cancel_text = _("Cancel"),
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
        sub_item_table_func = function() return self:menuItems() end,
    }
end

function BookFrames:refreshItems()
    local items = {
        { text = _("Keep frame still on page turns"),
          checked_func = function() return G_reader_settings:nilOrTrue("bookframes_lock_frame") end,
          callback = function(touchmenu)
              G_reader_settings:flipNilOrTrue("bookframes_lock_frame")
              UIManager:setDirty("all", "full")
              -- show or hide the PDF option right away
              if touchmenu then touchmenu.item_table = self:refreshItems() end
          end },
    }
    if G_reader_settings:nilOrTrue("bookframes_lock_frame") then
        table.insert(items, { text = _("Refresh frames for PDFs"),
            checked_func = function() return G_reader_settings:nilOrTrue("bookframes_refresh_pdf") end,
            callback = function()
                G_reader_settings:flipNilOrTrue("bookframes_refresh_pdf")
                UIManager:setDirty("all", "full")
            end })
        table.insert(items, { text = _("Aggressive Mode (Experimental)"),
            checked_func = function() return G_reader_settings:isTrue("bookframes_aggressive") end,
            callback = function()
                G_reader_settings:flipNilOrFalse("bookframes_aggressive")
                UIManager:setDirty("all", "full")
            end })
    end
    return items
end

-- leave a dialog for the reader's menu
function BookFrames:backToMenu()
    UIManager:nextTick(function()
        if self.ui.document then self.ui:handleEvent(Event:new("ShowMenu")) end
    end)
end

local LANGUAGES = { { nil, "Follow KOReader" }, { "en", "English" }, { "es", "Español" }, { "it", "Italiano" },
    { "fr", "Français" }, { "de", "Deutsch" }, { "pt", "Português" }, { "ro", "Română" }, { "ar", "العربية" } }

function BookFrames:languageItems()
    local items = {}
    for n, entry in ipairs(LANGUAGES) do
        local code, name = entry[1], entry[2]
        items[n] = { text_func = function() return code and name or _(name) end,
            checked_func = function() return setting("language") == code end,
            callback = function(touchmenu)
                store("language", code)
                if touchmenu then touchmenu:closeMenu() end -- reopen to see the new language
            end }
    end
    return items
end

-- plain lines in the menu itself; tapping them does nothing
function BookFrames:aboutItems()
    local items = {}
    for i, text in ipairs({
        _("Version: ") .. dofile(self.path .. "/_meta.lua").version,
        _("Developer: ") .. "Titaniiiic (Mourad El-Nemr)",
        _("Email: ") .. "mourad.wail2@gmail.com",
        _("Support me at: ") .. "https://ko-fi.com/titaniiiic",
    }) do
        items[i] = { text = text, keep_menu_open = true, callback = function() end }
    end
    return items
end

function BookFrames:menuItems()
    local items = {
            { text = "▦ " .. _("Browse Frames"), callback = function()
                  -- with a frame: its dialog; without one: the folder list
                  if self.current then self:previewCurrent() else self:browse(self.root) end
              end },
            { text = " " .. _("Frame Customization"), sub_item_table = {
                { text = " " .. _("Move, resize and margins"),
                  enabled_func = function() return self.current ~= nil end,
                  callback = function() self:previewCurrent(true) end },
                { text = " " .. _("Frame color (color e-ink)"),
                  enabled_func = function() return self.current ~= nil end,
                  callback = function() self:previewCurrent(false, false, true) end },
                { text = "☾ " .. _("Frame night mode"), checked_func = frameNight, callback = toggleFrameNight },
                { text = " " .. _("Frame Refresh"), sub_item_table_func = function() return self:refreshItems() end },
                { text = " " .. _("Status bar clearance"), sub_item_table_func = function() return self:clearanceItems() end },
                { text = " " .. _("Random or rotating frame"), sub_item_table_func = function() return self:rotationItems() end },
                { text = " " .. _("Hide in PDFs and comics"),
                  checked_func = function() return enabled("skip_fixed") end,
                  callback = function()
                      G_reader_settings:flipNilOrFalse("bookframes_skip_fixed")
                      self:updateClearance()
                      UIManager:setDirty("all", "full")
                  end },
            } },
            { text = " " .. _("Text Margin (Text Customization)"),
              enabled_func = function() return self.current ~= nil and self.ui.rolling ~= nil end,
              callback = function()
                  local paths, index = self:siblings()
                  self:startPreview(paths, index, false, false, false, Panel:extend{ texting = true })
              end },
            { text = " " .. _("Chapter art"), enabled_func = function() return self.ui.rolling ~= nil end,
              callback = function(touchmenu)
                  if touchmenu then touchmenu:closeMenu() end
                  self.chapter_art:customize()
              end },
            { text = " " .. _("Default frames"), sub_item_table_func = function() return self:defaultItems() end },
            { text = " " .. _("Presets"), sub_item_table_func = function() return self:presetItems() end },
            { text = " " .. _("Remove frame from this book"),
              enabled_func = function() return self.current ~= nil end,
              callback = function() self.adjust, self.color = {}, nil; self:apply(nil) end },
            { text = "\239\134\171 " .. _("Language"), sub_item_table_func = function() return self:languageItems() end },
            { text = "\239\128\161 " .. _("Update"), sub_item_table = {
                { text = _("Check for updates"), keep_menu_open = true,
                  callback = function() self:runUpdate() end },
                { text = _("Notify me about new versions"),
                  checked_func = function() return G_reader_settings:nilOrTrue("bookframes_update_check") end,
                  callback = function() G_reader_settings:flipNilOrTrue("bookframes_update_check") end },
            } },
            { text = " " .. _("About"), sub_item_table = self:aboutItems() },
    }
    return items
end

function BookFrames:onTocReset()
    UIManager:nextTick(function() self.chapter_art:refresh() end)
end

function BookFrames:onCloseDocument()
    if self.update_task then UIManager:unschedule(self.update_task) end
    if self.frame_lock then self.frame_lock.detach(self) end
    if self.check_task then UIManager:unschedule(self.check_task) end
    self:freeFrame()
    self.chapter_art:free()
end

return BookFrames
