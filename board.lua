local grid_utils = require("grid_utils")

local EMPTY = 0
local BLACK = 1
local WHITE = 2

local DIRS4 = { { -1, 0 }, { 1, 0 }, { 0, -1 }, { 0, 1 } }

local SIZES = {
    { id = "9x9",   n = 9,  label = "9×9"   },
    { id = "13x13", n = 13, label = "13×13" },
    { id = "19x19", n = 19, label = "19×19" },
}
local SIZE_MAP = {}
for _, cfg in ipairs(SIZES) do SIZE_MAP[cfg.id] = cfg end

local DEFAULT_SIZE = "9x9"
local KOMI = 6.5

-- Komi is always a half point (n + 0.5): a whole number could leave the game
-- level, and a tie cannot be awarded to anyone. Everything that sets a komi
-- goes through here, saved games included.
local function snapKomi(komi)
    komi = tonumber(komi)
    if not komi then return KOMI end
    return math.floor(komi) + 0.5
end

local function getSizeConfig(id)
    return SIZE_MAP[id] or SIZE_MAP[DEFAULT_SIZE]
end

local function inBounds(r, c, n)
    return r >= 1 and r <= n and c >= 1 and c <= n
end

local function copyGrid(grid, n)
    local g = {}
    for r = 1, n do
        g[r] = {}
        for c = 1, n do g[r][c] = grid[r][c] end
    end
    return g
end

