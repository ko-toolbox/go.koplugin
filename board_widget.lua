local Blitbuffer     = require("ffi/blitbuffer")
local Geom           = require("ui/geometry")
local GestureRange   = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager      = require("ui/uimanager")

local C_BG        = Blitbuffer.COLOR_WHITE
local C_LINE       = Blitbuffer.COLOR_BLACK
local C_BLACK      = Blitbuffer.COLOR_BLACK
local C_WHITE       = Blitbuffer.COLOR_WHITE
local C_STONE_EDGE   = Blitbuffer.COLOR_BLACK
local C_LAST_MOVE      = Blitbuffer.COLOR_GRAY_9
local C_STAR_POINT       = Blitbuffer.COLOR_BLACK

-- ---------------------------------------------------------------------------
-- Soft stone edge
--
-- paintCircle is Bresenham: its rim steps a whole pixel at a time, which at
-- stone size on a 300 dpi e-ink panel reads as a jagged polygon, not a circle.
-- The disc is still filled by paintCircle, one pixel short; the last pixel and
-- a half is a blended band, from a table built once per radius. The band is
-- about 3/r of the disc's pixels, and each is a read-modify-write rather than
-- a write, so a repaint costs roughly half again as much as the fill alone.
--
-- The band blends into whatever is underneath, so a stone's edge does not
-- paint over the grid line it sits on. On a buffer that reports itself
-- inverted, getPixel returns a copy and the blend is lost: a hard edge, as
-- before, rather than a wrong one.
-- ---------------------------------------------------------------------------

local band_cache = {}

