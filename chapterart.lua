-- Chapter art as part of the book's layout (CSS), for reflowable books (EPUB, FB2...).
-- Each table of contents entry gets a selector; the art is that element's background, in its own padding.
local Device = require("device")
local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local FrameContainer = require("ui/widget/container/framecontainer")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local bit = require("bit")
local Menu = require("ui/widget/menu")
local lfs = require("libs/libkoreader-lfs")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local _ = dofile(DIR .. "i18n.lua")
local movable = dofile(DIR .. "movable.lua")
local Screen = Device.screen

-- chapter start and chapter end each have their own design, width, gap and alignment
local PARTS = { "start", "end" }
local DEFAULTS = { size = 70, gap = 3, align = "center" }
local KEYS = { "start_pos", "night_day", "night_keep" }
for _i, part in ipairs(PARTS) do
    for _j, k in ipairs({ "mode", "size", "gap", "align", "color" }) do KEYS[#KEYS+1] = part .. "_" .. k end
end
local INLINE = { span = true, a = true, em = true, strong = true, b = true, i = true, small = true,
    big = true, sup = true, sub = true, font = true, br = true, img = true, u = true }

local function get(key)
    local v = G_reader_settings:readSetting("bookframes_art_" .. key)
    if v == nil then return DEFAULTS[key] end
    return v
end
-- a part's setting; until changed, it follows the older shared setting
local function partGet(part, key)
    local v = get(part .. "_" .. key)
    if v == nil then v = get(key) end
    return v
end
-- the older "start / end / both" choice
local function usedBefore(part)
    local where = get("where") or "start"
    return where == "both" or where == part
end
local function set(key, value)
    G_reader_settings:saveSetting("bookframes_art_" .. key, value)
    G_reader_settings:flush()
end

-- art night mode, separate from the frame's: light art on black. On by default in night mode,
-- off by default in day mode.
local function artNight()
    if Screen.night_mode then return get("night_keep") ~= true end
    return get("night_day") == true
end

-- "/body/DocFragment[3]/body/div/h2[2]/text().0" -> CSS selector for that heading
local function selector(xp)
    local parts = {}
    for part in xp:gsub("%.%d+$", ""):gmatch("[^/]+") do parts[#parts+1] = part end
    if parts[1] == "body" then table.remove(parts, 1) end
    while #parts > 0 do
        local name = parts[#parts]:match("^[^%[]+")
        if name:sub(1, 4) == "text" or INLINE[name] then table.remove(parts) else break end
    end
    if #parts == 0 then return end
    local last = parts[#parts]:match("^[^%[]+")
    local out = {}
    for i, part in ipairs(parts) do
        local name, n = part:match("^([^%[]+)%[?(%d*)%]?$")
        if not name then return end
        out[i] = name == "body" and name or name .. ":nth-of-type(" .. (n ~= "" and n or "1") .. ")"
    end
    local css = table.concat(out, " > ")
    if last == "DocFragment" then css = css .. " > body > :first-child"
    elseif last == "body" then css = css .. " > :first-child" end
    return css
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64(data)
    local out = {}
    for i = 1, #data, 3 do
        local a, b, c = data:byte(i, i + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        local function ch(shift) local k = math.floor(n / shift) % 64 + 1; return B64:sub(k, k) end
        out[#out+1] = ch(262144) .. ch(4096) .. (b and ch(64) or "=") .. (c and ch(1) or "=")
    end
    return table.concat(out)
end

-- PNG chunk checksum
local function crc32(data)
    local c = -1
    for i = 1, #data do
        c = bit.bxor(c, data:byte(i))
        for _bit = 1, 8 do c = bit.bxor(bit.rshift(c, 1), bit.band(0xEDB88320, -bit.band(c, 1))) end
    end
    return bit.bnot(c)
end

local function be32(n)
    return string.char(bit.band(bit.rshift(n, 24), 255), bit.band(bit.rshift(n, 16), 255),
        bit.band(bit.rshift(n, 8), 255), bit.band(n, 255))
end

-- where a palette PNG keeps its colors: data position and length of the PLTE chunk
local function findPalette(data)
    local at = 9
    while at + 7 <= #data do
        local a, b, c, d = data:byte(at, at + 3)
        local len, kind = ((a * 256 + b) * 256 + c) * 256 + d, data:sub(at + 4, at + 7)
        if kind == "PLTE" then return at + 8, len end
        if kind == "IDAT" then return end
        at = at + 12 + len
    end
end

-- the same PNG with its palette tinted like a frame: black becomes the color, grays lighter shades.
-- dark: the background becomes black and the art the color. invert: flip the result, for night mode.
local function recolor(data, r, g, b, dark, invert)
    local at, len = findPalette(data)
    if not at or data:byte(26) ~= 3 then return data end
    local out = {}
    for i = at, at + len - 1, 3 do
        local pr, pg, pb = data:byte(i, i + 2)
        local v = (pr * 0.299 + pg * 0.587 + pb * 0.114) / 255
        local function mix(c)
            local m = dark and c * (1 - v) or c + (255 - c) * v
            m = math.floor(m + 0.5)
            return invert and 255 - m or m
        end
        out[#out+1] = string.char(mix(r), mix(g), mix(b))
    end
    local plte = table.concat(out)
    return data:sub(1, at - 1) .. plte .. be32(crc32("PLTE" .. plte)) .. data:sub(at + len + 4)
end

local Art = {}
Art.__index = Art

function Art.new(plugin)
    return setmetatable({ plugin = plugin, root = plugin.path .. "/chapterart", images = {} }, Art)
end

function Art:free() self.images = {} end

-- true when the file must be flipped to look right: KOReader's night mode inverts the whole screen,
-- and unless "invert images" is chosen it also flips the book's images back beforehand
function Art:flips()
    if not Screen.night_mode then return false end
    local conf = self.plugin.ui.document and self.plugin.ui.document.configurable
    local keeps_images = conf and conf.nightmode_images ~= 0
    return not keeps_images
end

function Art:nightState()
    local conf = self.plugin.ui.document and self.plugin.ui.document.configurable
    return tostring(Screen.night_mode) .. tostring(conf and conf.nightmode_images)
end

-- called on repaint: rebuild the art after night mode has been switched
function Art:syncNight()
    if not self.plugin.ui.rolling or not self.night_state or self.night_state == self:nightState() then return end
    self.night_state = self:nightState()
    UIManager:nextTick(function() self:refresh() end)
end

-- data URI and height/width ratio of a PNG, in a "#RRGGBB" color or its own
function Art:image(path, color)
    local dark, invert = artNight(), self:flips()
    local key = path .. (color or "") .. tostring(dark) .. tostring(invert)
    local img = self.images[key]
    if img == nil then
        img = false
        local f = io.open(path, "rb")
        if f then
            local data = f:read("*a")
            f:close()
            if data:sub(2, 4) == "PNG" then
                local function int(at)
                    local a, b, c, d = data:byte(at, at + 3)
                    return ((a * 256 + b) * 256 + c) * 256 + d
                end
                local r, g, b
                if color then r, g, b = self.plugin.palette.toRgb(color) end
                local can_color = data:byte(26) == 3 -- palette PNG
                if r then
                    data = recolor(data, r, g, b, dark, invert)
                elseif dark or invert then
                    -- white on black, or the plain design flipped
                    data = recolor(data, dark and 255 or 0, dark and 255 or 0, dark and 255 or 0, dark, invert)
                end
                img = { ratio = int(21) / int(17), can_color = can_color,
                    uri = "data:image/png;base64," .. base64(data) }
            end
        end
        self.images[key] = img
    end
    return img or nil
end

-- used when there is no art yet, and in place of the removed "match" setting
local FALLBACK = "Classic/Diamond.png"

function Art:mode(part)
    local ds = self.plugin.ui.doc_settings
    local mode = ds:readSetting("bookframe_art_" .. part)
        or (usedBefore(part) and ds:readSetting("bookframe_art"))
        or get(part .. "_mode")
        or (usedBefore(part) and get("mode"))
        or "off"
    if mode == "match" then return FALLBACK end
    return mode
end

-- where the start art goes: "above" or "below" the chapter's name
function Art:position()
    return get("start_pos") or "above"
end

-- every chapter art setting as it is on this book, for presets
function Art:snapshot()
    local s = { start_pos = self:position(), night_day = get("night_day") == true,
        night_keep = get("night_keep") == true }
    for _i, part in ipairs(PARTS) do
        s[part] = { mode = self:mode(part), size = partGet(part, "size"), gap = partGet(part, "gap"),
            align = partGet(part, "align"), color = partGet(part, "color") }
    end
    return s
end

-- put a snapshot back; the caller calls refresh() afterwards
function Art:restore(s)
    set("start_pos", s.start_pos)
    -- presets saved by older versions have no art night mode
    if s.night_day ~= nil then set("night_day", s.night_day) end
    if s.night_keep ~= nil then set("night_keep", s.night_keep) end
    set("color", nil) -- older shared color would override "original"
    for _i, part in ipairs(PARTS) do
        local p = s[part]
        for _j, k in ipairs({ "mode", "size", "gap", "align", "color" }) do set(part .. "_" .. k, p[k]) end
        self.plugin.ui.doc_settings:saveSetting("bookframe_art_" .. part, p.mode)
    end
end

-- the art file to use
function Art:files(part)
    local mode = self:mode(part)
    if mode == "off" then return {} end
    return { self.root .. "/" .. mode }
end

function Art:buildCss()
    self.night_state = self:nightState()
    local chapters = self.plugin.ui.doc_settings:readSetting("bookframe_art_chapters")
    if not chapters then return "" end
    local css = {}
    local function add(part, padding, position, breaks)
        local files = self:files(part)
        if #files == 0 then return end
        local size, gap, align = partGet(part, "size"), partGet(part, "gap"), partGet(part, "align")
        local groups, done = {}, {}
        for i, xp in ipairs(chapters) do
            local sel = selector(xp)
            if sel and part == "end" then
                -- the last element of the chapter's file, once per file
                local fragment = sel:match("^(DocFragment:nth%-of%-type%(%d+%))")
                sel = nil
                if fragment and not done[fragment] then
                    done[fragment] = true
                    sel = fragment .. " > body > :last-child"
                end
            end
            if sel then
                local k = (i - 1) % #files + 1
                groups[k] = groups[k] or {}
                table.insert(groups[k], sel)
            end
        end
        for k, path in ipairs(files) do
            local img = self:image(path, partGet(part, "color"))
            if img and groups[k] then
                css[#css+1] = string.format([[%s { padding-%s: %.1f%% !important; background-image: url("%s") !important;
background-repeat: no-repeat !important; background-position: %s %s !important; background-size: %d%% auto !important; %s }]],
                    table.concat(groups[k], ",\n"), padding, size * img.ratio + gap, img.uri, align, position, size, breaks)
            end
        end
    end
    local side = self:position() == "below" and "bottom" or "top"
    add("start", side, side, "page-break-inside: avoid !important;")
    add("end", "bottom", "bottom",
        "page-break-inside: avoid !important; page-break-before: avoid !important;")
    if #css == 0 then return "" end
    return "\n" .. table.concat(css, "\n") .. "\n"
end

-- called once, before the book is first laid out
function Art:hook()
    local tweak = self.plugin.ui.styletweak
    if not tweak then return end
    self.css = self:buildCss()
    local original = tweak.getCssText
    tweak.getCssText = function(t) return (original(t) or "") .. self.css end
end

-- find the chapters, and lay the book out again only if the style changed
function Art:refresh()
    local ui = self.plugin.ui
    if not ui.rolling or not ui.styletweak or not ui.document then return end
    ui.toc:fillToc()
    local chapters = {}
    for _i, item in ipairs(ui.toc.toc or {}) do
        if item.xpointer then chapters[#chapters+1] = item.xpointer end
    end
    ui.doc_settings:saveSetting("bookframe_art_chapters", chapters)
    local css = self:buildCss()
    if css == self.css then return end
    self.css = css
    ui.doc_settings:flush()
    ui:handleEvent(Event:new("ApplyStyleSheet"))
    UIManager:setDirty("all", "full")
end

function Art:choose(part, mode)
    self.plugin.ui.doc_settings:saveSetting("bookframe_art_" .. part, mode)
    self.plugin.ui.doc_settings:flush()
    set(part .. "_mode", mode)
    self:refresh()
end

local Panel = InputContainer:extend{ art = nil, at_top = false, part = "start" }

function Panel:init()
    self.dimen = { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.before = {}
    for _i, k in ipairs(KEYS) do self.before[k] = G_reader_settings:readSetting("bookframes_art_" .. k) end
    self.before_book = {}
    for _i, part in ipairs(PARTS) do
        self.before_book[part] = self.art.plugin.ui.doc_settings:readSetting("bookframe_art_" .. part)
    end
    -- opening with no art anywhere shows the first design; Cancel undoes it
    local art = self.art
    if art:mode("start") == "off" and art:mode("end") == "off" then art:choose("start", FALLBACK) end
    -- remember the reading position and the chapter being read
    local doc = art.plugin.ui.document
    self.origin = doc:getXPointer()
    local page = doc:getCurrentPage()
    for _i, xp in ipairs(art.plugin.ui.doc_settings:readSetting("bookframe_art_chapters") or {}) do
        if not self.chapter or doc:getPageFromXPointer(xp) <= page then self.chapter = xp end
    end
    self:build()
    self:jump()
end

-- false only when the page surely has no text on it
local function hasText(doc, page)
    local ok, text = pcall(function()
        local from = doc:getPageXPointer(page)
        local to = page < doc:getPageCount() and doc:getPageXPointer(page + 1)
        if from and to then return doc:getTextFromXPointers(from, to) end
    end)
    if not ok or type(text) ~= "string" then return true end
    return text:gsub("\194\160", ""):find("%S") ~= nil
end

-- the nearest page with text, looking from page towards last
local function textPage(doc, page, last)
    for p = page, last, last < page and -1 or 1 do
        if hasText(doc, p) then return p end
    end
    return page
end

-- show the page that holds the art being edited
function Panel:jump()
    UIManager:nextTick(function()
        local ui, xp = self.art.plugin.ui, self.chapter
        if not xp or not ui.document then return end
        local doc = ui.document
        local first, count = doc:getPageFromXPointer(xp), doc:getPageCount()
        local page
        if self.part == "start" then
            page = textPage(doc, first, math.min(first + 3, count))
        else
            -- end art sits at the end of the chapter's file: the page before the next file
            local n = tonumber(xp:match("DocFragment%[(%d+)%]")) or 1
            local after = string.format("/body/DocFragment[%d]", n + 1)
            local last = doc:isXPointerInDocument(after) and doc:getPageFromXPointer(after) - 1 or count
            page = textPage(doc, math.max(last, first), first)
        end
        ui:handleEvent(Event:new("GotoPage", page))
        UIManager:setDirty("all", "full")
    end)
end

-- preset colors, fine tuning of red/green/blue, or any hex code; each part has its own
function Panel:colorRows()
    local art, part = self.art, self.part
    local palette = art.plugin.palette
    local color = partGet(part, "color")
    local function b(text, fn) return { text = text, callback = fn or function() end } end
    local function set(hex)
        return function() self:setColor(hex) end
    end
    local title = (part == "start" and _("Chapter start color: ") or _("Chapter end color: "))
        .. (color or _("original"))
    if not Screen:isColorEnabled() then title = title .. _(" (color rendering is off)") end
    local rows = {
        { b(_("Chapter start"), function() self:show("start") end), b(_("Chapter end"), function() self:show("end") end) },
        { b(title) },
    }
    local file = art:files(part)[1]
    local img = file and art:image(file)
    if img and not img.can_color then
        rows[#rows+1] = { b(_("This design keeps its own colors")) }
    end
    for i = 1, #palette.colors, 4 do
        local row = {}
        for j = i, i + 3 do
            local name, hex = palette.colors[j][1], palette.colors[j][2]
            row[#row+1] = b((color == hex and "● " or "") .. _(name), set(hex))
        end
        rows[#rows+1] = row
    end
    local r, g, bl = palette.toRgb(color or "#000000")
    for i, name in ipairs(palette.channels) do
        local function shift(by)
            return function()
                local c = { r, g, bl }
                c[i] = math.max(0, math.min(255, c[i] + by))
                self:setColor(palette.toHex(c[1], c[2], c[3]))
            end
        end
        rows[#rows+1] = { b("−", shift(-17)), b(string.format("%s: %d", _(name), ({ r, g, bl })[i])),
            b("+", shift(17)) }
    end
    rows[#rows+1] = { b(_("Original"), set(nil)), b(_("Hex code…"), function() self:hexDialog() end) }
    rows[#rows+1] = { b(_("Cancel"), function() self:finish(false) end),
        b(self.at_top and _("Panel down") or _("Panel up"), function() self.at_top, self.movable = not self.at_top, nil; self:refresh() end),
        b(_("Back"), function() self.coloring = false; self:refresh() end) }
    return rows
end

function Panel:setColor(hex)
    set(self.part .. "_color", hex)
    self.art:refresh()
    self:refresh()
    self:jump()
end

function Panel:hexDialog()
    local palette, dialog = self.art.plugin.palette, nil
    dialog = InputDialog:new{
        title = _("Color code, for example #1565C0"),
        input = partGet(self.part, "color") or "#",
        buttons = {{
            { text = _("‹ Back"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("OK"), is_enter_default = true, callback = function()
                local r, g, b = palette.toRgb(dialog:getInputText())
                if not r then
                    UIManager:show(InfoMessage:new{ text = _("Enter 6 characters, 0-9 or A-F."), timeout = 2 })
                    return
                end
                UIManager:close(dialog)
                self:setColor(palette.toHex(r, g, b))
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- switch between chapter start and end, moving the panel off the art
function Panel:show(part)
    self.part, self.at_top = part, part == "end"
    self:refresh()
    self:jump()
end

function Panel:build()
    local art, part = self.art, self.part
    local function b(text, fn) return { text = text, callback = fn or function() end } end
    local function change(key, value) set(key, value); art:refresh(); self:refresh(); self:jump() end
    local function step(key, by, low, high)
        return function()
            change(part .. "_" .. key, math.max(low, math.min(high, partGet(part, key) + by)))
        end
    end
    local function options(current, list, fn)
        local row = {}
        for i, o in ipairs(list) do
            row[i] = b((current == o[1] and "● " or "") .. o[2], function() fn(o[1]) end)
        end
        return row
    end
    local mode = art:mode(part)
    local name = mode == "off" and _("Off") or mode:match("([^/]+)%.%w+$")
    local rows = {
        options(part, { { "start", _("Chapter start") }, { "end", _("Chapter end") } },
            function(v) self:show(v) end),
        { b("◀", function() self:cycle(-1) end), b((name:gsub("_", " "))), b("▶", function() self:cycle(1) end) },
        { b("− 10", step("size", -10, 10, 100)), b("− 2", step("size", -2, 10, 100)),
          b(string.format(_("Width %d%%"), partGet(part, "size"))),
          b("+ 2", step("size", 2, 10, 100)), b("+ 10", step("size", 10, 10, 100)) },
        { b(_("Gap −"), step("gap", -1, 0, 30)), b(string.format(_("Gap %d%%"), partGet(part, "gap"))),
          b(_("Gap +"), step("gap", 1, 0, 30)) },
        { b(_("▦ Browse art"), function() self:browse(art.root) end),
          b(" " .. _("Color"), function() self.coloring = true; self:refresh() end) },
        options(partGet(part, "align"), { { "left", _("Left") }, { "center", _("Center") }, { "right", _("Right") } },
            function(v) change(part .. "_align", v) end),
    }
    if part == "start" then
        table.insert(rows, options(art:position(), { { "above", _("Above title") }, { "below", _("Under title") } },
            function(v) change("start_pos", v) end))
    end
    table.insert(rows, { b(artNight() and "☾ " .. _("Art night mode: on") or "☾ " .. _("Art night mode: off"), function()
        if Screen.night_mode then change("night_keep", artNight()) else change("night_day", not artNight()) end
    end) })
    table.insert(rows, { b(_("Cancel"), function() self:finish(false) end),
        b(self.at_top and _("Panel down") or _("Panel up"), function() self.at_top, self.movable = not self.at_top, nil; self:refresh() end),
        b(_("Apply"), function() self:finish(true) end) })
    if self.coloring then rows = self:colorRows() end
    movable(self, ButtonTable:new{ width = math.floor(self.dimen.w * 0.9), buttons = rows, show_parent = self }, 3, 6)
end

function Panel:cycle(by)
    local art, list, at = self.art, { "off" }, 1
    for _i, folder in ipairs((art.plugin:list(art.root))) do
        local _f, files = art.plugin:list(art.root .. "/" .. folder)
        for _j, name in ipairs(files) do list[#list+1] = folder .. "/" .. name end
    end
    for i, mode in ipairs(list) do if mode == art:mode(self.part) then at = i end end
    art:choose(self.part, list[(at - 1 + by) % #list + 1])
    self:refresh()
    self:jump()
end

-- use a design picked from the folders or the thumbnails
function Panel:pick(mode)
    self.art.plugin:closeMenus()
    self.art:choose(self.part, mode)
    self:refresh()
    self:jump()
end

function Art:favorites()
    return G_reader_settings:readSetting("bookframes_art_favorites") or {}
end

function Art:isFavorite(path)
    return self:favorites()[path:sub(#self.root + 2)] == true
end

function Art:toggleFavorite(path)
    local list, rel = self:favorites(), path:sub(#self.root + 2)
    list[rel] = not list[rel] or nil
    set("favorites", list)
end

-- thumbnails: one wide design per row
function Panel:grid(paths, back)
    local art, plugin = self.art, self.art.plugin
    local owner = {
        isFavorite = function(_o, path) return art:isFavorite(path) end,
        toggleFavorite = function(_o, path) art:toggleFavorite(path) end,
        startPreview = function(_o, list, index) self:pick(list[index]:sub(#art.root + 2)) end,
        closeMenu = function(_o, grid) plugin:closeMenu(grid) end,
    }
    -- Back is only offered inside a chapter art directory
    if back then
        owner.back = function(_o, grid) back(grid) end
        owner.closeAll = function() plugin:closeMenus(); UIManager:setDirty("all", "full") end
    end
    plugin:showGrid(paths, owner, 1, 6)
end

-- the chapter art folders, browsed like the frame folders; dir = nil shows the starred designs
function Panel:browse(dir)
    local art, plugin = self.art, self.art.plugin
    local items, paths, menu = {}, {}, nil
    local inside = dir ~= art.root -- the favorites (dir = nil) count too
    -- a list closes itself when an item is tapped, so going back reopens the parent directory
    local function up()
        plugin:closeMenus()
        self:browse(dir and dir:match("^(.*)/[^/]+$") or art.root)
    end
    local function add(path)
        if path:lower():match("%.png$") and lfs.attributes(path, "mode") == "file" then paths[#paths+1] = path end
    end
    if dir then
        local folders, files = plugin:list(dir)
        for _i, name in ipairs(folders) do
            items[#items+1] = { text = name:gsub("_", " ") .. "  ›",
                callback = function() self:browse(dir .. "/" .. name) end }
        end
        for _i, name in ipairs(files) do add(dir .. "/" .. name) end
    else
        for rel in pairs(art:favorites()) do add(art.root .. "/" .. rel) end
        table.sort(paths)
    end
    -- a folder of designs only (or the favorites) opens straight as thumbnails
    if #paths > 0 and #items == 0 and dir ~= art.root then
        self:grid(paths, inside and up or nil)
        return
    end
    if dir == art.root then
        table.insert(items, 1, { text = _("‹ Back"), callback = function()
            plugin:closeMenus(); plugin:backToMenu() end })
        items[#items+1] = { text = _("★ Favorites"), callback = function() self:browse(nil) end }
        items[#items+1] = { text = _("Off"), callback = function() self:pick("off") end }
    end
    if #paths > 0 then
        items[#items+1] = { text = _("▦ Thumbnail grid"), callback = function() self:grid(paths, inside and function(grid) plugin:closeMenu(grid) end or nil) end }
    end
    if #items == 0 then
        if not dir then self:browse(art.root) end -- stay in the browser when nothing is starred
        UIManager:show(InfoMessage:new{ text = _("No designs here yet. Long-press a design to star it.") })
        return
    end
    if inside then
        table.insert(items, 1, { text = _("‹ Back"), callback = up })
    end
    local title = not dir and _("★ Favorites") or dir == art.root and _("Chapter art") or dir:match("[^/]+$")
    menu = Menu:new{ title = title, item_table = items, is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight() }
    menu.close_callback = function() plugin:closeMenu(menu) end
    plugin.menus = plugin.menus or {}
    table.insert(plugin.menus, menu)
    UIManager:show(menu)
    -- designs lying next to sub-folders: show their thumbnails on top of the list
    if #paths > 0 then self:grid(paths, inside and function(grid) plugin:closeMenu(grid) end or nil) end
end

function Panel:paintTo(bb, x, y)
    local size = self.box:getSize()
    local edge = math.floor(self.dimen.h * 0.04)
    local top = self.at_top and edge or self.dimen.h - size.h - edge
    self.movable:paintTo(bb, x + math.floor((self.dimen.w - size.w) / 2), y + top)
end

function Panel:refresh()
    self:build()
    UIManager:setDirty("all", "ui")
end

function Panel:onGesture(ev)
    InputContainer.onGesture(self, ev)
    return true
end

function Panel:finish(keep)
    local art = self.art
    if not keep then
        for _i, k in ipairs(KEYS) do set(k, self.before[k]) end
        for _i, part in ipairs(PARTS) do
            art.plugin.ui.doc_settings:saveSetting("bookframe_art_" .. part, self.before_book[part])
        end
    end
    UIManager:close(self)
    art:refresh()
    -- back to where the reader was
    local ui, origin = art.plugin.ui, self.origin
    UIManager:nextTick(function()
        if ui.document then ui:handleEvent(Event:new("GotoXPointer", origin)) end
    end)
    UIManager:setDirty("all", "full")
end

function Art:customize()
    self.plugin:closeMenus()
    self:refresh()
    UIManager:show(Panel:new{ art = self })
    UIManager:setDirty("all", "ui")
end

return Art
