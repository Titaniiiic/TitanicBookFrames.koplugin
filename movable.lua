-- A dialog box with a grip at the top: swipe it, or hold and drag, to move the dialog.
-- The gestures are our own (not MovableContainer's), so plugins that switch off dialog
-- dragging, such as ZenOS, leave these dialogs movable.
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local MovableContainer = require("ui/widget/container/movablecontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local TextWidget = require("ui/widget/textwidget")
local GestureRange = require("ui/gesturerange")
local UIManager = require("ui/uimanager")
local Blitbuffer = require("ffi/blitbuffer")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local Screen = require("device").screen

local function clamp(v, lo, hi) return math.max(lo, math.min(v, hi)) end

local function makeBox(content, bar_height)
    local box = MovableContainer:new{ content, unmovable = true }

    local function onBar(pos)
        local d = box.dimen
        return d ~= nil and pos.x >= d.x and pos.x <= d.x + d.w
            and pos.y >= d.y and pos.y <= d.y + bar_height
    end

    -- every paint limits the position, however the dialog got there (swipe, drag,
    -- "Panel to top/bottom", a taller dialog or a rotated screen): up to half the dialog
    -- may leave the left or right edge; the top bar never leaves the top or bottom
    box.paintTo = function(self, bb, x, y)
        local w = self[1]:getSize().w
        local half = math.floor(w / 2)
        local left = clamp(x + self._moved_offset_x, -half, Screen:getWidth() - w + half)
        local top = clamp(y + self._moved_offset_y, 0, math.max(0, Screen:getHeight() - bar_height))
        self._moved_offset_x, self._moved_offset_y = left - x, top - y
        return MovableContainer.paintTo(self, bb, x, y)
    end

    -- move by (dx, dy); with no arguments, go back to the starting position
    local function move(dx, dy)
        local before = box.dimen:copy()
        if dx then
            box._moved_offset_x = math.floor(box._moved_offset_x + dx + 0.5)
            box._moved_offset_y = math.floor(box._moved_offset_y + dy + 0.5)
        else
            box._moved_offset_x, box._moved_offset_y = 0, 0
        end
        UIManager:setDirty("all", function() return "ui", before:combine(box.dimen) end)
    end

    local range = function() return Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() } end
    local events = {}
    for name, ges in pairs({ BarTouch = "touch", BarSwipe = "swipe", BarHold = "hold",
            BarHoldPan = "hold_pan", BarHoldRelease = "hold_release", BarPan = "pan",
            BarPanRelease = "pan_release" }) do
        events[name] = { GestureRange:new{ ges = ges, range = range } }
    end
    box.ges_events = events

    -- a drag counts only if it started on the top bar; other gestures are left
    -- to the dialog (they change or drag the frame)
    local touched, held, panned
    box.onBarTouch = function(_, _, ges)
        touched, held, panned = onBar(ges.pos), nil, nil
        return false
    end
    box.onBarSwipe = function(_, _, ges)
        if not onBar(ges.pos) then return false end
        touched, panned = false, nil
        local d, dir = ges.distance, ges.direction
        local diagonal = d / math.sqrt(2)
        local x = dir:find("east") and 1 or dir:find("west") and -1 or 0
        local y = dir:find("south") and 1 or dir:find("north") and -1 or 0
        local step = x ~= 0 and y ~= 0 and diagonal or d
        move(x * step, y * step)
        return true
    end
    box.onBarHold = function(_, _, ges)
        if not onBar(ges.pos) then return false end
        held = { x = ges.pos.x, y = ges.pos.y }
        return true
    end
    box.onBarHoldPan = function() return held ~= nil end
    box.onBarHoldRelease = function(_, _, ges)
        if not held then return false end
        local dx, dy = ges.pos.x - held.x, ges.pos.y - held.y
        held, touched = nil, false
        local threshold = Screen:scaleBySize(5)
        if math.abs(dx) < threshold and math.abs(dy) < threshold then move() else move(dx, dy) end
        return true
    end
    box.onBarPan = function(_, _, ges)
        if not touched then return false end
        panned = { x = ges.relative.x, y = ges.relative.y }
        return true
    end
    box.onBarPanRelease = function()
        if not panned then return false end
        move(panned.x, panned.y)
        panned, touched = nil, false
        return true
    end
    return box
end

return function(panel, buttons, bordersize, padding)
    local grip = CenterContainer:new{
        dimen = Geom:new{ w = buttons:getSize().w, h = Screen:scaleBySize(40) },
        TextWidget:new{ text = "━━━━━━", face = Font:getFace("cfont", 18) },
    }
    panel.box = FrameContainer:new{ background = Blitbuffer.COLOR_WHITE, bordersize = bordersize,
        padding = padding, VerticalGroup:new{ grip, buttons } }
    if panel.movable then
        panel.movable[1] = panel.box
        panel.movable.dimen = nil -- the size may have changed; the position is kept
    else
        panel.movable = makeBox(panel.box, Screen:scaleBySize(48))
    end
    panel[1] = panel.movable
end
