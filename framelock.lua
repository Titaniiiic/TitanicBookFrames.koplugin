-- "Keep frame still on page turns": while reading, refresh the page and overlays, not the frame.
local Device = require("device")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local Screen = Device.screen

local M = {}

-- The areas a locked page may refresh: the text margins plus a hair, and the status bar,
-- Bookends lines and bookmark icon wherever they sit.
local function areas(plugin, corner)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local out = {}
    local function add(x0, y0, x1, y1)
        x0, y0 = math.max(0, math.floor(x0)), math.max(0, math.floor(y0))
        x1, y1 = math.min(sw, math.ceil(x1)), math.min(sh, math.ceil(y1))
        if x1 <= x0 or y1 <= y0 then return end
        -- already covered: a separate update would show late
        for _, a in ipairs(out) do
            if x0 >= a.x and y0 >= a.y and x1 <= a.x + a.w and y1 <= a.y + a.h then return end
        end
        table.insert(out, Geom:new{ x = x0, y = y0, w = x1 - x0, h = y1 - y0 })
    end

    local view = plugin.ui.view
    local footer = view.footer
    local left, top, right, bottom
    if plugin.ui.rolling then
        local conf = plugin.ui.document.configurable
        left = Screen:scaleBySize(conf.h_page_margins[1])
        right = sw - Screen:scaleBySize(conf.h_page_margins[2])
        top = Screen:scaleBySize(conf.t_page_margin) + plugin:zenTop()
        bottom = sh - Screen:scaleBySize(conf.b_page_margin)
            - (footer.reclaim_height and 0 or footer:getHeight())
    else
        -- PDFs and comics have no text margins, so there it is the inside of the frame
        local edges = plugin:innerEdges(plugin.insets[plugin.current])
        left, top, right, bottom = edges.left, edges.top, sw - edges.right, sh - edges.bottom
    end
    -- 0.1 mm past the margins on every side: some fonts draw outside them and would ghost
    local spill = math.ceil(0.1 * (Device.display_dpi or Screen:getDPI()) / 25.4)
    add(left - spill, top - spill, right + spill, bottom + spill)

    -- the status bar, where it was last drawn
    local d = view.footer_visible and footer.footer_content and footer.footer_content.dimen
    if d then add(d.x, d.y, d.x + d.w, d.y + d.h) end

    -- Bookends lines: where they are now, and where they were, so shorter text leaves no trace
    local bk = view.view_modules and view.view_modules.bookends
    local now = {}
    if bk and bk.enabled and not bk._format_hidden then
        local function keep(x, y, w, h)
            if y and h then table.insert(now, { x or 0, y, x and w or sw, h }) end
        end
        for _, entry in pairs(bk.widget_cache or {}) do
            local size = entry.widget:getSize()
            keep(entry.x, entry.y, size.w, size.h)
        end
        for _, r in ipairs(bk._hold_rects or {}) do keep(r.x, r.y, r.w, r.h) end
    end
    for _, list in ipairs({ now, plugin.last_overlays or {} }) do
        for _, r in ipairs(list) do add(r[1], r[2], r[1] + r[3], r[2] + r[4]) end
    end
    plugin.last_overlays = now

    -- the bookmark or Book Nook Charms icon: only its own patch of the corner
    local dogear = view.dogear
    if corner and dogear and dogear.vgroup and dogear[1] and dogear[1].dimen then
        local size = dogear.vgroup:getSize() -- includes the charm's right margin
        add(sw - size.w, 0, sw, dogear[1].dimen.h)
    end
    return out
end

-- changes that need one normal refresh, because something outside the text area changed
local function layoutKey(plugin)
    local view = plugin.ui.view
    local key = { tostring(view.footer_visible) }
    if plugin.ui.rolling then
        local conf = plugin.ui.document.configurable
        for _, v in ipairs({ conf.h_page_margins[1], conf.h_page_margins[2],
                conf.t_page_margin, conf.b_page_margin }) do
            table.insert(key, tostring(v))
        end
    end
    return table.concat(key, ",")
end

