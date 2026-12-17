-- The stone is a filled disc one pixel short of its radius plus a blended rim
-- band, so its edge fades instead of stepping. Checked on a fake Blitbuffer:
-- the rim lies between the radius and the fill, the blend lands on the pixels
-- that are partly covered, the white outline keeps its width, and nothing is
-- written outside the panel (setPixel does not bounds-check).
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

package.path = DIR .. "common/?.lua;" .. DIR .. "?.lua;" .. package.path

describe("Go stones", function()
    local BoardWidget, board_mod, line_width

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

    local Blitbuffer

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
        line_width = 1
        package.loaded["game_display"] = { lineWidth = function() return line_width end }
        BoardWidget = dofile(DIR .. "board_widget.lua")
        board_mod = dofile(DIR .. "board.lua")
    end)

    -- A Blitbuffer that records what is drawn on it instead of drawing.
    local function fakeBuffer(w, h)
        local log = { circles = {}, pixels = {} }
        local bb = { w = w, h = h, log = log }
        function bb:paintRect() end
        function bb:paintCircle(cx, cy, r, color)
            log.circles[#log.circles + 1] = { cx = cx, cy = cy, r = r, color = color }
        end
        function bb:setPixel(x, y, color)
            log.pixels[#log.pixels + 1] = { x = x, y = y, color = color, solid = true }
        end
        function bb:getPixel(x, y)
            return { blend = function(_, color, cov)
                log.pixels[#log.pixels + 1] = { x = x, y = y, color = color,
                                                cov = cov, solid = false }
            end }
        end
        return bb
    end

    local function widgetWith(black, white, size)
        local b = board_mod:new{ size_id = "9x9" }
        for _, p in ipairs(black or {}) do b.grid[p[1]][p[2]] = board_mod.BLACK end
        for _, p in ipairs(white or {}) do b.grid[p[1]][p[2]] = board_mod.WHITE end
        return BoardWidget:new{ board = b, size = size or 300 }
    end

    local function draw(widget, w, h)
        local bb = fakeBuffer(w or 400, h or 400)
        widget:paintTo(bb, 0, 0)
        return bb, bb.log
    end

    -- The last circle at a point: star points and stones share centres.
    local function circleAt(log, cx, cy)
        local found
        for _, c in ipairs(log.circles) do
            if c.cx == cx and c.cy == cy then found = c end
        end
        return found
    end

    local function pixelsNear(log, cx, cy, reach)
        local out = {}
        for _, p in ipairs(log.pixels) do
            if math.abs(p.x - cx) <= reach and math.abs(p.y - cy) <= reach then
                out[#out + 1] = p
            end
        end
        return out
    end

    it("fills the stone one pixel short and fades the rest", function()
        local w = widgetWith{ { 5, 5 } }
        local _, log = draw(w)
        local cx, cy = w:_toXY(5, 5)

        local core = circleAt(log, cx, cy)
        assert.equals(w.stone_r - 1, core.r)
        assert.equals(Blitbuffer.COLOR_BLACK, core.color)

        local rim = pixelsNear(log, cx, cy, w.stone_r + 1)
        assert.is_true(#rim > 0)
        for _, p in ipairs(rim) do
            local d = math.sqrt((p.x - cx) ^ 2 + (p.y - cy) ^ 2)
            -- From the filled core out to the soft edge, and no further.
            assert.is_true(d >= w.stone_r - 1.5 and d <= w.stone_r + 0.5)
        end
    end)

    it("fades towards the outside rather than in one step", function()
        local w = widgetWith{ { 5, 5 } }
        local _, log = draw(w)
        local cx, cy = w:_toXY(5, 5)

        local inside, outside = 0, 0
        for _, p in ipairs(pixelsNear(log, cx, cy, w.stone_r + 1)) do
            local d = math.sqrt((p.x - cx) ^ 2 + (p.y - cy) ^ 2)
            if not p.solid then
                if d < w.stone_r - 0.5 then inside = inside + p.cov end
                if d > w.stone_r + 0.1 then outside = outside + p.cov end
            end
            assert.is_true(p.cov == nil or (p.cov >= 0 and p.cov <= 255))
        end
        -- The band's inner pixels are darker than its outer ones.
        assert.is_true(inside > outside)
    end)

    it("draws the white outline as the soft band", function()
        local w = widgetWith({}, { { 5, 5 } })
        local _, log = draw(w)
        local cx, cy = w:_toXY(5, 5)

        -- The fill stops two pixels short: the band over it is the outline,
        -- fading into the fill at its inner edge as well as to the board at
        -- its outer one. Where the fill's polygon edge used to show through.
        local core = circleAt(log, cx, cy)
        assert.equals(Blitbuffer.COLOR_WHITE, core.color)
        assert.equals(w.stone_r - 2, core.r)   -- line width 1, plus one pixel of fade

        local darkest = 0
        for _, p in ipairs(pixelsNear(log, cx, cy, w.stone_r + 1)) do
            assert.equals(Blitbuffer.COLOR_BLACK, p.color)  -- the outline, not the fill
            darkest = math.max(darkest, p.cov or 255)
        end
        -- Still a solid line: a band whose fades meet comes out grey and broken.
        assert.is_true(darkest >= 250)
    end)

    it("thickens the white outline with the line-width setting", function()
        line_width = 2
        local w = widgetWith({}, { { 5, 5 } })
        local _, log = draw(w)
        local cx, cy = w:_toXY(5, 5)
        assert.equals(w.stone_r - 3, circleAt(log, cx, cy).r)
        line_width = 1
    end)

    it("writes nothing outside the panel", function()
        local w = widgetWith{ { 1, 1 } }        -- corner stone, least margin
        local bb, log = draw(w, 20, 20)
        for _, p in ipairs(log.pixels) do
            assert.is_true(p.x >= 0 and p.y >= 0 and p.x < bb.w and p.y < bb.h)
        end
    end)
end)
