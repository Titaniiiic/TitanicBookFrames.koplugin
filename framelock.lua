-- "Keep frame still on page turns": on a plain page turn, refresh only the
-- area inside the frame (and outside it), never the frame's own strips.
local Device = require("device")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local Screen = Device.screen

local M = {}

-- areas to refresh: inside the frame, plus whatever lies above or below it
local function areas(plugin)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local fx, fy, fw, fh = plugin.frame_box(plugin.adjust)
    local i = plugin.insets[plugin.current] or { 80, 80, 80, 80 }
    local kx, ky = fw / 1264, fh / 1680
    local list = {}
    local function add(x0, y0, x1, y1)
        x0, y0 = math.max(0, x0), math.max(0, y0)
        x1, y1 = math.min(sw, x1), math.min(sh, y1)
        if x1 > x0 and y1 > y0 then
            table.insert(list, Geom:new{ x = x0, y = y0, w = x1 - x0, h = y1 - y0 })
        end
    end
    local bottom = fy + fh - math.ceil(i[4] * ky) -- inner bottom edge
    local left = fx + math.ceil(i[1] * kx) -- inner left and right edges
    local right = fx + fw - math.ceil(i[2] * kx)
    -- The page and the status bar are one rectangle, so they update together.
    -- main.lua keeps the bar between the frame's side strips, so it fits in it.
    local last = bottom
    local view = plugin.ui.view
    local footer = view.footer
    if view.footer_visible and footer and footer.getHeight then
        local y1 = sh - (plugin.shift and plugin.shift.bottom or 0)
        local d = footer.footer_content and footer.footer_content.dimen
        if d and d.y and d.h > 0 then y1 = math.max(y1, d.y + d.h) end
        last = math.max(bottom, math.min(y1, fy + fh))
        -- margins below zero can make the bar wider than the inside of the frame
        if plugin.side then
            left, right = math.min(left, plugin.side.left), math.max(right, sw - plugin.side.right)
        end
    end
    local top = fy + math.ceil(i[3] * ky)
    -- text margins can put the text over the frame: refresh wherever the text reaches
    if plugin.ui.rolling then
        local conf = plugin.ui.document.configurable
        local unit = Screen:scaleBySize(1000) / 1000
        local h = conf.h_page_margins
        local added = view.footer_visible and footer and not footer.reclaim_height and footer:getHeight() or 0
        left = math.min(left, math.floor(h[1] * unit))
        right = math.max(right, sw - math.floor(h[2] * unit))
        top = math.min(top, math.floor(conf.t_page_margin * unit))
        last = math.max(last, sh - math.floor(conf.b_page_margin * unit) - added)
    end
    add(left, top, right, last)
    add(0, 0, sw, fy)
    add(0, fy + fh, sw, sh)
    return list
end

local function clip(plugin)
    if not UIManager._refresh_stack[1] then UIManager:_refresh("partial") end
    local out = {}
    -- one update per area: a second one (the status bar's own) would show late
    for _, area in ipairs(areas(plugin)) do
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
    -- skip invisible overlays (Bookends keeps one above the reader at all times)
    local top
    for n = #UIManager._window_stack, 1, -1 do
        top = UIManager._window_stack[n].widget
        if not top.invisible then break end
    end
    if top ~= plugin.ui or plugin.previewing
            or not plugin.current or plugin:hidden()
            or not G_reader_settings:nilOrTrue("bookframes_lock_frame")
            -- PDF, CBZ and DjVu pages may refresh the frame if the user asks
            or (plugin.ui.paging and G_reader_settings:nilOrTrue("bookframes_refresh_pdf")) then
        -- a menu or dialog is up (or the lock is off): next repaint is a normal one
        plugin.lock_look, plugin.lock_page = nil, nil
        return
    end
    local fx, fy, fw, fh = plugin.frame_box(plugin.adjust)
    local look = table.concat({ plugin.current, tostring(plugin.color), fx, fy, fw, fh,
        tostring(Screen.night_mode), tostring(G_reader_settings:isTrue("bookframes_night_day")),
        tostring(plugin.ui.view.dogear_visible), -- the bookmark sits on the frame: refresh it too
        tostring(G_reader_settings:isTrue("bookframes_night_keep")) }, "|")
    local state = plugin.ui.view.state
    local page = tostring(state.page) .. ":" .. tostring(state.pos)
    -- only a page turn with an unchanged frame is clipped
    if plugin.lock_look == look and plugin.lock_page ~= page then
        table.insert(UIManager._refresh_func_stack, function() clip(plugin) end)
    end
    plugin.lock_look, plugin.lock_page = look, page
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