-- Cheap at Go board sizes (<= 361 cells); only called on commit, never in a
-- search loop (there's no AI).
local function hashGrid(grid, n)
    local parts = {}
    for r = 1, n do parts[r] = table.concat(grid[r], ",") end
    return table.concat(parts, "|")
end

-- ---------------------------------------------------------------------------
-- GoBoard
-- ---------------------------------------------------------------------------

local GoBoard = {}
GoBoard.__index = GoBoard

GoBoard.SIZES = SIZES
GoBoard.DEFAULT_SIZE = DEFAULT_SIZE
GoBoard.EMPTY = EMPTY
GoBoard.BLACK = BLACK
GoBoard.WHITE = WHITE
GoBoard.KOMI = KOMI

function GoBoard:new(opts)
    opts = opts or {}
    local obj = setmetatable({}, self)
    obj:reset(opts.size_id, opts.komi)
    return obj
end

-- One game: board, turn and score. komi is per game (the screen keeps the
-- setting), so a saved game is scored with the komi it was played with.
function GoBoard:reset(size_id, komi)
    local cfg = getSizeConfig(size_id or self.size_id)
    self.size_id           = cfg.id
    self.n                 = cfg.n
    self.grid               = grid_utils.emptyGrid(cfg.n)
    self.turn                = "black"
    self.status               = "playing"
    self.winner                = nil
    self.captures                = { black = 0, white = 0 }
    self.pass_count                = 0
    self.last_move                   = nil
    self.ko_forbidden_hash             = nil
    self.final_score                     = nil
    self.komi                             = snapKomi(komi or self.komi)
    self.dead                              = {}
end

-- Orthogonal flood-fill of the group containing (r,c) on `grid` (a scratch
-- grid or self.grid). Returns { stones = {{r,c}...}, liberties = n, color }
-- or nil if (r,c) is empty.
function GoBoard:getGroup(grid, r, c)
    local n = self.n
    local color = grid[r][c]
    if color == EMPTY then return nil end

    local visited = {}
    for i = 1, n do visited[i] = {} end
    local stones = {}
    local liberties = {}
    local stack = { { r, c } }
    visited[r][c] = true

    while #stack > 0 do
        local cell = table.remove(stack)
        local cr, cc = cell[1], cell[2]
        stones[#stones + 1] = { cr, cc }
        for _, d in ipairs(DIRS4) do
            local nr, nc = cr + d[1], cc + d[2]
            if inBounds(nr, nc, n) then
                local v = grid[nr][nc]
                if v == EMPTY then
                    liberties[nr * 1000 + nc] = true
                elseif v == color and not visited[nr][nc] then
                    visited[nr][nc] = true
                    stack[#stack + 1] = { nr, nc }
                end
            end
        end
    end

    local lib_count = 0
    for _ in pairs(liberties) do lib_count = lib_count + 1 end
    return { stones = stones, liberties = lib_count, color = color }
end

function GoBoard:isLegalMove(r, c, color)
    if self.status ~= "playing" then return false end
    local n = self.n
    if not inBounds(r, c, n) or self.grid[r][c] ~= EMPTY then return false end

    local opp = (color == BLACK) and WHITE or BLACK
    local scratch = copyGrid(self.grid, n)
    scratch[r][c] = color

    local checked = {}
    for _, d in ipairs(DIRS4) do
        local nr, nc = r + d[1], c + d[2]
        if inBounds(nr, nc, n) and scratch[nr][nc] == opp then
            local key = nr * 1000 + nc
            if not checked[key] then
                local grp = self:getGroup(scratch, nr, nc)
                for _, s in ipairs(grp.stones) do checked[s[1] * 1000 + s[2]] = true end
                if grp.liberties == 0 then
                    for _, s in ipairs(grp.stones) do scratch[s[1]][s[2]] = EMPTY end
                end
            end
        end
    end

    local own_grp = self:getGroup(scratch, r, c)
    if own_grp.liberties == 0 then return false end  -- suicide

    if self.ko_forbidden_hash then
        local new_hash = hashGrid(scratch, n)
        if new_hash == self.ko_forbidden_hash then return false end
    end

    return true
end

-- Places a stone for the current turn's color. Captures are resolved
-- before the suicide check (standard Go rule ordering: a move that
-- captures is never rejected as suicide, even if it fills the placed
-- group's last liberty prior to the capture).
--
-- Ko rule implemented here is SIMPLE (1-ply) ko only: it forbids
-- immediately recreating the board position from just before the
-- opponent's last capturing move. It does not detect longer superko
-- cycles -- a documented simplification, not a bug.
--
-- Returns "ok" | "invalid" | "ended"
function GoBoard:placeStone(r, c)
    if self.status ~= "playing" then return "ended" end
    local n = self.n
    if not inBounds(r, c, n) or self.grid[r][c] ~= EMPTY then return "invalid" end

    local color = (self.turn == "black") and BLACK or WHITE
    local opp = (color == BLACK) and WHITE or BLACK

    local scratch = copyGrid(self.grid, n)
    scratch[r][c] = color

    local captured = 0
    local checked = {}
    for _, d in ipairs(DIRS4) do
        local nr, nc = r + d[1], c + d[2]
        if inBounds(nr, nc, n) and scratch[nr][nc] == opp then
            local key = nr * 1000 + nc
            if not checked[key] then
                local grp = self:getGroup(scratch, nr, nc)
                for _, s in ipairs(grp.stones) do checked[s[1] * 1000 + s[2]] = true end
                if grp.liberties == 0 then
                    for _, s in ipairs(grp.stones) do
                        scratch[s[1]][s[2]] = EMPTY
                        captured = captured + 1
                    end
                end
            end
        end
    end

    local own_grp = self:getGroup(scratch, r, c)
    if own_grp.liberties == 0 then return "invalid" end

    local new_hash = hashGrid(scratch, n)
    if self.ko_forbidden_hash and new_hash == self.ko_forbidden_hash then
        return "invalid"
    end

    local prev_hash = hashGrid(self.grid, n)
    self.grid = scratch
    self.captures[self.turn] = self.captures[self.turn] + captured
    self.pass_count = 0
    self.last_move = { r = r, c = c }

    -- Classic ko shape: exactly one stone placed capturing exactly one
    -- stone. Forbid the opponent from immediately recreating the
    -- pre-this-move position.
    if captured == 1 and #own_grp.stones == 1 then
        self.ko_forbidden_hash = prev_hash
    else
        self.ko_forbidden_hash = nil
    end

    self.turn = (self.turn == "black") and "white" or "black"
    return "ok"
end

-- Returns "ok" | "ended"
function GoBoard:pass()
    if self.status ~= "playing" then return "ended" end
    self.pass_count = self.pass_count + 1
    self.ko_forbidden_hash = nil
    self.last_move = nil
    if self.pass_count >= 2 then
        -- Scoring, not the result: dead stones still on the board have to be
        -- agreed on before the score means anything (see toggleDead).
        self.status = "scoring"
        self.dead = {}
        self:computeWinner()
        return "scoring"
    end
    self.turn = (self.turn == "black") and "white" or "black"
    return "ok"
end

-- Chinese-style area scoring (stones on board + surrounded empty
-- territory), computed via flood-fill of connected empty regions. A region
-- scores to a color only if every stone bordering it is that color;
-- otherwise it's neutral (dame) and scores to neither side.
--
-- Simplification: there is no dead-stone marking step. Every stone still
-- on the board at double-pass is counted as alive. Players must actually
-- capture dead groups before double-passing for the score to be accurate
-- (documented in the in-app rules text).
-- ---------------------------------------------------------------------------
-- AI
--
-- A beginner that plays sensibly rather than a strong engine: no search, no
-- playouts. Search in Go is only as good as its ability to tell a live group
-- from a dead one, and a shallow one on an e-ink CPU plays worse than clear
-- rules of thumb. What this does understand is what beginners lose games to:
-- captures on offer, its own groups in atari, filling its own eyes, and
-- playing stones straight into capture.
-- ---------------------------------------------------------------------------

-- Plays (r,c) on a copy and reports what happens: how many enemy stones it
-- takes, and how many liberties the placed stone's own group is left with.
function GoBoard:_simulate(r, c, color)
    local n = self.n
    local opp = (color == BLACK) and WHITE or BLACK
    local scratch = copyGrid(self.grid, n)
    scratch[r][c] = color

    local captured, checked = 0, {}
    for _, d in ipairs(DIRS4) do
        local nr, nc = r + d[1], c + d[2]
        if inBounds(nr, nc, n) and scratch[nr][nc] == opp then
            local key = nr * 1000 + nc
            if not checked[key] then
                local grp = self:getGroup(scratch, nr, nc)
                for _, st in ipairs(grp.stones) do checked[st[1] * 1000 + st[2]] = true end
                if grp.liberties == 0 then
                    for _, st in ipairs(grp.stones) do scratch[st[1]][st[2]] = EMPTY end
                    captured = captured + #grp.stones
                end
            end
        end
    end
    local own = self:getGroup(scratch, r, c)
    return captured, own.liberties, #own.stones
end

-- A point entirely surrounded by one's own stones is almost always an eye,
-- and filling one is how a beginner kills a living group. Not a perfect eye
-- test -- it ignores the diagonals that decide false eyes -- but it is the
-- mistake worth refusing.
function GoBoard:_isOwnEye(r, c, color)
    local n = self.n
    for _, d in ipairs(DIRS4) do
        local nr, nc = r + d[1], c + d[2]
        if inBounds(nr, nc, n) and self.grid[nr][nc] ~= color then return false end
    end
    return true
end

-- Smallest liberty count among this colour's groups next to (r,c).
function GoBoard:_adjacentGroupLiberties(r, c, color)
    local n = self.n
    local fewest
    for _, d in ipairs(DIRS4) do
        local nr, nc = r + d[1], c + d[2]
        if inBounds(nr, nc, n) and self.grid[nr][nc] == color then
            local grp = self:getGroup(self.grid, nr, nc)
            if not fewest or grp.liberties < fewest then fewest = grp.liberties end
        end
    end
    return fewest
end

-- nil means pass: either nothing is legal, or every legal point would only
-- damage its own position.
function GoBoard:getAIMove()
    if self.status ~= "playing" then return nil end
    local n = self.n
    local color = (self.turn == "black") and BLACK or WHITE
    local opp   = (color == BLACK) and WHITE or BLACK
    local centre = (n + 1) / 2

    local best, best_score = nil, nil
    for r = 1, n do
        for c = 1, n do
            if self.grid[r][c] == EMPTY and not self:_isOwnEye(r, c, color)
               and self:isLegalMove(r, c, color) then
                local captured, liberties = self:_simulate(r, c, color)
                local score = 0

                score = score + captured * 12

                -- Rescuing one's own group in atari is worth about as much as
                -- the stones it would otherwise lose.
                local own_atari = self:_adjacentGroupLiberties(r, c, color)
                if own_atari == 1 and liberties > 1 then score = score + 10 end

                -- Putting an enemy group in atari threatens it next turn.
                local opp_liberties = self:_adjacentGroupLiberties(r, c, opp)
                if opp_liberties == 2 then score = score + 5 end

                -- Self-atari: a stone placed into capture is usually just a
                -- gift, unless it took something first.
                if liberties == 1 and captured == 0 then score = score - 15 end
                if liberties == 2 then score = score - 1 end

                -- Stay off the very edge, and favour contact with the action.
                local edge = math.min(r - 1, c - 1, n - r, n - c)
                if edge == 0 then score = score - 4 elseif edge == 1 then score = score - 1 end
                for _, d in ipairs(DIRS4) do
                    local nr, nc = r + d[1], c + d[2]
                    if inBounds(nr, nc, n) and self.grid[nr][nc] ~= EMPTY then
                        score = score + 2
                    end
                end
                score = score - (math.abs(r - centre) + math.abs(c - centre)) * 0.2

                if not best_score or score > best_score then
                    best_score, best = score, { r = r, c = c }
                end
            end
        end
    end

    -- Every remaining point would be self-atari or eye-filling: pass instead.
    if best_score and best_score <= -12 then return nil end
    return best
end

-- Chinese area scoring: stones plus empty regions that only one colour
-- borders. Stones marked dead count as if already removed, so the points they
-- held become territory of whoever surrounds them.
function GoBoard:scoreTerritory()
    local n = self.n
    local grid = self.grid
    if next(self.dead) then
        grid = copyGrid(self.grid, n)
        for key in pairs(self.dead) do
            local r, c = math.floor(key / 1000), key % 1000
            if grid[r] and grid[r][c] then grid[r][c] = EMPTY end
        end
    end
    local visited = {}
    for r = 1, n do visited[r] = {} end
    local score = { black = 0, white = 0 }

    for r = 1, n do
        for c = 1, n do
            if grid[r][c] == BLACK then score.black = score.black + 1
            elseif grid[r][c] == WHITE then score.white = score.white + 1 end
        end
    end

    for r = 1, n do
        for c = 1, n do
            if grid[r][c] == EMPTY and not visited[r][c] then
                local region_size = 0
                local borders = {}
                local stack = { { r, c } }
                visited[r][c] = true
                while #stack > 0 do
                    local cell = table.remove(stack)
                    local cr, cc = cell[1], cell[2]
                    region_size = region_size + 1
                    for _, d in ipairs(DIRS4) do
                        local nr, nc = cr + d[1], cc + d[2]
                        if inBounds(nr, nc, n) then
                            local v = grid[nr][nc]
                            if v == EMPTY then
                                if not visited[nr][nc] then
                                    visited[nr][nc] = true
                                    stack[#stack + 1] = { nr, nc }
                                end
                            else
                                borders[v] = true
                            end
                        end
                    end
                end
                if borders[BLACK] and not borders[WHITE] then
                    score.black = score.black + region_size
                elseif borders[WHITE] and not borders[BLACK] then
                    score.white = score.white + region_size
                end
            end
        end
    end

    return score
end

-- Changing komi after the end re-scores the game, so the result line follows
-- the setting straight away.
function GoBoard:setKomi(komi)
    self.komi = snapKomi(komi)
    if self.status == "ended" or self.status == "scoring" then
        self:computeWinner()
    end
end

-- ---------------------------------------------------------------------------
-- Scoring phase
--
-- Whether a group is alive cannot be decided from the position alone -- every
-- Go server asks the players instead -- so a double pass opens a scoring
-- phase: taps mark a group dead, the score follows, and finish() settles it.
-- ---------------------------------------------------------------------------

function GoBoard:isDead(r, c)
    return self.dead[r * 1000 + c] == true
end

-- Marks the whole group at (r,c) dead, or brings it back if it already is.
-- Returns true when there was a stone there to mark.
function GoBoard:toggleDead(r, c)
    if self.status ~= "scoring" then return false end
    if self.grid[r][c] == EMPTY then return false end
    local group = self:getGroup(self.grid, r, c)
    if not group then return false end
    local mark = not self:isDead(r, c)
    for _, stone in ipairs(group.stones) do
        local key = stone[1] * 1000 + stone[2]
        if mark then self.dead[key] = true else self.dead[key] = nil end
    end
    self:computeWinner()
    return true
end

-- Eye space: an empty region that borders this colour alone and does not
-- touch the edge of the board, i.e. somewhere the group could still make a
-- second eye. A group with any of that is left alone -- big eyes and
-- invulnerable shapes count, which is why this is not a count of "two eyes".
function GoBoard:_hasEnclosedSpace(group, color)
    local n = self.n
    local seen = {}
    for _, stone in ipairs(group.stones) do
        for _, d in ipairs(DIRS4) do
            local r, c = stone[1] + d[1], stone[2] + d[2]
            if inBounds(r, c, n) and self.grid[r][c] == EMPTY
               and not seen[r * 1000 + c] then
                local borders, edge = {}, false
                local stack = { { r, c } }
                seen[r * 1000 + c] = true
                while #stack > 0 do
                    local cell = table.remove(stack)
                    local cr, cc = cell[1], cell[2]
                    if cr == 1 or cc == 1 or cr == n or cc == n then edge = true end
                    for _, e in ipairs(DIRS4) do
                        local nr, nc = cr + e[1], cc + e[2]
                        if not inBounds(nr, nc, n) then
                            edge = true
                        elseif self.grid[nr][nc] == EMPTY then
                            if not seen[nr * 1000 + nc] then
                                seen[nr * 1000 + nc] = true
                                stack[#stack + 1] = { nr, nc }
                            end
                        else
                            borders[self.grid[nr][nc]] = true
                        end
                    end
                end
                if not edge and borders[color] and not borders[(color == BLACK) and WHITE or BLACK] then
                    return true
                end
            end
        end
    end
    return false
end

-- True when every point the group touches, once the group itself is lifted off
-- the board, belongs to the opponent alone: the group is inside their
-- position, with nowhere left to make a second eye.
function GoBoard:_isSealedIn(group, color)
    local n = self.n
    local opp = (color == BLACK) and WHITE or BLACK
    local scratch = copyGrid(self.grid, n)
    for _, stone in ipairs(group.stones) do
        scratch[stone[1]][stone[2]] = EMPTY
    end
    local seen = {}
    for _, stone in ipairs(group.stones) do
        local r, c = stone[1], stone[2]
        if not seen[r * 1000 + c] then
            local borders, edge = {}, false
            local stack = { { r, c } }
            seen[r * 1000 + c] = true
            while #stack > 0 do
                local cell = table.remove(stack)
                local cr, cc = cell[1], cell[2]
                if cr == 1 or cc == 1 or cr == n or cc == n then edge = true end
                for _, d in ipairs(DIRS4) do
                    local nr, nc = cr + d[1], cc + d[2]
                    if inBounds(nr, nc, n) then
                        local v = scratch[nr][nc]
                        if v == EMPTY then
                            if not seen[nr * 1000 + nc] then
                                seen[nr * 1000 + nc] = true
                                stack[#stack + 1] = { nr, nc }
                            end
                        else
                            borders[v] = true
                        end
                    end
                end
            end
            -- Reaching the edge means it is not enclosed at all: lifting a
            -- wall joins the two sides of it, which is not a surround.
            if edge or borders[color] or not borders[opp] then return false end
        end
    end
    return true
end

-- The liberties of the group at (r,c) on `grid`, as a list.
function GoBoard:_libertiesOf(grid, r, c, color)
    local n = self.n
    local seen, libs = {}, {}
    local stack = { { r, c } }
    seen[r * 1000 + c] = true
    while #stack > 0 do
        local cell = table.remove(stack)
        for _, d in ipairs(DIRS4) do
            local nr, nc = cell[1] + d[1], cell[2] + d[2]
            if inBounds(nr, nc, n) then
                local v = grid[nr][nc]
                if v == EMPTY then
                    if not seen[nr * 1000 + nc] then
                        seen[nr * 1000 + nc] = true
                        libs[#libs + 1] = { nr, nc }
                    end
                elseif v == color and not seen[nr * 1000 + nc] then
                    seen[nr * 1000 + nc] = true
                    stack[#stack + 1] = { nr, nc }
                end
            end
        end
    end
    return libs
end

-- Play colour at (r,c) on `grid`, capturing whatever that surrounds. False if
-- the move would be suicide.
function GoBoard:_playOn(grid, r, c, color)
    local n = self.n
    local opp = (color == BLACK) and WHITE or BLACK
    grid[r][c] = color
    local captured = false
    for _, d in ipairs(DIRS4) do
        local nr, nc = r + d[1], c + d[2]
        if inBounds(nr, nc, n) and grid[nr][nc] == opp then
            if #self:_libertiesOf(grid, nr, nc, opp) == 0 then
                captured = true
                local group = self:getGroup(grid, nr, nc)
                if group then
                    for _, st in ipairs(group.stones) do grid[st[1]][st[2]] = EMPTY end
                end
            end
        end
    end
    local libs = #self:_libertiesOf(grid, r, c, color)
    if libs == 0 and not captured then
        grid[r][c] = EMPTY
        return false
    end
    return true
end

-- Can the opponent fill every liberty of this group, with captures resolved and
-- suicide refused? That is the question a filled board actually asks: with no
-- room for territory, a group lives or dies by whether it can be taken.
function GoBoard:_canBeFilledBy(group, color)
    local n = self.n
    local opp = (color == BLACK) and WHITE or BLACK
    local scratch = copyGrid(self.grid, n)
    local r0, c0 = group.stones[1][1], group.stones[1][2]
    for _ = 1, 2 * n * n do
        if scratch[r0][c0] ~= color then return true end
        local libs = self:_libertiesOf(scratch, r0, c0, color)
        if #libs == 0 then return false end
        local played = false
        for _, l in ipairs(libs) do
            if self:_playOn(scratch, l[1], l[2], opp) then played = true; break end
        end
        if not played then return false end
    end
    return scratch[r0][c0] ~= color
end

-- Marks the groups that look dead without an argument: no eyes, and no point
-- left to play in but the opponent's. Everything else is left to the players.
-- Returns how many groups it marked.
function GoBoard:suggestDead()
    if self.status ~= "scoring" then return 0 end
    local n = self.n
    local seen = {}
    local marked = 0
    for r = 1, n do
        for c = 1, n do
            if self.grid[r][c] ~= EMPTY and not seen[r * 1000 + c] then
                local color = self.grid[r][c]
                local group = self:getGroup(self.grid, r, c)
                for _, stone in ipairs(group.stones) do
                    seen[stone[1] * 1000 + stone[2]] = true
                end
                -- Sparse board: a group sealed inside the opponent's area is
                -- the classic dead stone, and the surround is what says so.
                -- Filled board: no room left to make territory, so the answer
                -- is whether the group can actually be captured.
                local stones = 0
                for rr = 1, n do
                    for cc = 1, n do
                        if self.grid[rr][cc] ~= EMPTY then stones = stones + 1 end
                    end
                end
                local filled = stones * 2 >= n * n
                local dead = false
                if not self:_hasEnclosedSpace(group, color) then
                    dead = filled and self:_canBeFilledBy(group, color)
                           or (not filled and self:_isSealedIn(group, color))
                end
                if dead then
                    for _, stone in ipairs(group.stones) do
                        self.dead[stone[1] * 1000 + stone[2]] = true
                    end
                    marked = marked + 1
                end
            end
        end
    end
    self:computeWinner()
    return marked
end

-- Back to play: the players disagree about a group, so the position stands and
-- it is the turn of whoever did not make the pass that ended it.
function GoBoard:resume()
    if self.status ~= "scoring" then return false end
    self.status = "playing"
    self.dead = {}
    self.pass_count = 0
    self.final_score = nil
    self.winner = nil
    self.turn = (self.turn == "black") and "white" or "black"
    return true
end

-- Settles the game with the score as it stands.
function GoBoard:finish()
    if self.status ~= "scoring" then return false end
    self:computeWinner()
    self.status = "ended"
    return true
end

function GoBoard:computeWinner()
    local score = self:scoreTerritory()
    self.final_score = { black = score.black, white = score.white + self.komi }
    if self.final_score.black > self.final_score.white then
        self.winner = "black"
    elseif self.final_score.white > self.final_score.black then
        self.winner = "white"
    else
        self.winner = "draw"   -- only reachable with a whole-number komi
    end
    return self.final_score
end

-- ---------------------------------------------------------------------------
-- Persistence
-- ---------------------------------------------------------------------------

function GoBoard:serialize()
    local n = self.n
    local dead = {}
    for key in pairs(self.dead) do dead[#dead + 1] = key end
    local flat = {}
    for r = 1, n do
        for c = 1, n do flat[#flat + 1] = self.grid[r][c] end
    end
    return {
        size_id           = self.size_id,
        n                 = n,
        grid              = flat,
        turn              = self.turn,
        status            = self.status,
        winner            = self.winner,
        captures          = { black = self.captures.black, white = self.captures.white },
        pass_count        = self.pass_count,
        ko_forbidden_hash = self.ko_forbidden_hash,
        final_score       = self.final_score,
        komi              = self.komi,
        dead              = dead,
    }
end

function GoBoard:load(data)
    if type(data) ~= "table" or type(data.grid) ~= "table" or type(data.n) ~= "number" then
        return false
    end
    local n = data.n
    if #data.grid ~= n * n then return false end

    self.n = n
    self.size_id = data.size_id or DEFAULT_SIZE
    self.grid = {}
    local idx = 1
    for r = 1, n do
        self.grid[r] = {}
        for c = 1, n do
            self.grid[r][c] = data.grid[idx] or EMPTY
            idx = idx + 1
        end
    end
    self.turn        = data.turn or "black"
    self.status       = data.status or "playing"
    self.winner        = data.winner
    self.captures        = { black = (data.captures and data.captures.black) or 0,
                              white = (data.captures and data.captures.white) or 0 }
    self.pass_count         = data.pass_count or 0
    self.ko_forbidden_hash    = data.ko_forbidden_hash
    self.final_score             = data.final_score
    self.komi                    = snapKomi(data.komi or self.komi)
    self.dead                    = {}
    for _, key in ipairs(data.dead or {}) do self.dead[key] = true end
    self.last_move                 = nil
    return true
end

return GoBoard
