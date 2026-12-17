-- A group the players marked dead has to look dead: the board draws a cross on
-- the stone itself, in the colour that shows against it. Without that a tap
-- only changes the score line and there is no way to see what was marked.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

package.path = DIR .. "common/?.lua;" .. DIR .. "?.lua;" .. package.path

describe("Go dead-stone marks", function()
    local BoardWidget, Board, Blitbuffer

    local function class()
        local C = {}
        C.__index = C
        function C:extend(t)
            t = t or {}
            setmetatable(t, { __index = C })
            return t
        end
        function C:new(o)
            o = o or {}
            setmetatable(o, { __index = self })
            if o.init then o:init() end
            return o
        end
        return C
    end

    setup(function()
        Blitbuffer = {
            COLOR_WHITE  = { name = "white" },
            COLOR_BLACK  = { name = "black" },
            COLOR_GRAY_9 = { name = "gray9" },
        }
        package.loaded["ffi/blitbuffer"] = Blitbuffer
        package.loaded["ui/geometry"] = { new = function(_, o) return o end }
        package.loaded["ui/gesturerange"] = { new = function(_, o) return o end }
        package.loaded["ui/widget/container/inputcontainer"] = class()
        package.loaded["ui/uimanager"] = {}
        package.loaded["game_display"] = { lineWidth = function() return 1 end }
        BoardWidget = dofile(DIR .. "board_widget.lua")
        Board = dofile(DIR .. "board.lua")
    end)

    local function buffer()
        local log = { rects = {}, circles = {} }
        local bb = { w = 400, h = 400 }
        function bb:paintRect(x, y, w, h, color)
            log.rects[#log.rects + 1] = { x = x, y = y, w = w, h = h, color = color }
        end
        function bb:paintCircle(cx, cy, r, color)
            log.circles[#log.circles + 1] = { cx = cx, cy = cy, r = r, color = color }
        end
        function bb:setPixel() end
        function bb:getPixel() return { blend = function() end } end
        return bb, log
    end

    local function setup9(stones)
        local b = Board:new{ size_id = "9x9" }
        for _, s in ipairs(stones) do b.grid[s[1]][s[2]] = s[3] end
        return b
    end

    -- rects of one colour within `reach` of (cx, cy)
    local function marksNear(log, cx, cy, reach, color)
        local n = 0
        for _, r in ipairs(log.rects) do
            if r.color == color
               and math.abs(r.x - cx) <= reach and math.abs(r.y - cy) <= reach then
                n = n + 1
            end
        end
        return n
    end

    it("draws a white cross on a black stone marked dead", function()
        local b = setup9{ { 5, 5, Board.BLACK } }
        local w = BoardWidget:new{ board = b, size = 300 }
        local cx, cy = w:_toXY(5, 5)

        local bb, log = buffer()
        w:paintTo(bb, 0, 0)
        assert.equals(0, marksNear(log, cx, cy, w.stone_r, Blitbuffer.COLOR_WHITE))

        b.status = "scoring"
        b.dead = {}
        b:toggleDead(5, 5)

        bb, log = buffer()
        w:paintTo(bb, 0, 0)
        assert.is_true(marksNear(log, cx, cy, w.stone_r, Blitbuffer.COLOR_WHITE) > 4)
    end)

    it("draws a black cross on a white stone, and takes it away again", function()
        local b = setup9{ { 5, 5, Board.WHITE } }
        local w = BoardWidget:new{ board = b, size = 300 }
        local cx, cy = w:_toXY(5, 5)

        b.status = "scoring"
        b.dead = {}
        b:toggleDead(5, 5)

        local bb, log = buffer()
        w:paintTo(bb, 0, 0)
        local marked = marksNear(log, cx, cy, w.stone_r, Blitbuffer.COLOR_BLACK)

        b:toggleDead(5, 5)                       -- alive again
        bb, log = buffer()
        w:paintTo(bb, 0, 0)
        assert.is_true(marked > 4)
        assert.is_true(marksNear(log, cx, cy, w.stone_r, Blitbuffer.COLOR_BLACK) < marked)
    end)

    it("still paints the stone itself", function()
        local b = setup9{ { 5, 5, Board.BLACK } }
        b.status = "scoring"
        b.dead = {}
        b:toggleDead(5, 5)
        local w = BoardWidget:new{ board = b, size = 300 }
        local cx, cy = w:_toXY(5, 5)

        local bb, log = buffer()
        w:paintTo(bb, 0, 0)
        local found
        for _, c in ipairs(log.circles) do
            if c.cx == cx and c.cy == cy then found = c end
        end
        assert.is_not_nil(found)
        assert.equals(Blitbuffer.COLOR_BLACK, found.color)
    end)
end)
