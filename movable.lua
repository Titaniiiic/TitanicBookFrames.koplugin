-- A dialog box with a grip at the top middle: hold it and drag to move the dialog.
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local MovableContainer = require("ui/widget/container/movablecontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local TextWidget = require("ui/widget/textwidget")
local Blitbuffer = require("ffi/blitbuffer")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local Screen = require("device").screen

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
        local box = MovableContainer:new{ panel.box }
        -- only a gesture that starts on the top bar moves the dialog; elsewhere,
        -- swipes are left to the dialog itself (they change or drag the frame)
        local function onBar(ges)
            local d = box.dimen
            return d and ges.pos.x >= d.x and ges.pos.x <= d.x + d.w
                and ges.pos.y >= d.y and ges.pos.y <= d.y + Screen:scaleBySize(48)
        end
        for _, name in ipairs({ "onMovableTouch", "onMovableSwipe", "onMovableHold" }) do
            box[name] = function(self, arg, ges)
                if onBar(ges) then return MovableContainer[name](self, arg, ges) end
                self._touch_pre_pan_was_inside = false
                return false
            end
        end
        -- KOReader keeps swiped dialogs on screen; let them go as far as held ones
        box._moveBy = function(self, dx, dy) return MovableContainer._moveBy(self, dx, dy) end
        panel.movable = box
    end
    panel[1] = panel.movable
end