-- { dx, dy, distance } for the pixels of the annulus [from, to], built once
-- per band: a stone's edge is painted on every repaint and sqrt is not free.
local function bandFor(from, to)
    local key = from * 100 + to
    local band = band_cache[key]
    if band then return band end
    band = {}
    local reach = math.ceil(to)
    for dy = -reach, reach do
        for dx = -reach, reach do
            local d = math.sqrt(dx * dx + dy * dy)
            if d >= from and d < to then
                band[#band + 1] = { dx, dy, d }
            end
        end
    end
    band_cache[key] = band
    return band
end

-- Blends `color` over the annulus [r_in, r_out], a pixel of fade at each edge
-- and solid in between. Both edges have to fade: the fill underneath is a
-- Bresenham disc, and where it met a solid band its polygon sides showed
-- through as an octagon. The band must therefore be two pixels wide or its
-- middle is all gradient -- a narrower one left white stones grey and broken.
local function paintBand(bb, cx, cy, r_in, r_out, color)
    for _, px in ipairs(bandFor(r_in - 0.5, r_out + 0.5)) do
        local cov = math.min(r_out + 0.5 - px[3], px[3] - r_in + 0.5)
        if cov > 0 then
            local x, y = cx + px[1], cy + px[2]
            -- setPixel does not bounds-check, and a stone on the last line
            -- sits one pixel from the edge of the panel.
            if x >= 0 and y >= 0 and x < bb.w and y < bb.h then
                local a = math.floor(math.min(1, cov) * 255)
                if a >= 255 then
                    bb:setPixel(x, y, color)
                else
                    bb:getPixel(x, y):blend(color, a)
                end
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- GoBoardWidget — Go is played on the intersections of an n×n grid of
-- lines, not inside filled cells, so this widget draws its own grid rather
-- than reusing GridWidgetBase's filled-cell model (as othello/memory do).
-- ---------------------------------------------------------------------------

local GoBoardWidget = InputContainer:extend{
    board        = nil,
    suggestion   = nil,   -- { r, c } marked by "Suggest a move", not played
    onCellAction = nil,
    size         = 300,
}

-- Traditional star-point (hoshi) positions per board size.
local STAR_POINTS = {
    [9]  = { {3,3}, {3,7}, {7,3}, {7,7}, {5,5} },
    [13] = { {4,4}, {4,10}, {10,4}, {10,10}, {7,7} },
    [19] = { {4,4}, {4,10}, {4,16}, {10,4}, {10,10}, {10,16}, {16,4}, {16,10}, {16,16} },
}

function GoBoardWidget:init()
    local n = self.board.n
    self.n = n
    -- One cell per line, so the margin comes out at about half a cell: room
    -- for an edge stone (radius 0.44 cell) without clipping it. A fixed 4%
    -- margin was smaller than the stone radius on 9×9 and cut edge stones.
    self.cell = math.floor(self.size / math.max(1, n))
    self.margin = math.floor((self.size - (n - 1) * self.cell) / 2)
    self.stone_r = math.max(3, math.floor(self.cell * 0.44))

    self.dimen = Geom:new{ w = self.size, h = self.size }
    self.paint_rect = Geom:new{ x = 0, y = 0, w = self.size, h = self.size }

    self.ges_events = {
        Tap = {
            GestureRange:new{
                ges   = "tap",
                range = Geom:new{ x = 0, y = 0, w = 3000, h = 3000 },
            },
        },
    }
end

-- Converts intersection (r,c) [1-indexed] to local pixel coordinates.
function GoBoardWidget:_toXY(r, c)
    return self.margin + (c - 1) * self.cell, self.margin + (r - 1) * self.cell
end

function GoBoardWidget:onTap(_, ges)
    if not (ges and ges.pos) then return false end
    local rect = self.paint_rect
    local lx = ges.pos.x - rect.x
    local ly = ges.pos.y - rect.y

    local c = (lx - self.margin) / self.cell + 1
    local r = (ly - self.margin) / self.cell + 1
    local rr, rc = math.floor(r + 0.5), math.floor(c + 0.5)
    if rr < 1 or rr > self.n or rc < 1 or rc > self.n then return true end

    -- Require the tap to land reasonably close to the intersection so a tap
    -- between two points doesn't register as either one.
    local ex, ey = self:_toXY(rr, rc)
    local dx, dy = lx - ex, ly - ey
    if (dx * dx + dy * dy) > (self.cell * 0.5) ^ 2 then return true end

    if self.onCellAction then self.onCellAction(rr, rc) end
    return true
end

-- `parent` is the screen: UIManager repaints top-level widgets only, so
-- marking the board itself dirty would refresh the old pixels.
function GoBoardWidget:refresh(parent)
    local rect = self.paint_rect
    UIManager:setDirty(parent or self, function()
        return "ui", Geom:new{ x = rect.x, y = rect.y, w = rect.w, h = rect.h }
    end)
end

function GoBoardWidget:paintTo(bb, x, y)
    self.paint_rect = Geom:new{ x = x, y = y, w = self.size, h = self.size }
    bb:paintRect(x, y, self.size, self.size, C_BG)

    local board = self.board
    local n = self.n

    -- Grid lines (Display setting: thick lines, game_display.lua, loaded by
    -- the screen)
    local t = require("game_display").lineWidth(1)
    for i = 1, n do
        local lx, ly = self:_toXY(i, 1)
        local rx, _ = self:_toXY(i, n)
        bb:paintRect(x + lx, y + ly, rx - lx + t, t, C_LINE)
        local tx, ty = self:_toXY(1, i)
        local _, by = self:_toXY(n, i)
        bb:paintRect(x + tx, y + ty, t, by - ty + t, C_LINE)
    end

    -- Star points. paintCircle's 5th arg is a ring WIDTH, not a "filled"
    -- flag -- omitting it defaults the ring width to the radius, i.e. a
    -- filled disc; passing a small width draws a thin outline instead.
    local stars = STAR_POINTS[n]
    if stars then
        for _, p in ipairs(stars) do
            local sx, sy = self:_toXY(p[1], p[2])
            bb:paintCircle(x + sx, y + sy, math.max(1, math.floor(self.cell * 0.06)), C_STAR_POINT)
        end
    end

    -- Stones: a solid core one pixel short, then the soft rim. The white
    -- stone's outline is the rim itself, so it keeps the width it had.
    local stone_r = self.stone_r
    local edge_w  = math.max(1, t)
    for r = 1, n do
        for c = 1, n do
            local v = board.grid[r][c]
            if v ~= 0 then
                local px, py = self:_toXY(r, c)
                local cx, cy = x + px, y + py
                if v == 1 then
                    bb:paintCircle(cx, cy, stone_r - 1, C_BLACK)
                    paintBand(bb, cx, cy, stone_r - 1, stone_r, C_BLACK)
                else
                    -- The outline is that band: it starts past a fill two
                    -- pixels inside the stone, so both its edges fade and the
                    -- Display setting's line width still sets its weight.
                    local core = math.max(1, stone_r - edge_w - 1)
                    bb:paintCircle(cx, cy, core, C_WHITE)
                    paintBand(bb, cx, cy, core, stone_r, C_STONE_EDGE)
                end
            end
        end
    end

    -- Last-move marker
    if board.last_move then
        local px, py = self:_toXY(board.last_move.r, board.last_move.c)
        local r2 = math.max(2, math.floor(self.stone_r * 0.35))
        bb:paintCircle(x + px, y + py, r2, C_LAST_MOVE)
    end

    -- Suggested move: a thick ring where the stone would go.
    local sug = self.suggestion
    if sug and board.grid[sug.r][sug.c] == 0 then
        local px, py = self:_toXY(sug.r, sug.c)
        local ring = math.max(2, math.floor(self.stone_r * 0.3))
        bb:paintCircle(x + px, y + py, self.stone_r, C_STONE_EDGE, ring)
    end
end

return GoBoardWidget