local function clip(plugin, corner, follow_full)
    if not UIManager._refresh_stack[1] then UIManager:_refresh("partial") end
    -- KOReader's full refresh (the "Full refresh rate" under E-ink settings) redraws
    -- everything, frame included
    if follow_full then
        for _, r in ipairs(UIManager._refresh_stack) do
            if r.mode == "full" then return end
        end
    end
    local out = {}
    -- one update per area: a second one (the status bar's own) would show late
    for _, area in ipairs(areas(plugin, corner)) do
        local x0, y0, x1, y1, mode, dither, size
        for _, r in ipairs(UIManager._refresh_stack) do
            local ax, ay = math.max(r.region.x, area.x), math.max(r.region.y, area.y)
            local bx = math.min(r.region.x + r.region.w, area.x + area.w)
            local by = math.min(r.region.y + r.region.h, area.y + area.h)
            if bx > ax and by > ay then
                x0, y0 = math.min(x0 or ax, ax), math.min(y0 or ay, ay)
                x1, y1 = math.max(x1 or bx, bx), math.max(y1 or by, by)
                dither = dither or r.dither
                -- the largest request (the page's) decides the refresh mode
                local n = r.region.w * r.region.h
                if not size or n > size then mode, size = r.mode, n end
            end
        end
        if x0 then
            table.insert(out, { mode = mode, dither = dither,
                region = Geom:new{ x = x0, y = y0, w = x1 - x0, h = y1 - y0 } })
        end
    end
    UIManager._refresh_stack = out
end

local function beforeRepaint()
    local plugin = UIManager._bookframes_lock
    if not plugin then return end
    if not next(UIManager._dirty) and not UIManager._refresh_stack[1] then return end
    -- refresh the corner while a bookmark shows, and once more after it goes
    local marked = plugin.ui.view.dogear_visible and true or false
    local corner = marked or plugin.had_bookmark
    plugin.had_bookmark = marked
    -- skip invisible overlays (Bookends keeps one above the reader at all times)
    local top
    for n = #UIManager._window_stack, 1, -1 do
        top = UIManager._window_stack[n].widget
        if not top.invisible then break end
    end
    -- Aggressive Mode: never refresh the frame while reading. The exceptions keep the
    -- screen usable: menus and dialogs (and the repaint that erases them), the first
    -- paint of a book, screen rotation and night mode changes.
    if G_reader_settings:isTrue("bookframes_aggressive")
            and G_reader_settings:nilOrTrue("bookframes_lock_frame") then
        plugin.lock_look = nil
        if top ~= plugin.ui or plugin.previewing or not plugin.current or plugin:hidden() then
            plugin.aggressive_look = nil
            return
        end
        local look = Screen:getWidth() .. "x" .. Screen:getHeight() .. tostring(Screen.night_mode)
            .. layoutKey(plugin)
        if plugin.aggressive_look == look then
            table.insert(UIManager._refresh_func_stack, function() clip(plugin, false) end) -- the bookmark icon is left alone
        end
        plugin.aggressive_look = look
        return
    end
    plugin.aggressive_look = nil
    if top ~= plugin.ui or plugin.previewing
            or not plugin.current or plugin:hidden()
            or not G_reader_settings:nilOrTrue("bookframes_lock_frame")
            -- PDF, CBZ and DjVu pages may refresh the frame if the user asks
            or (plugin.ui.paging and G_reader_settings:nilOrTrue("bookframes_refresh_pdf")) then
        -- a menu or dialog is up (or the lock is off): next repaint is a normal one
        plugin.lock_look = nil
        return
    end
    local fx, fy, fw, fh = plugin.frame_box(plugin.adjust)
    local look = table.concat({ plugin.current, tostring(plugin.color), fx, fy, fw, fh,
        tostring(Screen.night_mode), tostring(G_reader_settings:isTrue("bookframes_night_day")),
        tostring(G_reader_settings:isTrue("bookframes_night_keep")), layoutKey(plugin) }, "|")
    -- every repaint is clipped, not only the page turn: status bar and plugin updates
    -- that follow it must not reach outside the text area either
    if plugin.lock_look == look then
        table.insert(UIManager._refresh_func_stack, function() clip(plugin, corner, true) end)
    end
    plugin.lock_look = look
end

function M.attach(plugin)
    UIManager._bookframes_lock = plugin
    if UIManager._bookframes_hooked then return end
    UIManager._bookframes_hooked = true
    local repaint = UIManager._repaint
    UIManager._repaint = function(self, ...)
        local ok, err = pcall(beforeRepaint)
        if not ok then require("logger").warn("titanicbookframes: frame lock:", err) end
        return repaint(self, ...)
    end
end

function M.detach(plugin)
    if UIManager._bookframes_lock == plugin then UIManager._bookframes_lock = nil end
end

return M
